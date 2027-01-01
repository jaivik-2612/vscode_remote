package timecheck

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"antumbra/dnsfilter/internal/fakedns"
)

func TestParseHTTPDate(t *testing.T) {
	good := map[string]int64{
		"Sun, 06 Nov 1994 08:49:37 GMT": 784111777, // RFC 9110's own example
		"Tue, 29 Dec 2026 12:00:00 GMT": 1798545600,
		"Thu, 01 Jan 1970 00:00:00 GMT": 0,
		"Thu, 29 Feb 2024 23:59:59 GMT": 1709251199,
	}
	for s, want := range good {
		got, err := ParseHTTPDate(s)
		if err != nil || got.Unix() != want {
			t.Errorf("ParseHTTPDate(%q) = %v, %v; want %d", s, got.Unix(), err, want)
		}
	}
	bad := []string{
		"",
		"Sunday, 06-Nov-94 08:49:37 GMT", // RFC 850, obsolete
		"Sun Nov  6 08:49:37 1994",       // asctime, obsolete
		"Mon, 06 Nov 1994 08:49:37 GMT",  // wrong weekday
		"Sun, 6 Nov 1994 08:49:37 GMT",   // no leading zero
		"Sun, 06 Nov 1994 08:49:37 UTC",  // not GMT
		"Sun, 06 Nov 1994 08:49:37 +0000",
		"Sun, 06 Nov 1994 8:49:37 GMT",
		"Sun, 06 Nov 1994 08:49:37 GMT ",
		" Sun, 06 Nov 1994 08:49:37 GMT",
		"sun, 06 nov 1994 08:49:37 GMT",
		"Sun, 31 Nov 1994 08:49:37 GMT", // no such day
		"Sun, 06 Nov 1994 24:00:00 GMT",
		"Sun, 06 Nov 1994 08:60:37 GMT",
		"Sun, 06 Nov 1994 08:49:61 GMT",
		"Wed, 30 Feb 2026 10:00:00 GMT",
		"Sun, 06 Xyz 1994 08:49:37 GMT",
		"Sun, 06 Nov 19a4 08:49:37 GMT",
		"Sun,06 Nov 1994 08:49:37 GMT  ",
	}
	for _, s := range bad {
		if got, err := ParseHTTPDate(s); err == nil {
			t.Errorf("ParseHTTPDate(%q) = %v, want an error", s, got)
		}
	}
}

func TestOffset(t *testing.T) {
	d := time.Unix(1000, 0)
	cases := []struct {
		local time.Time
		want  int64
	}{
		{time.Unix(1000, 0), 1},                // the server was 0.5 s on: rounds away from zero
		{time.Unix(1000, 400e6), 0},            // 0.1 s
		{time.Unix(1000, 600e6), 0},            // -0.1 s
		{time.Unix(1001, 600e6), -1},           // -1.1 s
		{time.Unix(1000-10800, 500e6), 10800},  // the clock 3 hours behind
		{time.Unix(1000+10800, 500e6), -10800}, // the clock 3 hours ahead
		{time.Unix(1000+10800, 499e6), -10800}, // -10799.999
	}
	for _, c := range cases {
		if got := Offset(d, c.local); got != c.want {
			t.Errorf("Offset(1000, %v) = %d, want %d", c.local.Sub(d), got, c.want)
		}
	}
}

func TestParseSources(t *testing.T) {
	src, err := ParseSources(strings.NewReader("# comment\n\na www.example.org\na  example.net \nb x.example.com\n"))
	if err != nil || len(src) != 3 || src[1] != (Source{"a", "example.net"}) {
		t.Fatalf("ParseSources: %v %v", src, err)
	}
	p := Pools(src)
	if len(p) != 2 || len(p[0]) != 2 || p[1][0].Host != "x.example.com" {
		t.Fatalf("Pools: %v", p)
	}
	for _, in := range []string{
		"", "# only\n",
		"a\n", "a b c.example\n", "A www.example.org\n", "a www.Example.org\n",
		"a localhost\n", "a 192.0.2.1\n", "a .example.org\n", "a example.org.\n",
		"a -x.example.org\n", "a x_y.example.org\n", "a x..example.org\n",
		"a www.example.org\nb www.example.org\n",
		"a https://www.example.org\n",
	} {
		if s, err := ParseSources(strings.NewReader(in)); err == nil {
			t.Errorf("ParseSources(%q) = %v, want an error", in, s)
		}
	}
	var many strings.Builder
	for i := 0; i < 65; i++ {
		many.WriteString("a h" + strings.Repeat("x", i) + ".example\n")
	}
	if _, err := ParseSources(strings.NewReader(many.String())); err == nil {
		t.Error("65 sources accepted")
	}
}

