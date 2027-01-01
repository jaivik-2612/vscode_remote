package main

import (
	"context"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	"antumbra/dnsfilter/internal/timecheck"
)

// The time check (-timecheck FILE, MOD2): the Date headers of the servers
// in FILE, one per pool, through the firewall's route into Tor; one line
// per pool on standard output ("source POOL OFFSET" or "fail POOL KIND"),
// never a host name. The module (lib/antumbra.sh, "Time over Tor") runs it
// as uid 2952 with every capability dropped and decides; this only
// measures.
//
// It is in this binary because the module already ships it, for both ABIs,
// built reproducibly and tested in CI; it shares nothing with the filter
// but the privilege check.

// The uids it must never run as: tor's (2950), whose traffic the firewall
// lets out without Tor, and the filter's (2951), which may reach nothing
// but tor's DNSPort. Any other unprivileged uid is redirected into Tor.
var timecheckRefusedUIDs = map[int]string{
	defaultUpstreamUID: "tor's uid, whose connections leave the phone without Tor",
	2951:               "the DNS filter's uid, which the firewall lets reach nothing but tor's DNSPort",
}

const defaultTimecheckCA = "/apex/com.android.conscrypt/cacerts:/system/etc/security/cacerts"

type timecheckOptions struct {
	sources, dns, ca string
	timeout          time.Duration
	allowPrivileged  bool
}

// timecheckRefusal says why this process must not run the check, or "".
func timecheckRefusal(uid int, allowPrivileged bool) string {
	if why, ok := timecheckRefusedUIDs[uid]; ok {
		return fmt.Sprintf("running as uid %d (%s)", uid, why)
	}
	if why, bad := privileged(); bad && !allowPrivileged {
		return why
	}
	return ""
}

func runTimecheck(o timecheckOptions, stdout io.Writer) int {
	if why := timecheckRefusal(os.Getuid(), o.allowPrivileged); why != "" {
		fmt.Fprintf(os.Stderr, "antumbra-dnsfilter: timecheck: refusing to run: %s; start as uid 2952 with every capability dropped\n", why)
		return 1
	}
	setNoNewPrivs()
	f, err := os.Open(o.sources)
	if err != nil {
		fmt.Fprintf(os.Stderr, "antumbra-dnsfilter: timecheck: %v\n", err)
		return 2
	}
	src, err := timecheck.ParseSources(f)
	f.Close()
	if err != nil {
		fmt.Fprintf(os.Stderr, "antumbra-dnsfilter: timecheck: %s: %v\n", o.sources, err)
		return 2
	}
	roots, _, err := timecheck.LoadRoots(strings.Split(o.ca, ":"))
	if err != nil {
		fmt.Fprintf(os.Stderr, "antumbra-dnsfilter: timecheck: %v\n", err)
		return 2
	}
	if o.timeout <= 0 || o.timeout > 2*time.Minute {
		fmt.Fprintln(os.Stderr, "antumbra-dnsfilter: timecheck: -timecheck-timeout must be above 0 and at most 2m")
		return 2
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*o.timeout+5*time.Second)
	defer cancel()
	res := timecheck.Run(ctx, timecheck.Config{DNS: o.dns, Roots: roots, Timeout: o.timeout, Tries: 2}, src)
	timecheck.Format(stdout, res)
	return 0
}
