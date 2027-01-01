// Package timecheck reads the time from the Date headers of HTTPS servers,
// as Tails' htpdate does, for the Antumbra module's time over Tor (MOD2).
//
// It only measures: for each pool of sources it asks one server, in a
// random order, with a HEAD request over verified TLS, and reports how far
// the server's Date header is from this process's clock. It never sets the
// clock and never decides; the module (lib/antumbra.sh, "Time over Tor")
// takes the answers, and sets the clock as root only when enough pools
// agree.
//
// The route is the firewall's: the module runs this as an uid that is
// neither tor's nor the DNS filter's, so its name lookups go to the DNS
// filter (and on to tor's DNSPort) and its TCP connections are redirected
// into tor's TransPort. Nothing here knows about Tor or reaches it
// directly, and nothing here can leave the phone by another way.
package timecheck

import (
	"bufio"
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// IMF-fixdate, the one form of an HTTP date that a server must send (RFC
// 9110 section 5.6.7, formerly RFC 7231 section 7.1.1.1).
const imfFixdate = "Mon, 02 Jan 2006 15:04:05 GMT"

// ParseHTTPDate parses an IMF-fixdate strictly: exactly that layout, in
// GMT, with the weekday that matches the date. The obsolete RFC 850 and
// asctime forms, which a recipient may accept, are refused: every large
// server sends IMF-fixdate, and a strict parser leaves less to a forger.
func ParseHTTPDate(s string) (time.Time, error) {
	if len(s) != len(imfFixdate) {
		return time.Time{}, errors.New("not an IMF-fixdate")
	}
	t, err := time.Parse(imfFixdate, s)
	if err != nil {
		return time.Time{}, errors.New("not an IMF-fixdate")
	}
	t = t.UTC()
	// time.Parse does not check that the weekday matches the date, and
	// accepts some values out of range; formatting again checks both.
	if t.Format(imfFixdate) != s {
		return time.Time{}, errors.New("not an IMF-fixdate (wrong weekday or out of range)")
	}
	return t, nil
}

// Source is one server of a pool.
type Source struct {
	Pool, Host string
}

// ParseSources reads the module's source file: one "POOL HOST" per line;
// blank lines and lines starting with '#' are ignored. Pool names are
// [a-z0-9_-]; host names are lower-case DNS names with at least one dot.
// At most 64 sources.
func ParseSources(r io.Reader) ([]Source, error) {
	var out []Source
	seen := map[string]bool{}
	sc := bufio.NewScanner(r)
	n := 0
	for sc.Scan() {
		n++
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		f := strings.Fields(line)
		if len(f) != 2 || !validPool(f[0]) || !validHost(f[1]) {
			return nil, fmt.Errorf("line %d: want POOL HOST", n)
		}
		if seen[f[1]] {
			return nil, fmt.Errorf("line %d: %s listed twice", n, f[1])
		}
		seen[f[1]] = true
		out = append(out, Source{Pool: f[0], Host: f[1]})
		if len(out) > 64 {
			return nil, errors.New("more than 64 sources")
		}
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	if len(out) == 0 {
		return nil, errors.New("no sources")
	}
	return out, nil
}

func validPool(s string) bool {
	if s == "" || len(s) > 32 {
		return false
	}
	for _, c := range s {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '_' || c == '-') {
			return false
		}
	}
	return true
}

func validHost(s string) bool {
	if len(s) > 253 || !strings.Contains(s, ".") || strings.HasPrefix(s, ".") || strings.HasSuffix(s, ".") {
		return false
	}
	for _, label := range strings.Split(s, ".") {
		if label == "" || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, c := range label {
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
				return false
			}
		}
	}
	// Not an address: the name is what the certificate is checked against.
	_, err := netip.ParseAddr(s)
	return err != nil
}

// Pools groups the sources by pool, in the order the pools first appear.
func Pools(src []Source) [][]Source {
	idx := map[string]int{}
	var out [][]Source
	for _, s := range src {
		i, ok := idx[s.Pool]
		if !ok {
			i = len(out)
			idx[s.Pool] = i
			out = append(out, nil)
		}
		out[i] = append(out[i], s)
	}
	return out
}

