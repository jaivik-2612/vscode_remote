package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestTimecheckFlags(t *testing.T) {
	o, err := parseFlags(nil)
	if err != nil {
		t.Fatal(err)
	}
	if o.timecheck.sources != "" || o.timecheck.dns != "127.0.0.1:5335" || o.timecheck.timeout != 30*time.Second ||
		o.timecheck.ca != "/apex/com.android.conscrypt/cacerts:/system/etc/security/cacerts" {
		t.Errorf("timecheck defaults %+v", o.timecheck)
	}
	o, err = parseFlags([]string{"-timecheck", "/x", "-timecheck-timeout", "10s"})
	if err != nil || o.timecheck.sources != "/x" || o.timecheck.timeout != 10*time.Second {
		t.Errorf("-timecheck /x: %+v %v", o.timecheck, err)
	}
}

// Never as tor's uid (its traffic leaves without Tor) or the filter's,
// whatever -insecure-allow-privileged says; another uid only without
// privileges.
func TestTimecheckRefusal(t *testing.T) {
	for _, uid := range []int{2950, 2951} {
		for _, allow := range []bool{false, true} {
			if why := timecheckRefusal(uid, allow); why == "" {
				t.Errorf("uid %d (allow %v): not refused", uid, allow)
			}
		}
	}
	if why := timecheckRefusal(2952, true); why != "" {
		t.Errorf("uid 2952 with -insecure-allow-privileged: refused: %s", why)
	}
	_, bad := privileged()
	if why := timecheckRefusal(2952, false); (why != "") != bad {
		t.Errorf("uid 2952: refusal %q, privileged %v", why, bad)
	}
}

func TestTimecheckBadInputs(t *testing.T) {
	dir := t.TempDir()
	bad := filepath.Join(dir, "bad.conf")
	os.WriteFile(bad, []byte("not a pool line at all\n"), 0o644)
	good := filepath.Join(dir, "good.conf")
	os.WriteFile(good, []byte("a www.example.org\n"), 0o644)
	var out bytes.Buffer
	for _, o := range []timecheckOptions{
		{sources: filepath.Join(dir, "missing"), ca: dir, timeout: time.Second, allowPrivileged: true},
		{sources: bad, ca: dir, timeout: time.Second, allowPrivileged: true},
		{sources: good, ca: dir, timeout: time.Second, allowPrivileged: true}, // no CA certificates: never TLS without roots
	} {
		if rc := runTimecheck(o, &out); rc != 2 {
			t.Errorf("%+v: exit %d, want 2", o, rc)
		}
	}
	if out.Len() != 0 || strings.Contains(out.String(), "example") {
		t.Errorf("output on bad input: %q", out.String())
	}
}
