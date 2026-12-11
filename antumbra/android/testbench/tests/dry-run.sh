#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The test bench's dry run: everything of testbench.sh that runs without an
# emulator, KVM or the network. The start file's settings and their limits,
# the password check, the build lookup against a fake gh, cloudflared's
# SHA-256 check against a fake download, nginx's configuration with a test
# password, and, when Xvfb, x11vnc, websockify and nginx are installed, the
# whole screen on 127.0.0.1: no password and a wrong one refused, the right
# one let through to the page and to the screen's WebSocket, nothing
# listening beyond 127.0.0.1, and the test password nowhere in the output,
# the logs, the configuration or any process's command line.
#
#   bash tests/dry-run.sh        prints PASS/FAIL/SKIP lines; exits 1 on a FAIL
set -uo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
TB=$HERE/testbench.sh
WORK=$(mktemp -d)
# The test password as a grep pattern file, outside WORK: on grep's own
# command line it would always be found.
PATDIR=$(mktemp -d)
PASS=0 FAIL=0 SKIP=0
PW='dry-run "test" pass\word:42'
export TB_DISPLAY=:97 TB_PORT=18090 TB_WS_PORT=16090 TB_VNC_PORT=15927
export TB_DIR=$WORK/private TB_WEB=$WORK/web
printf '%s\n' "$PW" >"$PATDIR/pw"
unset GITHUB_STEP_SUMMARY GITHUB_ENV GITHUB_ACTIONS TB_PASSWORD TB_IN_MINUTES TB_IN_ANDROID TB_IN_MODULE

cleanup() {
	TB_DIR=$WORK/private bash "$TB" stop >/dev/null 2>&1
	rm -rf "$WORK" "$PATDIR"
}
trap cleanup EXIT

ok() {
	PASS=$((PASS + 1))
	echo "PASS $1"
}
bad() {
	FAIL=$((FAIL + 1))
	echo "FAIL $1${2:+: $2}"
}
skip() {
	SKIP=$((SKIP + 1))
	echo "SKIP $1${2:+: $2}"
}

# expect NAME WANT OUTPUT: OUTPUT holds the line WANT.
expect() {
	if grep -q -x -F -- "$2" <<<"$3"; then ok "$1"; else bad "$1" "no line '$2' in: $(tr '\n' ' ' <<<"$3")"; fi
}

# settings CONTENT: testbench.sh settings on a start file holding CONTENT.
settings() {
	printf '%b' "$1" >"$WORK/start"
	bash "$TB" settings "$WORK/start" 2>"$WORK/settings.err"
}

# --- The settings -----------------------------------------------------------------

# The file in the tree changes with every session asked for: only check that it is read.
if out=$(bash "$TB" settings "$HERE/start" 2>/dev/null) && grep -q -x -E 'minutes=[0-9]+' <<<"$out" &&
	grep -q -x -E 'android=1[67]' <<<"$out" && grep -q -x -E 'module=(yes|no)' <<<"$out"; then
	ok "the start file in the tree: read, its settings valid"
else
	bad "the start file in the tree" "$(tr '\n' ' ' <<<"$out")"
fi

out=$(settings 'minutes=60\nandroid=16\nmodule=yes\n')
expect "Android 16: minutes" minutes=60 "$out"
expect "Android 16: android" android=16 "$out"
expect "Android 16: module" module=yes "$out"
expect "Android 16: the leak test's image" 'image=android-36;default;x86_64' "$out"
expect "Android 16: the leak test's emulator build" emulator_build=16428233 "$out"
expect "Android 16: no extra features" features= "$out"
expect "60 minutes: the job's limit" job_timeout=110 "$out"
expect "60 minutes: the phone step's limit" phone_timeout=95 "$out"

out=$(settings '# a comment\n\n  Minutes = 5 \r\nandroid=17\nmodule=NO\ncolour=blue\n')
expect "minutes below 10: 10" minutes=10 "$out"
expect "Android 17: the Android 17 job's image" 'image=android-37.0;aosp_atd;x86_64' "$out"
expect "Android 17: api-level 37.0" api_level=37.0 "$out"
expect "Android 17: the dev channel's emulator" emulator_build=16982698 "$out"
expect "Android 17: the job's features" 'features= -feature -GLDMA -feature -GLDMA2 -feature -HasSharedSlotsHostMemoryAllocator' "$out"
expect "upper case and spaces read" module=no "$out"
if grep -q "'colour' is not a setting" "$WORK/settings.err"; then ok "an unknown key: named and ignored"; else bad "an unknown key: named and ignored"; fi