// Offset is the number of whole seconds to add to the local clock to reach
// the server's: a Date header names the second the server answered in, so
// the server's clock was, on average, half a second past it when the local
// clock read local.
func Offset(date, local time.Time) int64 {
	d := date.Add(500 * time.Millisecond).Sub(local)
	// Rounded to the nearest second, halves away from zero.
	return int64(d.Round(time.Second) / time.Second)
}

// LoadRoots reads every certificate in the given directories (Android's
// CA store: one PEM file per certificate, with a text dump before it,
// which the PEM reader skips). A directory that cannot be read is skipped;
// no certificate at all is an error, so that TLS can never run without
// roots.
func LoadRoots(dirs []string) (*x509.CertPool, int, error) {
	pool := x509.NewCertPool()
	n := 0
	for _, d := range dirs {
		ents, err := os.ReadDir(d)
		if err != nil {
			continue
		}
		for _, e := range ents {
			if !e.Type().IsRegular() {
				continue
			}
			b, err := os.ReadFile(filepath.Join(d, e.Name()))
			if err != nil {
				continue
			}
			if pool.AppendCertsFromPEM(b) {
				n++
			}
		}
	}
	if n == 0 {
		return nil, 0, errors.New("no CA certificates found")
	}
	return pool, n, nil
}

// Config is what one run needs.
type Config struct {
	// DNS is the UDP address every name lookup goes to (the DNS filter).
	DNS string
	// Roots verify every server's certificate; never nil.
	Roots *x509.CertPool
	// Timeout bounds one request (lookup, connection, TLS, answer).
	Timeout time.Duration
	// Tries is how many servers of one pool are asked at most.
	Tries int
	// Port is the HTTPS port (443; tests give another).
	Port string
	// Now is the local clock (tests replace it).
	Now func() time.Time
	// Shuffle orders a pool's servers (tests replace it).
	Shuffle func([]Source)

	// dialTo, in tests only, replaces the address connected to after the
	// lookup and the public-address check (a local test server).
	dialTo string
}

// Result is one pool's answer: the offset of the first server that
// answered with a valid Date, or the kind of the last failure.
type Result struct {
	Pool   string
	OK     bool
	Offset int64
	Fail   string
}

// Run asks one server of each pool, all pools at once, and returns one
// result per pool, in the pools' order.
func Run(ctx context.Context, cfg Config, src []Source) []Result {
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	if cfg.Shuffle == nil {
		cfg.Shuffle = func(s []Source) { rand.Shuffle(len(s), func(i, j int) { s[i], s[j] = s[j], s[i] }) }
	}
	if cfg.Tries < 1 {
		cfg.Tries = 1
	}
	if cfg.Port == "" {
		cfg.Port = "443"
	}
	pools := Pools(src)
	out := make([]Result, len(pools))
	var wg sync.WaitGroup
	for i, p := range pools {
		p = append([]Source(nil), p...)
		cfg.Shuffle(p)
		wg.Add(1)
		go func(i int, p []Source) {
			defer wg.Done()
			r := Result{Pool: p[0].Pool, Fail: "none"}
			for k, s := range p {
				if k >= cfg.Tries {
					break
				}
				off, kind := ask(ctx, cfg, s.Host)
				if kind == "" {
					r = Result{Pool: s.Pool, OK: true, Offset: off}
					break
				}
				r.Fail = kind
			}
			out[i] = r
		}(i, p)
	}
	wg.Wait()
	return out
}