func TestTheModulesSources(t *testing.T) {
	f, err := os.Open("../../../module/lib/time-sources.conf")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	src, err := ParseSources(f)
	if err != nil {
		t.Fatal(err)
	}
	p := Pools(src)
	if len(p) < 3 {
		t.Fatalf("%d pools; the module needs 3", len(p))
	}
	for _, pool := range p {
		if len(pool) < 2 {
			t.Errorf("pool %s has %d source; at least 2, so that one failure is not the pool's", pool[0].Pool, len(pool))
		}
	}
}

func TestLoadRoots(t *testing.T) {
	srv := httptest.NewTLSServer(http.NotFoundHandler())
	defer srv.Close()
	dir := t.TempDir()
	// Android's layout: a text dump of the certificate, then the PEM.
	b := append([]byte("Certificate:\n    Data:\n        Version: 3 (0x2)\n"),
		pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw})...)
	if err := os.WriteFile(filepath.Join(dir, "1a2b3c4d.0"), b, 0o644); err != nil {
		t.Fatal(err)
	}
	os.WriteFile(filepath.Join(dir, "junk.0"), []byte("not a certificate"), 0o644)
	pool, n, err := LoadRoots([]string{"/nonexistent", dir})
	if err != nil || n != 1 || pool == nil {
		t.Fatalf("LoadRoots: %v %d %v", pool, n, err)
	}
	if _, _, err := LoadRoots([]string{"/nonexistent", t.TempDir()}); err == nil {
		t.Error("LoadRoots without any certificate: no error")
	}
}

// testRig: a TLS server (its certificate is for example.com) and a fake DNS
// filter that answers every name with 192.0.2.53 (a public address), which
// dialTo sends to the server.
type testRig struct {
	srv   *httptest.Server
	dns   *fakedns.Server
	cfg   Config
	dates chan []string
}

func newRig(t *testing.T) *testRig {
	t.Helper()
	r := &testRig{dates: make(chan []string, 16)}
	r.srv = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		if req.Method != http.MethodHead {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		select {
		case d := <-r.dates:
			w.Header()["Date"] = d
		default:
		}
		// A redirect, which is not followed.
		w.Header().Set("Location", "https://elsewhere.example.org/")
		w.WriteHeader(http.StatusMovedPermanently)
	}))
	t.Cleanup(r.srv.Close)
	var err error
	if r.dns, err = fakedns.Start(false); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(r.dns.Close)
	roots := x509.NewCertPool()
	roots.AddCert(r.srv.Certificate())
	r.cfg = Config{
		DNS:     r.dns.Addr().String(),
		Roots:   roots,
		Timeout: 5 * time.Second,
		Tries:   2,
		Shuffle: func([]Source) {},
		dialTo:  r.srv.Listener.Addr().String(),
	}
	return r
}

func TestRun(t *testing.T) {
	r := newRig(t)
	now := time.Now()
	r.cfg.Now = func() time.Time { return now }
	date := now.Add(3 * time.Hour).UTC().Truncate(time.Second)
	r.dates <- []string{date.Format(imfFixdate)}
	res := Run(context.Background(), r.cfg, []Source{{"a", "example.com"}})
	if len(res) != 1 || !res[0].OK {
		t.Fatalf("Run: %+v", res)
	}
	// The server's clock was 3 h ahead of "now", within a second.
	if d := res[0].Offset - 10800; d < -1 || d > 1 {
		t.Errorf("offset %d, want about 10800", res[0].Offset)
	}
	var out bytes.Buffer
	Format(&out, res)
	if !strings.HasPrefix(out.String(), "source a 108") || strings.Contains(out.String(), "example") {
		t.Errorf("Format: %q", out.String())
	}
}