out=$(settings 'minutes=1000\n')
expect "minutes above 300: 300" minutes=300 "$out"
expect "300 minutes: the job's limit 350 (at most 360)" job_timeout=350 "$out"
out=$(settings 'minutes=300\n')
expect "300 minutes: the phone step's limit" phone_timeout=335 "$out"
out=$(settings 'minutes=0099\n')
expect "leading zeros: decimal" minutes=99 "$out"
out=$(settings '')
expect "an empty file: the default minutes" minutes=60 "$out"
expect "an empty file: Android 16" android=16 "$out"
expect "an empty file: the module" module=yes "$out"
out=$(TB_IN_MINUTES=120 TB_IN_ANDROID=17 TB_IN_MODULE=no settings 'minutes=30\n')
expect "workflow_dispatch's inputs win: minutes" minutes=120 "$out"
expect "workflow_dispatch's inputs win: android" android=17 "$out"
expect "workflow_dispatch's inputs win: module" module=no "$out"

for bad_file in 'minutes=ten\n' 'minutes=-5\n' 'android=15\n' 'module=maybe\n' 'minutes 60\n'; do
	if settings "$bad_file" >/dev/null 2>&1; then
		bad "refused: $(printf '%b' "$bad_file" | head -n 1)" "accepted"
	else
		ok "refused: $(printf '%b' "$bad_file" | head -n 1)"
	fi
done
sum=$WORK/summary.md
: >"$sum"
GITHUB_STEP_SUMMARY=$sum settings 'android=15\n' >/dev/null 2>&1
if grep -q 'android must be 16 or 17' "$sum"; then ok "a refused setting: the summary says why"; else bad "a refused setting: the summary says why"; fi

# --- The password check -------------------------------------------------------------

: >"$sum"
if GITHUB_STEP_SUMMARY=$sum bash "$TB" secret-check >"$WORK/s1.out" 2>&1; then
	bad "no secret: refused" "accepted"
else
	ok "no secret: refused"
fi
if grep -q 'ANTUMBRA_TESTBENCH_PASSWORD is not set' "$sum" && grep -q 'Secrets and variables' "$sum" &&
	grep -q 'New repository secret' "$sum"; then
	ok "no secret: the summary says how to set it"
else
	bad "no secret: the summary says how to set it" "$(cat "$sum")"
fi
if TB_PASSWORD='short-pw-11' bash "$TB" secret-check >"$WORK/s2.out" 2>&1; then
	bad "11 characters: refused" "accepted"
elif grep -q 'shorter than 12' "$WORK/s2.out" && ! grep -q 'short-pw-11' "$WORK/s2.out"; then
	ok "11 characters: refused, the value not printed"
else
	bad "11 characters: refused, the value not printed" "$(cat "$WORK/s2.out")"
fi
if TB_PASSWORD=$'twelve-chars\nmore' bash "$TB" secret-check >/dev/null 2>&1; then
	bad "a line break: refused" "accepted"
else
	ok "a line break: refused"
fi
if TB_PASSWORD=$PW bash "$TB" secret-check >"$WORK/s3.out" 2>&1; then
	ok "a good password: accepted"
else
	bad "a good password: accepted" "$(cat "$WORK/s3.out")"
fi

# --- The build, against a fake gh ---------------------------------------------------

mkdir -p "$WORK/bin"
cat >"$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
# A fake gh: answers what testbench.sh find-build asks, as jq would print it.
case $2 in
*/workflows/antumbra-android.yml/runs*)
	printf '900\t52\taaaa\t2026-12-01T10:00:00Z\n800\t51\tbbbb\t2026-11-30T10:00:00Z\n'
	;;
*/compare/aaaa...*) echo diverged ;;
*/compare/bbbb...*) echo ahead ;;
*/runs/800/artifacts*)
	printf 'antumbra-android-module-51\t%s\nantumbra-android-welcome-51\tfalse\n' "${FAKE_EXPIRED:-false}"
	;;
