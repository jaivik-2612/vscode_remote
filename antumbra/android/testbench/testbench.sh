#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The Antumbra test bench (TB1): the CI's virtual phone, by hand, in a web
# browser. The runner's side; the phone's side is phone.sh. Used by
# .github/workflows/antumbra-testbench.yml; README.md next to this file is
# the owner's page.
#
#   testbench.sh settings [FILE]   reads the start file (key=value: minutes,
#                                  android, module) and prints the session's
#                                  settings as key=value lines for
#                                  GITHUB_OUTPUT. TB_IN_MINUTES, TB_IN_ANDROID
#                                  and TB_IN_MODULE, when set and not empty,
#                                  win over the file (workflow_dispatch).
#   testbench.sh secret-check      TB_PASSWORD is set, 12 characters or more,
#                                  one line; prints a sentence, never the value
#   testbench.sh find-build        the newest successful antumbra-android.yml
#                                  run on TB_BRANCH (GH_TOKEN, GH_REPO): id=,
#                                  number=, sha= lines for GITHUB_OUTPUT
#   testbench.sh cloudflared DIR   the pinned cloudflared into DIR, its
#                                  SHA-256 checked (fails closed)
#   testbench.sh proxy-config      nginx's configuration and password file in
#                                  TB_DIR, the password hashed from TB_PASSWORD
#   testbench.sh serve             Xvfb, x11vnc, websockify and nginx with
#                                  HTTP basic auth, all on 127.0.0.1, and the
#                                  window fitter
#   testbench.sh tunnel            the Cloudflare quick tunnel to nginx; a
#                                  missing and a wrong password tried through
#                                  it (refused, or the link is closed again);
#                                  the link in the job summary
#   testbench.sh check URL         the password checks alone, against URL
#   testbench.sh stop              everything above stopped
#
# Nothing listens on any address but 127.0.0.1: the quick tunnel is the only
# way in, and nginx asks every request for the password. The repository and
# its logs are public: the password is only in the environment of the steps
# that need it (secret-check, proxy-config inside serve, tunnel), is never on
# a command line, and only its hash is written down (TB_DIR/htpasswd, mode
# 600, on the runner only). The link alone grants nothing.
#
# Environment:
#   TB_DIR       private directory: logs, pids, the password's hash (never
#                uploaded, never printed)
#   TB_WEB       the web root: the bench's page and noVNC's core (public files)
#   TB_PASSWORD  the repository secret ANTUMBRA_TESTBENCH_PASSWORD
#   TB_USER      the user name the browser asks for (default antumbra)
#   TB_DISPLAY   default :99; TB_SCREEN default 1440x1440x24
#   TB_PORT      nginx's port (default 8090); TB_WS_PORT websockify's (6090),
#                TB_VNC_PORT x11vnc's (5927)
#   TB_NOVNC     noVNC's files (default /usr/share/novnc)
#   TB_MINUTES, TB_PHONE_TIMEOUT, TB_ANDROID, TB_MODULE, TB_BUILD
#                for the summary (tunnel)
#   CLOUDFLARED  the cloudflared binary (tunnel)
#   GITHUB_STEP_SUMMARY, GITHUB_ENV, GITHUB_ACTIONS  on the runner
set -uo pipefail

TB_HOME=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CI_DIR=$(cd "$TB_HOME/../ci" && pwd)

# cloudflared, pinned by version and SHA-256 (the same release Antumbra Live
# pins in antumbra-live.yml): cloudflared-linux-amd64 of release 2026.9.3,
# as its release notes list it, and as the file downloaded from the release
# on 2026-12-03 hashed.
CLOUDFLARED_VERSION=2026.9.3
CLOUDFLARED_SHA256=77e26d8d900e0b8469f416239d14b5f296525fdf79fee6f511ef55609e3fbac2

MIN_MINUTES=10
MAX_MINUTES=300
DEFAULT_MINUTES=60
# Minutes the job has besides the session: the packages, the downloads, the
# phone's start (up to 15 for the boot, about 5 for the module and Welcome),
# the end. The phone's step gets PHONE_MARGIN of them.
JOB_MARGIN=50
PHONE_MARGIN=35
JOB_MAX=360
MIN_PASSWORD=12