func TestRunFailures(t *testing.T) {
	r := newRig(t)
	one := func(host string) Result {
		t.Helper()
		res := Run(context.Background(), r.cfg, []Source{{"a", host}})
		if len(res) != 1 {
			t.Fatalf("Run: %+v", res)
		}
		return res[0]
	}
	// A Date header that is not an IMF-fixdate, or two of them.
	r.dates <- []string{"Sunday, 06-Nov-94 08:49:37 GMT"}
	if got := one("example.com"); got.OK || got.Fail != "date" {
		t.Errorf("malformed Date: %+v", got)
	}
	d := time.Now().UTC().Format(imfFixdate)
	r.dates <- []string{d, d}
	if got := one("example.com"); got.OK || got.Fail != "date" {
		t.Errorf("two Date headers: %+v", got)
	}
	// The certificate is for example.com only.
	if got := one("www.example.org"); got.OK || got.Fail != "tls" {
		t.Errorf("wrong name: %+v", got)
	}
	// A CA the roots do not hold (httptest's servers all share one
	// certificate, so a new one is made).
	saved := r.cfg.Roots
	r.cfg.Roots = x509.NewCertPool()
	r.cfg.Roots.AddCert(selfSigned(t))
	if got := one("example.com"); got.OK || got.Fail != "tls" {
		t.Errorf("unknown authority: %+v", got)
	}
	r.cfg.Roots = saved
	// A name the filter blocks.
	r.dns.SetNX("blocked.example.com")
	if got := one("blocked.example.com"); got.OK || got.Fail != "dns" {
		t.Errorf("NXDOMAIN: %+v", got)
	}
	// Nothing listening.
	r.cfg.dialTo = "127.0.0.1:1"
	if got := one("example.com"); got.OK || got.Fail != "connect" {
		t.Errorf("connection refused: %+v", got)
	}
}

func TestRunPools(t *testing.T) {
	r := newRig(t)
	r.dns.SetNX("gone.example.com")
	r.dns.SetNX("gone2.example.com")
	src := []Source{
		{"a", "gone.example.com"}, {"a", "example.com"}, // the second server answers
		{"b", "gone2.example.com"}, {"b", "gone.example.org"}, {"b", "example.com.x"}, // tries 2: never the third
		{"c", "example.com"},
	}
	r.dns.SetNX("gone.example.org")
	res := Run(context.Background(), r.cfg, src)
	if len(res) != 3 || !res[0].OK || res[1].OK || res[1].Fail != "dns" || !res[2].OK {
		t.Fatalf("Run: %+v", res)
	}
	for _, q := range r.dns.Seen() {
		if strings.Contains(q, "example.com.x") {
			t.Errorf("a third server of pool b was asked: %v", r.dns.Seen())
		}
	}
	var out bytes.Buffer
	Format(&out, res)
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 3 || !strings.HasPrefix(lines[1], "fail b dns") {
		t.Errorf("Format: %q", out.String())
	}
}

func selfSigned(t *testing.T) *x509.Certificate {
	t.Helper()
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "another CA"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &k.PublicKey, k)
	if err != nil {
		t.Fatal(err)
	}
	c, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func TestPublicIPv4(t *testing.T) {
	for a, want := range map[string]bool{
		"192.0.2.53": true, "93.184.216.34": true, "::ffff:93.184.216.34": true,
		"10.1.2.3": false, "172.16.0.1": false, "192.168.1.1": false, "127.0.0.1": false,
		"169.254.1.1": false, "100.64.0.1": false, "0.0.0.0": false, "0.1.2.3": false,
		"224.0.0.1": false, "255.255.255.255": false, "2001:db8::1": false, "::1": false,
	} {
		if got := publicIPv4(netip.MustParseAddr(a)); got != want {
			t.Errorf("publicIPv4(%s) = %v, want %v", a, got, want)
		}
	}
}