*) exit 1 ;;
esac
EOF
chmod +x "$WORK/bin/gh"
out=$(PATH=$WORK/bin:$PATH GH_REPO=owner/repo TB_BRANCH=branch bash "$TB" find-build 2>/dev/null)
expect "the build: a run no longer on the branch is skipped" id=800 "$out"
expect "the build: its run number" number=51 "$out"
: >"$sum"
if PATH=$WORK/bin:$PATH FAKE_EXPIRED=true GH_REPO=owner/repo TB_BRANCH=branch GITHUB_STEP_SUMMARY=$sum \
	bash "$TB" find-build >/dev/null 2>&1; then
	bad "the build: expired files refused" "accepted"
elif grep -q 'expired' "$sum"; then
	ok "the build: expired files refused, the summary says so"
else
	bad "the build: expired files refused, the summary says so"
fi

# --- cloudflared, against a fake download --------------------------------------------

cat >"$WORK/bin/curl" <<'EOF'
#!/usr/bin/env bash
# A fake curl: writes something that is not cloudflared to -o's file.
while [ $# -gt 0 ]; do
	if [ "$1" = -o ]; then echo 'not cloudflared' >"$2"; fi
	shift
done
EOF
chmod +x "$WORK/bin/curl"
if PATH=$WORK/bin:$PATH bash "$TB" cloudflared "$WORK/cfd" >"$WORK/cfd.out" 2>&1; then
	bad "cloudflared: a wrong SHA-256 refused" "accepted"
elif [ ! -e "$WORK/cfd/cloudflared" ] && [ ! -e "$WORK/cfd/cloudflared.part" ] && grep -q 'not used' "$WORK/cfd.out"; then
	ok "cloudflared: a wrong SHA-256 refused, nothing left behind"
else
	bad "cloudflared: a wrong SHA-256 refused, nothing left behind" "$(cat "$WORK/cfd.out")"
fi
rm -f "$WORK/bin/curl"

# --- phone.sh, against a fake adb ------------------------------------------------------

cat >"$WORK/bin/adb" <<'EOF'
#!/usr/bin/env bash
# A fake adb: a booted plain Android that answers what phone.sh asks.
[ "$1" = -s ] && shift 2
case $1 in
get-state) echo device ;;
wait-for-device) ;;
shell)
	case $2 in
	'getprop sys.boot_completed') echo 1 ;;
	'getprop init.svc.bootanim') echo stopped ;;
	'pm path android') echo package:/system/framework/framework-res.apk ;;
	'am get-started-user-state 0') echo RUNNING_UNLOCKED ;;
	'cat /proc/sys/kernel/random/boot_id') echo 0b0b0b0b-0000-4000-8000-000000000000 ;;
	'pidof system_server') echo 709 ;;
	*) ;;
	esac
	;;
esac
EOF
chmod +x "$WORK/bin/adb"
: >"$sum"
if PATH=$WORK/bin:$PATH ANTUMBRA_CI_OUT=$WORK/phone TB_MODULE=no TB_MINUTES=0 TB_PHONE_TIMEOUT=10 GITHUB_STEP_SUMMARY=$sum \
	timeout 120 bash "$HERE/phone.sh" >"$WORK/phone.out" 2>&1 && grep -q 'The phone was ready' "$sum" &&
	grep -q 'The session ended at .*its time was up' "$sum"; then
	ok "phone.sh, module=no: ready, then ended at its time"
else
	bad "phone.sh, module=no" "$(tail -n 5 "$WORK/phone.out")"
fi
: >"$sum"
# The bench's job sets ANTUMBRA_MODULE_ZIP for the real phone: cleared here, as the case is its absence.
if env -u ANTUMBRA_MODULE_ZIP "PATH=$WORK/bin:$PATH" "ANTUMBRA_CI_OUT=$WORK/phone" TB_MODULE=yes TB_MINUTES=0 \
	"GITHUB_STEP_SUMMARY=$sum" timeout 60 bash "$HERE/phone.sh" >"$WORK/phone2.out" 2>&1; then
	bad "phone.sh, module=yes without the module zip: refused" "accepted"
elif grep -q 'did not get ready' "$sum" && grep -q 'no module zip' "$WORK/phone2.out"; then
	ok "phone.sh, module=yes without the module zip: refused, the summary says so"