TB_USER=${TB_USER:-antumbra}
DISP=${TB_DISPLAY:-:99}
SCREEN=${TB_SCREEN:-1440x1440x24}
PORT=${TB_PORT:-8090}
WS_PORT=${TB_WS_PORT:-6090}
VNC_PORT=${TB_VNC_PORT:-5927}
METRICS=127.0.0.1:20251
NOVNC=${TB_NOVNC:-/usr/share/novnc}

say() { printf '[testbench %s] %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() {
	say "$*"
	exit 1
}

# summary LINE...: the job summary on the runner, else standard output.
summary() {
	if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
		printf '%s\n' "$@" >>"$GITHUB_STEP_SUMMARY"
	else
		printf '%s\n' "$@"
	fi
}

# fail_summary MESSAGE: the run stops, and its summary and an error say why.
fail_summary() {
	summary "## Antumbra test bench: not started" "" "$1"
	if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::error title=Antumbra test bench::$1"; fi
	say "$1"
	exit 1
}

# --- settings ------------------------------------------------------------------

# trim TEXT: without spaces, tabs and carriage returns at either end.
trim() {
	local s=${1//$'\r'/}
	s=${s#"${s%%[![:space:]]*}"}
	s=${s%"${s##*[![:space:]]}"}
	printf '%s' "$s"
}

cmd_settings() {
	local file=${1:-$TB_HOME/start} line key value n=0
	local minutes='' android='' module=''
	if [ -f "$file" ]; then
		while IFS= read -r line || [ -n "$line" ]; do
			n=$((n + 1))
			line=$(trim "$line")
			case $line in '' | '#'*) continue ;; esac
			case $line in
			*=*) ;;
			*) fail_summary "The start file, line $n, is not key=value: write minutes=60, android=16 or module=yes, one per line." ;;
			esac
			key=$(trim "${line%%=*}")
			value=$(trim "${line#*=}")
			key=${key,,}
			value=${value,,}
			case $key in
			minutes) minutes=$value ;;
			android) android=$value ;;
			module) module=$value ;;
			*) say "the start file, line $n: '$key' is not a setting (minutes, android, module); ignored" ;;
			esac
		done <"$file"
	else
		say "no start file at $file: the defaults"
	fi
	if [ -n "${TB_IN_MINUTES:-}" ]; then minutes=$(trim "$TB_IN_MINUTES"); fi
	if [ -n "${TB_IN_ANDROID:-}" ]; then android=$(trim "$TB_IN_ANDROID"); fi
	if [ -n "${TB_IN_MODULE:-}" ]; then module=$(trim "${TB_IN_MODULE,,}"); fi

	case ${minutes:=$DEFAULT_MINUTES} in
	*[!0-9]*) fail_summary "minutes must be a whole number of minutes ($MIN_MINUTES to $MAX_MINUTES), not '$minutes'." ;;
	esac
	# Leading zeros would read as octal in bash's arithmetic.
	minutes=$((10#${minutes:0:6}))
	if [ "$minutes" -lt "$MIN_MINUTES" ]; then
		say "minutes=$minutes is below $MIN_MINUTES: $MIN_MINUTES"
		minutes=$MIN_MINUTES
	elif [ "$minutes" -gt "$MAX_MINUTES" ]; then
		say "minutes=$minutes is above $MAX_MINUTES: $MAX_MINUTES"
		minutes=$MAX_MINUTES
	fi

	# The images and emulator builds are antumbra-android.yml's: Android 16 as
	# its leak test, Android 17 as its "Android 17 leak test" matrix entry.
	local api image target build features
	case ${android:=16} in
	16)
		api=36 image=36 target=default build=16428233 features=''
		;;
	17)
		api=37.0 image=37.0 target=aosp_atd build=16982698
		features=' -feature -GLDMA -feature -GLDMA2 -feature -HasSharedSlotsHostMemoryAllocator'
		;;
	*) fail_summary "android must be 16 or 17, not '$android'." ;;
	esac
	case ${module:=yes} in
	yes | no) ;;
	*) fail_summary "module must be yes (Antumbra on the phone) or no (plain Android), not '$module'." ;;
	esac

	local job=$((minutes + JOB_MARGIN))
	[ "$job" -le "$JOB_MAX" ] || job=$JOB_MAX
	printf '%s\n' \
		"minutes=$minutes" \
		"android=$android" \
		"module=$module" \
		"api_level=$api" \
		"image_api=$image" \
		"target=$target" \
		"emulator_build=$build" \
		"features=$features" \
		"image=android-$image;$target;x86_64" \
		"job_timeout=$job" \
		"phone_timeout=$((minutes + PHONE_MARGIN))"
}