// ask makes one HEAD request to https://HOST/ and returns the offset of
// its Date header, or the kind of failure ("dns", "connect", "tls",
// "http", "date"). Redirects are not followed: the first answer's Date is
// the server's. No proxy from the environment is used.
func ask(ctx context.Context, cfg Config, host string) (int64, string) {
	ctx, cancel := context.WithTimeout(ctx, cfg.Timeout)
	defer cancel()
	res := &net.Resolver{
		PreferGo: true,
		Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "udp4", cfg.DNS)
		},
	}
	var failed atomic.Value // the dial's own failure kind, if any
	dial := func(ctx context.Context, _, _ string) (net.Conn, error) {
		// Fully qualified, so no search domain from resolv.conf is ever
		// added to a source's name (and asked of the filter).
		ips, err := res.LookupNetIP(ctx, "ip4", strings.TrimSuffix(host, ".")+".")
		if err != nil || len(ips) == 0 {
			failed.Store("dns")
			return nil, errors.New("lookup failed")
		}
		var d net.Dialer
		var last error
		for _, ip := range ips {
			ip = ip.Unmap()
			// The filter and tor refuse private answers already; a source
			// is a public server or nothing.
			if !publicIPv4(ip) {
				last = errors.New("not a public address")
				continue
			}
			to := net.JoinHostPort(ip.String(), cfg.Port)
			if cfg.dialTo != "" {
				to = cfg.dialTo
			}
			c, err := d.DialContext(ctx, "tcp4", to)
			if err == nil {
				return c, nil
			}
			last = err
		}
		failed.Store("connect")
		return nil, last
	}
	tr := &http.Transport{
		Proxy:       nil,
		DialContext: dial,
		TLSClientConfig: &tls.Config{
			RootCAs:    cfg.Roots,
			ServerName: host,
			MinVersion: tls.VersionTLS12,
		},
		DisableKeepAlives:      true,
		ForceAttemptHTTP2:      true,
		TLSHandshakeTimeout:    cfg.Timeout,
		ResponseHeaderTimeout:  cfg.Timeout,
		MaxResponseHeaderBytes: 64 << 10,
	}
	defer tr.CloseIdleConnections()
	cl := &http.Client{
		Transport:     tr,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	authority := host
	if cfg.Port != "443" {
		authority = net.JoinHostPort(host, cfg.Port)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodHead, "https://"+authority+"/", nil)
	if err != nil {
		return 0, "http"
	}
	// No identifying headers beyond Go's defaults.
	req.Header.Set("User-Agent", "")
	resp, err := cl.Do(req)
	local := cfg.Now()
	if err != nil {
		if k, _ := failed.Load().(string); k != "" {
			return 0, k
		}
		var cv *tls.CertificateVerificationError
		var he x509.HostnameError
		var ua x509.UnknownAuthorityError
		var ci x509.CertificateInvalidError
		if errors.As(err, &cv) || errors.As(err, &he) || errors.As(err, &ua) || errors.As(err, &ci) ||
			strings.Contains(err.Error(), "tls:") {
			return 0, "tls"
		}
		return 0, "http"
	}
	resp.Body.Close()
	if len(resp.Header.Values("Date")) != 1 {
		return 0, "date"
	}
	d, err := ParseHTTPDate(resp.Header.Get("Date"))
	if err != nil {
		return 0, "date"
	}
	return Offset(d, local), ""
}

// publicIPv4: an IPv4 address that is not private, shared (carrier-grade
// NAT), loopback, link-local, unspecified, multicast or broadcast.
func publicIPv4(ip netip.Addr) bool {
	ip = ip.Unmap()
	if !ip.Is4() || ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast() || ip.IsUnspecified() ||
		ip.IsMulticast() || ip == netip.AddrFrom4([4]byte{255, 255, 255, 255}) {
		return false
	}
	return !netip.MustParsePrefix("100.64.0.0/10").Contains(ip) && !netip.MustParsePrefix("0.0.0.0/8").Contains(ip)
}

// Format prints the results, one line per pool: "source POOL OFFSET" or
// "fail POOL KIND". Never a host name.
func Format(w io.Writer, rs []Result) {
	sorted := append([]Result(nil), rs...)
	sort.SliceStable(sorted, func(i, j int) bool { return sorted[i].Pool < sorted[j].Pool })
	for _, r := range sorted {
		if r.OK {
			fmt.Fprintf(w, "source %s %d\n", r.Pool, r.Offset)
		} else {
			fmt.Fprintf(w, "fail %s %s\n", r.Pool, r.Fail)
		}
	}
}