else
	bad "phone.sh, module=yes without the module zip" "$(tail -n 3 "$WORK/phone2.out")"
fi
rm -f "$WORK/bin/adb"

# --- nginx's configuration ---------------------------------------------------------

if ! command -v openssl >/dev/null; then
	skip "nginx's configuration" "no openssl"
else
	if TB_PASSWORD=$PW bash "$TB" proxy-config >"$WORK/proxy.out" 2>&1; then
		ok "proxy-config with a test password"
	else
		bad "proxy-config with a test password" "$(cat "$WORK/proxy.out")"
	fi
	if [ "$(stat -c %a "$TB_DIR/htpasswd" 2>/dev/null)" = 600 ] && [ "$(stat -c %a "$TB_DIR" 2>/dev/null)" = 700 ]; then
		ok "the password file is mode 600, its directory 700"
	else
		bad "the password file is mode 600, its directory 700"
	fi
	if grep -q -E "^antumbra:\\\$6\\\$[^:]+\$" "$TB_DIR/htpasswd" 2>/dev/null; then
		ok "the password file holds a SHA-512 crypt hash"
	else
		bad "the password file holds a SHA-512 crypt hash"
	fi
	salt=$(cut -d '$' -f 3 "$TB_DIR/htpasswd" 2>/dev/null)
	if [ -n "$salt" ] && [ "$(printf '%s\n' "$PW" | openssl passwd -6 -salt "$salt" -stdin)" = "$(cut -d : -f 2- "$TB_DIR/htpasswd")" ]; then
		ok "the hash is the test password's"
	else
		bad "the hash is the test password's"
	fi
	if grep -q -E '^ *listen 127\.0\.0\.1:18090;$' "$TB_DIR/nginx.conf" && [ "$(grep -c -E '^ *listen ' "$TB_DIR/nginx.conf")" = 1 ]; then
		ok "nginx listens on 127.0.0.1 only"
	else
		bad "nginx listens on 127.0.0.1 only"
	fi
	if grep -q 'auth_basic_user_file' "$TB_DIR/nginx.conf" && [ "$(grep -c 'auth_basic ' "$TB_DIR/nginx.conf")" = 1 ] &&
		! grep -q 'auth_basic off' "$TB_DIR/nginx.conf"; then
		ok "basic auth at the server level, never switched off"
	else
		bad "basic auth at the server level, never switched off"
	fi
	if command -v nginx >/dev/null; then
		if nginx -t -q -e "$TB_DIR/nginx-error.log" -p "$TB_DIR" -c "$TB_DIR/nginx.conf" >/dev/null 2>&1; then
			ok "nginx -t accepts the configuration"
		else
			bad "nginx -t accepts the configuration" "$(nginx -t -e "$TB_DIR/nginx-error.log" -p "$TB_DIR" -c "$TB_DIR/nginx.conf" 2>&1 | tail -n 3)"
		fi
	else
		skip "nginx -t" "no nginx"
	fi
	if TB_PASSWORD=short bash "$TB" proxy-config >/dev/null 2>&1; then
		bad "proxy-config refuses a short password" "accepted"
	else
		ok "proxy-config refuses a short password"
	fi
fi

# --- The whole screen, on 127.0.0.1 ----------------------------------------------------

missing=
for t in Xvfb x11vnc websockify nginx xdotool xwininfo xdpyinfo openssl ss curl; do
	command -v "$t" >/dev/null || missing="$missing $t"
done
[ -f /usr/share/novnc/core/rfb.js ] || missing="$missing novnc"
if [ -n "$missing" ]; then
	skip "the screen on 127.0.0.1" "not installed:$missing"