# --- the password ----------------------------------------------------------------

secret_message() {
	local how="Set it once: in the repository on github.com, Settings, then Secrets and variables, then Actions, then New repository secret; name ANTUMBRA_TESTBENCH_PASSWORD, and as its value a password of $MIN_PASSWORD characters or more (a generated one is best) that you use nowhere else. Then start the test bench again."
	local pw=${TB_PASSWORD:-}
	if [ -z "$pw" ]; then
		printf '%s' "The repository secret ANTUMBRA_TESTBENCH_PASSWORD is not set, so the test bench does not start. $how"
		return 1
	fi
	if [ "${#pw}" -lt "$MIN_PASSWORD" ]; then
		printf '%s' "The repository secret ANTUMBRA_TESTBENCH_PASSWORD is shorter than $MIN_PASSWORD characters, so the test bench does not start. $how"
		return 1
	fi
	case $pw in
	*[[:cntrl:]]*)
		printf '%s' "The repository secret ANTUMBRA_TESTBENCH_PASSWORD holds a line break or another control character, which a browser's password box cannot send, so the test bench does not start. $how"
		return 1
		;;
	esac
	printf '%s' "The password (secret ANTUMBRA_TESTBENCH_PASSWORD) is set and long enough."
}

cmd_secret_check() {
	local msg
	if ! msg=$(secret_message); then fail_summary "$msg"; fi
	say "$msg"
}

# --- the build -------------------------------------------------------------------