else
	if TB_PASSWORD=$PW bash "$TB" serve >"$WORK/serve.out" 2>&1; then
		ok "serve: Xvfb, x11vnc, websockify, nginx"
		bad_ports=
		for p in 18090 16090 15927; do
			socks=$(ss -Hltn "sport = :$p" | awk '{ print $4 }')
			if [ -z "$socks" ] || grep -q -v -E '^(127\.0\.0\.1|\[::1\]):' <<<"$socks"; then bad_ports="$bad_ports $p"; fi
		done
		if [ -z "$bad_ports" ]; then ok "nginx, websockify and x11vnc listen on 127.0.0.1 only"; else bad "listening beyond 127.0.0.1:$bad_ports"; fi
		# The page's password checks, as the tunnel step does them.
		if TB_PASSWORD=$PW bash "$TB" check http://127.0.0.1:18090 >"$WORK/check.out" 2>&1; then
			ok "no password and a wrong one refused (401), the right one gets the page (200)"
		else
			bad "the password checks" "$(cat "$WORK/check.out")"
		fi
		if TB_PASSWORD='the-wrong-password' bash "$TB" check http://127.0.0.1:18090 >/dev/null 2>&1; then
			bad "the check fails with the wrong password as the right one"
		else
			ok "the check fails with the wrong password as the right one"
		fi
		esc=${PW//\\/\\\\}
		esc=${esc//\"/\\\"}
		ws() {
			curl -s -i -N --max-time 3 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
				-H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' -H 'Sec-WebSocket-Protocol: binary' "$@" \
				http://127.0.0.1:18090/websockify 2>/dev/null | head -n 1 | tr -d '\r'
		}
		got=$(printf 'user = "antumbra:%s"\n' "$esc" | ws -K -)
		case $got in *' 101 '*) ok "the right password: the screen's WebSocket opens (101)" ;; *) bad "the right password: the screen's WebSocket" "$got" ;; esac
		got=$(ws)
		case $got in *' 401 '*) ok "no password: the screen's WebSocket refused (401)" ;; *) bad "no password: the screen's WebSocket" "$got" ;; esac
		got=$(curl -s -o /dev/null -w '%{http_code}' -u 'antumbra:wrong' http://127.0.0.1:18090/core/rfb.js)
		if [ "$got" = 401 ]; then ok "a wrong password: noVNC's files refused (401)"; else bad "a wrong password: noVNC's files" "$got"; fi
		got=$(printf 'user = "antumbra:%s"\n' "$esc" | curl -K - -s -o /dev/null -w '%{http_code} %{content_type}' http://127.0.0.1:18090/core/rfb.js)
		case $got in "200 application/javascript"*) ok "the right password: noVNC's core as JavaScript" ;; *) bad "noVNC's core" "$got" ;; esac
		got=$(printf 'user = "antumbra:%s"\n' "$esc" | curl -K - -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18090/vnc.html)
		if [ "$got" = 404 ]; then ok "noVNC's own vnc.html is not served"; else bad "noVNC's own vnc.html" "$got"; fi
		got=$(printf 'user = "antumbra:%s"\n' "$esc" | curl -K - -s -o /dev/null -w '%{http_code}' -X POST http://127.0.0.1:18090/)
		if [ "$got" = 403 ]; then ok "POST refused"; else bad "POST refused" "$got"; fi
		if grep -a -q -F -f "$PATDIR/pw" /proc/[0-9]*/cmdline 2>/dev/null; then
			bad "the test password on a process's command line"
		else
			ok "the test password on no process's command line"
		fi
		if grep -a -q -F -f "$PATDIR/pw" /proc/[0-9]*/environ 2>/dev/null; then
			bad "the test password in a running server's environment"
		else
			ok "the test password in no running server's environment"
		fi
	else
		bad "serve" "$(tail -n 5 "$WORK/serve.out")"
	fi
	bash "$TB" stop >"$WORK/stop.out" 2>&1
	sleep 1
	left=
	for p in 18090 16090 15927; do [ -z "$(ss -Hltn "sport = :$p")" ] || left="$left $p"; done
	if [ -z "$left" ] && [ ! -e "$TB_DIR/htpasswd" ]; then ok "stop: every port closed, the password's hash removed"; else bad "stop" "still listening:$left"; fi
fi

# --- The password nowhere ----------------------------------------------------------------

if grep -r -a -q -F -f "$PATDIR/pw" "$WORK" 2>/dev/null; then
	bad "the test password in an output, a log or a file" "$(grep -r -a -l -F -f "$PATDIR/pw" "$WORK")"
else
	ok "the test password in no output, log or file ($(find "$WORK" -type f | wc -l) files)"
fi

echo "dry run: $PASS passed, $FAIL failed, $SKIP skipped"
[ "$FAIL" -eq 0 ]