# The newest successful run of antumbra-android.yml on the branch: this
# repository's own runs only (a push, or a run by hand, both of which need
# write access), of a commit that is still on the branch, as Antumbra Live
# chooses it. A pull request's run could come from a stranger's fork.
cmd_find_build() {
	: "${GH_REPO:?set GH_REPO}" "${TB_BRANCH:?set TB_BRANCH}"
	local runs run='' id number sha created st arts a n missing=()
	runs=$(gh api "repos/$GH_REPO/actions/workflows/antumbra-android.yml/runs?branch=$TB_BRANCH&status=success&per_page=30" \
		--jq '.workflow_runs[] | select(.head_repository.full_name == env.GH_REPO and .repository.full_name == env.GH_REPO
			and (.event == "push" or .event == "workflow_dispatch") and .head_branch == env.TB_BRANCH)
			| [.id, .run_number, .head_sha, .created_at] | @tsv') ||
		fail_summary "The list of Antumbra Android runs could not be read."
	while IFS=$'\t' read -r id number sha created; do
		[ -n "$id" ] || continue
		st=$(gh api "repos/$GH_REPO/compare/$sha...$TB_BRANCH" --jq .status 2>/dev/null) || continue
		if [ "$st" = identical ] || [ "$st" = ahead ]; then
			run=$(printf '%s\t%s\t%s\t%s' "$id" "$number" "$sha" "$created")
			break
		fi
		say "run #$number ($sha) is not on $TB_BRANCH any more ($st): skipped"
	done <<<"$runs"
	[ -n "$run" ] || fail_summary "Antumbra Android has no successful run on $TB_BRANCH, so there is nothing to put on the phone. Start the test bench with module=no for plain Android, or wait for a green Antumbra Android run."
	IFS=$'\t' read -r id number sha created <<<"$run"
	arts=$(gh api "repos/$GH_REPO/actions/runs/$id/artifacts?per_page=100" \
		--jq '.artifacts[] | [.name, (.expired | tostring)] | @tsv') ||
		fail_summary "The files of Antumbra Android run #$number could not be listed."
	for a in module welcome; do
		n="antumbra-android-$a-$number"
		[ "$(awk -F '\t' -v n="$n" '$1 == n { print $2 }' <<<"$arts")" = false ] || missing+=("$n")
	done
	if [ ${#missing[@]} -gt 0 ]; then
		fail_summary "The newest successful build (Antumbra Android run #$number, ${created%%T*}) is older than the 5 days its files are kept: ${missing[*]} expired. Nothing is rebuilt here: a new Antumbra Android run is needed first (any change under antumbra/android/ on the branch starts one), or start the test bench with module=no."
	fi
	say "Antumbra Android run #$number ($id), commit $sha, $created"
	printf '%s\n' "id=$id" "number=$number" "sha=$sha" "created=${created%%T*}"
}

# --- cloudflared -----------------------------------------------------------------

cmd_cloudflared() {
	local d=${1:?usage: testbench.sh cloudflared DIR} got
	case $CLOUDFLARED_SHA256 in
	[0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) [ ${#CLOUDFLARED_SHA256} -eq 64 ] || die "CLOUDFLARED_SHA256 is not a SHA-256: no tunnel" ;;
	*) die "CLOUDFLARED_SHA256 is not set: no tunnel" ;;
	esac
	mkdir -p "$d"
	curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 -o "$d/cloudflared.part" \
		"https://github.com/cloudflare/cloudflared/releases/download/$CLOUDFLARED_VERSION/cloudflared-linux-amd64" ||
		die "cloudflared $CLOUDFLARED_VERSION could not be downloaded"
	got=$(sha256sum <"$d/cloudflared.part" | cut -d ' ' -f 1)
	if [ "$got" != "$CLOUDFLARED_SHA256" ]; then
		rm -f "$d/cloudflared.part"
		die "cloudflared $CLOUDFLARED_VERSION: SHA-256 $got, expected $CLOUDFLARED_SHA256: not used"
	fi
	mv -f "$d/cloudflared.part" "$d/cloudflared"
	chmod 755 "$d/cloudflared"
	say "cloudflared $CLOUDFLARED_VERSION, SHA-256 $got (as pinned)"
	if [ -n "${GITHUB_ENV:-}" ]; then echo "CLOUDFLARED=$d/cloudflared" >>"$GITHUB_ENV"; fi
}

# --- the servers -----------------------------------------------------------------

private_dirs() {
	: "${TB_DIR:?set TB_DIR}" "${TB_WEB:?set TB_WEB}"
	mkdir -p "$TB_DIR/pids" "$TB_DIR/nginx-tmp" "$TB_WEB"
	chmod 700 "$TB_DIR"
}

# start_bg NAME LOG COMMAND...: in a session of its own (it outlives the
# step), its output in LOG, its pid in TB_DIR/pids/NAME, and never with the
# password in its environment.
start_bg() {
	local name=$1 log=$2
	shift 2
	setsid env -u TB_PASSWORD "$@" </dev/null >>"$log" 2>&1 &
	echo $! >"$TB_DIR/pids/$name"
}

running() {
	local pid
	pid=$(cat "$TB_DIR/pids/$1" 2>/dev/null) && [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

stop_one() {
	local pid
	pid=$(cat "$TB_DIR/pids/$1" 2>/dev/null) || return 0
	if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
		kill -TERM "$pid" 2>/dev/null
		for _ in 1 2 3 4 5 6 7 8 9 10; do
			kill -0 "$pid" 2>/dev/null || break
			sleep 0.5
		done
		kill -KILL "$pid" 2>/dev/null
		say "stopped $1"
	fi
	rm -f "$TB_DIR/pids/$1"
}

# wait_port PORT SECONDS: something listens on PORT.
wait_port() {
	local end=$((SECONDS + $2))
	while [ $SECONDS -lt "$end" ]; do
		[ -n "$(ss -Hltn "sport = :$1" 2>/dev/null)" ] && return 0
		sleep 0.5
	done
	return 1
}

# loopback_only PORT: every socket listening on PORT is bound to loopback
# (127.x.x.x or ::1); anything else is named and refused.
loopback_only() {
	local socks bad
	socks=$(ss -Hltn "sport = :$1" 2>/dev/null | awk '{ print $4 }')
	[ -n "$socks" ] || return 1
	bad=$(printf '%s\n' "$socks" | sed 's/%[^:]*:/:/' |
		grep -v -x -E "(127\.[0-9]+\.[0-9]+\.[0-9]+|\[::1\]|\[::ffff:127\.[0-9]+\.[0-9]+\.[0-9]+\]):$1" || true)
	[ -z "$bad" ] && return 0
	say "port $1 listens on: $(printf '%s ' "$bad" | tr '\n' ' ')"
	return 1
}

# The configuration: one server on 127.0.0.1, every location behind HTTP
# basic auth (the user TB_USER, the password's SHA-512 crypt hash, made by
# openssl from standard input), the page and noVNC's core as static files,
# and /websockify passed to websockify. No access log (it would name what
# was opened); the error log stays in TB_DIR. A global rate limit slows
# guessing through the tunnel (every request reaches nginx from 127.0.0.1).
cmd_proxy_config() {
	private_dirs
	local msg hash conf=$TB_DIR/nginx.conf mime=/etc/nginx/mime.types
	msg=$(secret_message) || die "$msg"
	command -v openssl >/dev/null || die "openssl is needed for the password's hash"
	hash=$(printf '%s\n' "$TB_PASSWORD" | openssl passwd -6 -stdin 2>/dev/null) || die "openssl could not hash the password"
	case $hash in "\$6\$"*) ;; *) die "openssl gave no SHA-512 crypt hash" ;; esac
	(
		umask 077
		printf '%s:%s\n' "$TB_USER" "$hash" >"$TB_DIR/htpasswd.part"
	)
	mv -f "$TB_DIR/htpasswd.part" "$TB_DIR/htpasswd"
	chmod 600 "$TB_DIR/htpasswd"
	local types='include /etc/nginx/mime.types;' user=''
	[ -f "$mime" ] || types='types { text/html html; text/css css; application/javascript js mjs; image/svg+xml svg; image/png png; }'
	# On the runner nginx runs as the runner's user, and so do its workers.
	# Started as root (a dry run on a machine of one's own), its workers would
	# be 'nobody', who cannot read the private password file.
	if [ "$(id -u)" = 0 ]; then user="user $(id -un);"; fi
	cat >"$conf" <<-EOF
		# The Antumbra test bench (testbench.sh proxy-config). Generated.
		$user
		worker_processes 1;
		pid $TB_DIR/nginx.pid;
		error_log $TB_DIR/nginx-error.log warn;
		events { worker_connections 128; }
		http {
		    $types
		    default_type application/octet-stream;
		    access_log off;
		    server_tokens off;
		    client_body_temp_path $TB_DIR/nginx-tmp/body;
		    proxy_temp_path $TB_DIR/nginx-tmp/proxy;
		    fastcgi_temp_path $TB_DIR/nginx-tmp/fastcgi;
		    uwsgi_temp_path $TB_DIR/nginx-tmp/uwsgi;
		    scgi_temp_path $TB_DIR/nginx-tmp/scgi;
		    client_max_body_size 1k;
		    limit_req_zone \$server_name zone=bench:1m rate=10r/s;
		    map \$http_upgrade \$connection_upgrade { default upgrade; '' close; }
		    server {
		        listen 127.0.0.1:$PORT;
		        server_name _;
		        root $TB_WEB;
		        index index.html;
		        autoindex off;
		        limit_req zone=bench burst=120 nodelay;
		        limit_req_status 429;
		        auth_basic "Antumbra test bench";
		        auth_basic_user_file $TB_DIR/htpasswd;
		        add_header Cache-Control "no-store" always;
		        add_header Referrer-Policy "no-referrer" always;
		        add_header X-Content-Type-Options "nosniff" always;
		        add_header X-Frame-Options "DENY" always;
		        add_header Content-Security-Policy "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self' wss: ws:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'" always;
		        location = /websockify {
		            proxy_pass http://127.0.0.1:$WS_PORT;
		            proxy_http_version 1.1;
		            proxy_set_header Upgrade \$http_upgrade;
		            proxy_set_header Connection \$connection_upgrade;
		            proxy_set_header Authorization "";
		            proxy_set_header Host 127.0.0.1;
		            proxy_read_timeout 3600s;
		            proxy_send_timeout 3600s;
		            proxy_buffering off;
		        }
		        location / {
		            limit_except GET { deny all; }
		            try_files \$uri \$uri/ =404;
		        }
		    }
		}
	EOF
	chmod 600 "$conf"
	if command -v nginx >/dev/null; then
		nginx -t -q -e "$TB_DIR/nginx-error.log" -p "$TB_DIR" -c "$conf" >>"$TB_DIR/nginx-test.log" 2>&1 ||
			die "nginx does not accept the configuration (its log is private)"
	fi
	say "nginx's configuration: 127.0.0.1:$PORT, basic auth for '$TB_USER' (the password's hash only, mode 600)"
}

# web_root: the bench's page and noVNC's core (and the zlib it imports),
# nothing else: not noVNC's own vnc.html, which takes the server's address
# from the link.
web_root() {
	if [ ! -f "$NOVNC/core/rfb.js" ] || [ ! -d "$NOVNC/vendor/pako" ]; then die "no noVNC at $NOVNC (apt: novnc)"; fi
	rm -rf "${TB_WEB:?}/core" "${TB_WEB:?}/vendor"
	cp -RL "$NOVNC/core" "$NOVNC/vendor" "$TB_WEB/"
	cp "$TB_HOME/web/index.html" "$TB_HOME/web/bench.js" "$TB_HOME/web/bench.css" "$TB_WEB/"
	chmod -R a+rX "$TB_WEB"
}

cmd_serve() {
	local tool
	for tool in Xvfb x11vnc websockify nginx xdotool xwininfo xdpyinfo openssl ss curl; do
		command -v "$tool" >/dev/null || die "$tool is needed (apt: xvfb x11vnc websockify novnc nginx xdotool x11-utils)"
	done
	private_dirs
	web_root
	cmd_proxy_config
	# Nothing below needs the password.
	unset TB_PASSWORD

	start_bg xvfb "$TB_DIR/xvfb.log" Xvfb "$DISP" -screen 0 "$SCREEN" -nolisten tcp -noreset
	for _ in $(seq 1 40); do
		xdpyinfo -display "$DISP" >/dev/null 2>&1 && break
		sleep 0.5
	done
	xdpyinfo -display "$DISP" >/dev/null 2>&1 || die "Xvfb did not start on $DISP"
	if command -v xmessage >/dev/null; then
		start_bg message /dev/null env DISPLAY="$DISP" xmessage -center -buttons '' \
			'The virtual phone is starting. This takes about 10 to 20 minutes.'
	fi

	start_bg x11vnc "$TB_DIR/x11vnc.log" x11vnc -display "$DISP" -localhost -listen 127.0.0.1 -rfbport "$VNC_PORT" \
		-noipv6 -forever -shared -nopw -xkb -noxrecord -nowf -noscr
	wait_port "$VNC_PORT" 30 || die "x11vnc did not start (its log is private)"
	loopback_only "$VNC_PORT" || die "x11vnc listens on more than 127.0.0.1:$VNC_PORT: stopped"

	start_bg websockify "$TB_DIR/websockify.log" websockify --heartbeat 30 "127.0.0.1:$WS_PORT" "127.0.0.1:$VNC_PORT"
	wait_port "$WS_PORT" 30 || die "websockify did not start"
	loopback_only "$WS_PORT" || die "websockify listens on more than 127.0.0.1:$WS_PORT: stopped"

	start_bg nginx "$TB_DIR/nginx-out.log" nginx -g 'daemon off;' -e "$TB_DIR/nginx-error.log" -p "$TB_DIR" -c "$TB_DIR/nginx.conf"
	wait_port "$PORT" 30 || die "nginx did not start (its log is private)"
	loopback_only "$PORT" || die "nginx listens on more than 127.0.0.1:$PORT: stopped"
	local code
	code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$PORT/")
	[ "$code" = 401 ] || die "nginx answered $code without a password, not 401: stopped"

	# Antumbra Live's window fitter (ci/live-stream.sh fit): the phone's
	# window and the emulator's toolbar at the top left, without the
	# toolbar's x and - row; it also removes the starting message.
	start_bg fit "$TB_DIR/fit.log" env ANTUMBRA_LIVE_DIR="$TB_DIR" ANTUMBRA_LIVE_WEB="$TB_WEB" \
		ANTUMBRA_LIVE_DISPLAY="$DISP" bash "$CI_DIR/live-stream.sh" fit
	if [ -n "${GITHUB_ENV:-}" ]; then echo "DISPLAY=$DISP" >>"$GITHUB_ENV"; fi
	say "the screen ($DISP, $SCREEN); x11vnc 127.0.0.1:$VNC_PORT, websockify 127.0.0.1:$WS_PORT, nginx 127.0.0.1:$PORT (basic auth)"
}

# --- the checks through the link ---------------------------------------------------

# http_code URL [AUTH]: the HTTP status for GET URL, with AUTH (user:password)
# given to curl on standard input, never on its command line; 000 when
# nothing answered. DOH and IP (curl --resolve) as set by the tunnel.
DOH=()
RESOLVE=()
http_code() {
	local auth=${2:-} esc
	if [ -n "$auth" ]; then
		esc=${auth//\\/\\\\}
		esc=${esc//\"/\\\"}
		printf 'user = "%s"\n' "$esc" | curl -K - -s -o /dev/null -w '%{http_code}' --max-time 10 "${DOH[@]}" "${RESOLVE[@]}" "$1" 2>/dev/null
	else
		curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${DOH[@]}" "${RESOLVE[@]}" "$1" 2>/dev/null
	fi
}

# cmd_check URL: without a password, refused (401); a wrong one, refused;
# the WebSocket path without a password, refused; the right one, the page
# (200). Exit 0 when all held, 1 when the right password did not get the
# page (the link may still be settling), 2 when a stranger got anything,
# 3 when the link did not answer at all.
cmd_check() {
	local url=${1%/} none wrong ws right wrongpw
	wrongpw="wrong-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
	none=000
	for _ in $(seq 1 30); do
		none=$(http_code "$url/")
		[ "$none" = 000 ] || [ "$none" = 530 ] || [ "$none" = 502 ] || break
		sleep 4
	done
	case $none in
	401) say "ok: no password: refused (401)" ;;
	000 | 502 | 530)
		say "the link did not answer ($none)"
		return 3
		;;
	*)
		say "FAIL: no password: $none, not 401"
		return 2
		;;
	esac
	wrong=$(http_code "$url/" "$TB_USER:$wrongpw")
	ws=$(http_code "$url/websockify")
	if [ "$wrong" != 401 ] || [ "$ws" != 401 ]; then
		say "FAIL: a wrong password: $wrong, the screen's path without one: $ws (both must be 401)"
		return 2
	fi
	say "ok: a wrong password: refused (401); the screen's path without one: refused (401)"
	if [ -z "${TB_PASSWORD:-}" ]; then
		say "the right password not tried (TB_PASSWORD not set here)"
		return 1
	fi
	for _ in 1 2 3 4 5; do
		right=$(http_code "$url/" "$TB_USER:$TB_PASSWORD")
		[ "$right" = 200 ] && break
		sleep 3
	done
	if [ "$right" = 200 ]; then
		say "ok: the right password: the page (200)"
		return 0
	fi
	say "the right password: $right, not 200"
	return 1
}

cmd_tunnel() {
	local url='' ip='' rc host minutes latest hm
	: "${TB_DIR:?set TB_DIR}"
	[ -x "${CLOUDFLARED:-}" ] || die "set CLOUDFLARED to the cloudflared binary ('cloudflared' first)"
	running nginx || die "nginx is not running ('serve' first)"
	start_bg cloudflared "$TB_DIR/cloudflared.log" "$CLOUDFLARED" tunnel --no-autoupdate --metrics "$METRICS" \
		--url "http://127.0.0.1:$PORT"
	for _ in $(seq 1 90); do
		url=$(grep -o -E 'https://[a-z0-9-]+\.trycloudflare\.com' "$TB_DIR/cloudflared.log" 2>/dev/null |
			grep -v -x 'https://api\.trycloudflare\.com' | head -n 1)
		[ -n "$url" ] && break
		running cloudflared || break
		sleep 1
	done
	if [ -z "$url" ]; then
		stop_one cloudflared
		fail_summary "Cloudflare's quick tunnel did not start, so there is no link. Start the test bench again later."
	fi
	for _ in $(seq 1 60); do
		curl -fsS -o /dev/null --max-time 5 "http://$METRICS/ready" 2>/dev/null && break
		sleep 1
	done
	# The new name through Cloudflare's resolver over HTTPS, so that the
	# runner's resolver does not keep an early "no such name"; the address
	# that answered is then used for every check.
	host=${url#https://}
	curl --help all 2>/dev/null | grep -q -- '--doh-url' && DOH=(--doh-url https://1.1.1.1/dns-query)
	for _ in $(seq 1 30); do
		ip=$(curl -s -o /dev/null -w '%{remote_ip}' --max-time 10 "${DOH[@]}" "$url/" 2>/dev/null)
		[ -n "$ip" ] && break
		sleep 2
	done
	if [ -n "$ip" ]; then RESOLVE=(--resolve "$host:443:$ip"); fi
	cmd_check "$url" >"$TB_DIR/check.txt" 2>&1
	rc=$?
	sed 's/^/[testbench] /' "$TB_DIR/check.txt" >&2
	unset TB_PASSWORD
	case $rc in
	0 | 1) ;;
	2)
		stop_one cloudflared
		fail_summary "A request without the right password got through in the check before the session, so the link was closed and the test bench does not start."
		;;
	*)
		stop_one cloudflared
		fail_summary "The link did not answer from GitHub's side, so it could not be shown that a missing or wrong password is refused. The link was closed and the test bench does not start. Start it again: Cloudflare's quick tunnels sometimes take a while."
		;;
	esac
	local module_line="Antumbra's module and Welcome on the phone" build_line=''
	if [ "${TB_MODULE:-yes}" = no ]; then module_line="plain Android (no Antumbra)"; fi
	if [ -n "${TB_BUILD:-}" ]; then build_line="- $TB_BUILD"; fi
	minutes=${TB_MINUTES:-60}
	latest=$(($(date +%s) + (${TB_PHONE_TIMEOUT:-$((minutes + PHONE_MARGIN))} + 2) * 60))
	hm=$(date -u -d "@$latest" '+%H:%M UTC')
	summary "## Antumbra test bench" "" \
		"**Open $url** in your web browser. User name: \`$TB_USER\`. Password: your secret ANTUMBRA_TESTBENCH_PASSWORD." "" \
		"- Android ${TB_ANDROID:-16}, $module_line." \
		"- The phone is ready about 10 to 20 minutes from now; until then the page shows a starting message. It is then yours for **$minutes minutes**, and the session ends by itself (at $hm at the latest)." \
		"- To stop earlier: cancel this run." \
		${build_line:+"$build_line"} \
		"- Checked through the link just now: without a password and with a wrong one, refused; the screen's connection without one, refused.$([ "$rc" = 0 ] && echo ' The right password got the page.')" "" \
		"This is a virtual phone on GitHub's computer, for testing the project; GitHub and Cloudflare carry its screen. Never sign in to real accounts and never type real passwords or personal details in it."
	if [ -n "${GITHUB_ACTIONS:-}" ]; then
		echo "::notice title=Antumbra test bench::Open $url (user $TB_USER, your password). It ends by itself at $hm at the latest."
	fi
	printf 'the link: %s\n' "$url"
}

cmd_stop() {
	: "${TB_DIR:?set TB_DIR}"
	local n
	for n in cloudflared nginx websockify x11vnc fit message xvfb; do stop_one "$n"; done
	rm -f "$TB_DIR/htpasswd"
	return 0
}

case ${1:-} in
settings) cmd_settings "${2:-}" ;;
secret-check) cmd_secret_check ;;
find-build) cmd_find_build ;;
cloudflared) cmd_cloudflared "${2:-}" ;;
proxy-config) cmd_proxy_config ;;
serve) cmd_serve ;;
tunnel) cmd_tunnel ;;
check)
	[ $# -eq 2 ] || die "usage: testbench.sh check URL"
	cmd_check "$2"
	;;
stop) cmd_stop ;;
*) die "usage: testbench.sh settings [FILE]|secret-check|find-build|cloudflared DIR|proxy-config|serve|tunnel|check URL|stop" ;;
esac
