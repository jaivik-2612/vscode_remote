#!/bin/sh
# shellcheck source-path=SCRIPTDIR
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Antumbra module: unit tests of the functions in lib/antumbra.sh that take
# no action on the system (parsing and checking).
#
# Usage: tests/unit.sh [SHELL...]
#   Runs the tests under each SHELL (default: sh, plus dash, busybox sh and
#   mksh when they are installed; set MKSH to Android's mksh). Needs no
#   root. Exits 1 if any test fails.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
MODULE=$(cd "$HERE/.." && pwd)

if [ "${1-}" != --inner ]; then
	shells=${*:-}
	if [ -z "$shells" ]; then
		shells='sh'
		command -v dash >/dev/null 2>&1 && shells="$shells dash"
		command -v busybox >/dev/null 2>&1 && shells="$shells busybox"
		if [ -n "${MKSH:-}" ]; then
			shells="$shells $MKSH"
		elif command -v mksh >/dev/null 2>&1; then
			shells="$shells mksh"
		fi
	fi
	rc=0
	for s in $shells; do
		echo "== $s"
		# UNIT_SHELL: the shell the kit's tests run tests/ph3-snapshot.sh in.
		if [ "$s" = busybox ]; then
			UNIT_SHELL='busybox sh' busybox sh "$0" --inner || rc=1
		else
			UNIT_SHELL=$s "$s" "$0" --inner || rc=1
		fi
	done
	exit "$rc"
fi

# shellcheck disable=SC2034 # read by lib/antumbra.sh
MODDIR=$MODULE
# shellcheck source=../lib/antumbra.sh
. "$MODULE/lib/antumbra.sh"
LOGDIR=$(mktemp -d)
trap 'rm -rf "$LOGDIR"' EXIT
REAL_TB=$TB

fails=0
# The phone process as phone_proc reports it, "PID:START" ("-": not
# running); a stand-in for the watch's tests (the real phone_proc is tested
# below, on this host's processes).
FAKE_PROC=1234:5678
phone_proc() {
	[ "$FAKE_PROC" != - ] || return 1
	echo "$FAKE_PROC"
}
ok() { printf '  ok    %s\n' "$1"; }
bad() {
	printf '  FAIL  %s\n' "$1"
	fails=$((fails + 1))
}
expect() { # DESCRIPTION EXPECTED ACTUAL
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2], got [$3]"; fi
}

# --- cell_gate_owner_ok: the gate's owner and mode (the real check, with this
# host's stat in place of Android's toybox) -----------------------------------
go() { (TB=; cell_gate_owner_ok "$1") && echo yes || echo no; }
gf=$LOGDIR/gate-owner
printf 'phone\n' >"$gf"
if [ "$(id -u)" = 0 ]; then
	for m in 600 400 644 640 604 4755; do
		chmod "$m" "$gf"
		expect "cell_gate_owner_ok: root's, mode $m" yes "$(go "$gf")"
	done
	for m in 620 602 660 606 666 670 607 2777; do
		chmod "$m" "$gf"
		expect "cell_gate_owner_ok: root's, mode $m (group or others may write)" no "$(go "$gf")"
	done
	chmod 600 "$gf"
	chown 1:0 "$gf"
	expect "cell_gate_owner_ok: another owner" no "$(go "$gf")"
else
	chmod 600 "$gf"
	expect "cell_gate_owner_ok: not root's (this user's)" no "$(go "$gf")"
fi
expect "cell_gate_owner_ok: no file" no "$(go "$LOGDIR/none")"
expect "cell_gate_owner_ok: Android's toybox is the module's stat" "/system/bin/toybox" "$REAL_TB"

# The gate for every test below: a file the tests write, with the owner
# check replaced (FAKE_GATE_OWNER=bad: another owner, or group or others
# may write). Until the WEL8 tests near the end, it allows Phone mode, so
# that the tests of Phone mode (SES_CELL=phone) find it allowed.
CELL_GATE_FILE=$LOGDIR/antumbra-cell
cell_gate_owner_ok() { [ "${FAKE_GATE_OWNER:-ok}" = ok ]; }
CELL_EMULATOR=0
printf 'phone\n' >"$CELL_GATE_FILE"
CELL_GATE=phone SES_GATE=phone CELL_GATE_SEEN=phone

# --- ipv4_port ---------------------------------------------------------------
for a in 1.2.3.4:443 255.255.255.255:65535 10.0.0.1:1; do
	if ipv4_port "$a"; then ok "ipv4_port accepts $a"; else bad "ipv4_port refuses $a"; fi
done
for a in 1.2.3.4 1.2.3:443 1.2.3.4.5:443 256.1.1.1:443 1.2.3.4:0 1.2.3.4:65536 \
	'[::1]:443' 1.2.3.4:44a :443 1.2.3.4: a.b.c.d:1 1.2.3.4:1234567; do
	if ipv4_port "$a"; then bad "ipv4_port accepts $a"; else ok "ipv4_port refuses $a"; fi
done

# --- bridges_check -------------------------------------------------------------
FP=0123456789ABCDEF0123456789abcdef01234567
f=$LOGDIR/bridges
check() { # DESCRIPTION EXPECTED(plain|pt|fail) LINES...
	_d=$1 _e=$2
	shift 2
	printf '%s\n' "$@" >"$f"
	_out=$(bridges_check "$f")
	_rc=$?
	if [ "$_e" = fail ]; then
		if [ "$_rc" -ne 0 ]; then ok "$_d (refused: $_out)"; else bad "$_d: accepted ($_out)"; fi
	else
		expect "$_d" "$_e" "$_out"
	fi
}
check "plain bridge" plain "1.2.3.4:443"
check "plain bridge with fingerprint" plain "1.2.3.4:443 $FP"
check "two plain bridges and a blank line" plain "1.2.3.4:443" "" "5.6.7.8:9001 $FP"
check "obfs4 bridge" pt "obfs4 1.2.3.4:443 $FP cert=abc+/= iat-mode=0"
check "webtunnel bridge" pt "webtunnel [2001:db8::1]:443 $FP url=https://example.org/x ver=0.0.1"
check "meek_lite bridge" pt "meek_lite 192.0.2.2:80 url=https://meek.example/ front=cdn.example"
check "plain then obfs4" pt "1.2.3.4:443" "obfs4 5.6.7.8:443 $FP cert=x iat-mode=0"
check "no bridges" fail ""
check "snowflake" fail "snowflake 192.0.2.3:80 $FP url=https://x/ fronts=a.com,b.com"
check "unknown transport" fail "obfs3 1.2.3.4:443"
check "quote" fail '1.2.3.4:443 "x'
check "backslash" fail '1.2.3.4:443 \x'
check "control character" fail "$(printf '1.2.3.4:443\tx')"
check "non-ASCII" fail "$(printf '1.2.3.4:443 \303\251')"
check "IPv6 plain bridge" fail "[2001:db8::1]:443 $FP"
check "obfs4 without address" fail "obfs4"
check "obfs4 with IPv6 address" fail "obfs4 [2001:db8::1]:443 $FP cert=x"
check "obfs4 without cert" fail "obfs4 1.2.3.4:443 $FP iat-mode=0"
check "webtunnel without url" fail "webtunnel [2001:db8::1]:443 $FP ver=0.0.1"
check "short fingerprint" fail "1.2.3.4:443 0123"
check "bad fingerprint" fail "1.2.3.4:443 0123456789ABCDEF0123456789abcdef0123456Z"
check "double space" fail "1.2.3.4:443  $FP"
check "leading space" fail " 1.2.3.4:443"
check "trailing comma (extra columns)" fail "1.2.3.4:443 $FP, mac=new, admin=0"
long=$(printf '%601s' x | tr ' ' a)
check "too long" fail "1.2.3.4:443 $long"
twenty_one=
i=0
while [ "$i" -lt 21 ]; do
	twenty_one="$twenty_one 10.0.0.$i:443"
	i=$((i + 1))
done
# shellcheck disable=SC2086 # one argument per bridge
check "21 bridges" fail $twenty_one
# shellcheck disable=SC2086
set -- $twenty_one
shift
check "20 bridges" plain "$@"

# --- row_get -------------------------------------------------------------------------
row='Row: 0 started=1, tor_mode=bridges, mac=new, session_id=00ff00ff00ff00ff'
expect "row_get started" 1 "$(row_get "$row" started)"
expect "row_get tor_mode" bridges "$(row_get "$row" tor_mode)"
expect "row_get mac" new "$(row_get "$row" mac)"
expect "row_get last column" 00ff00ff00ff00ff "$(row_get "$row" session_id)"
expect "row_get missing column" "" "$(row_get "$row" admin)"
expect "row_get not a row" "" "$(row_get 'No result found.' started)"
expect "row_get other row" "" "$(row_get 'Row: 1 started=1' started)"
expect "row_get prefix of a name" "" "$(row_get 'Row: 0 xstarted=1' started)"
expect "row_get empty value" "" "$(row_get 'Row: 0 started=, mac=new' started)"

# --- torctl_ok -----------------------------------------------------------------------
CR=$(printf '\r')
r="250 OK$CR
250-version=0.4.9.14$CR
250 OK$CR
250 closing connection$CR"
if torctl_ok "$r" 1; then ok "torctl_ok: auth + GETINFO"; else bad "torctl_ok: auth + GETINFO"; fi
r="250 OK$CR
250 OK$CR"
if torctl_ok "$r" 1; then ok "torctl_ok: without the QUIT reply"; else bad "torctl_ok: without the QUIT reply"; fi
r="515 Authentication failed: Wrong length on authentication cookie.$CR"
if torctl_ok "$r" 1; then bad "torctl_ok: auth failure accepted"; else ok "torctl_ok: auth failure"; fi
r="250 OK$CR
552 Unrecognized option$CR
250 closing connection$CR"
if torctl_ok "$r" 1; then bad "torctl_ok: 552 accepted"; else ok "torctl_ok: 552"; fi
if torctl_ok "" 1; then bad "torctl_ok: empty accepted"; else ok "torctl_ok: empty"; fi
r="250 OK$CR"
if torctl_ok "$r" 1; then bad "torctl_ok: missing command reply accepted"; else ok "torctl_ok: missing command reply"; fi

# --- JSON helpers --------------------------------------------------------------------
expect "json_str" '"abc 1.2"' "$(json_str 'abc 1.2')"
expect "json_str drops quotes and backslashes" '"ab"' "$(json_str 'a"\b')"
expect "json_str empty" null "$(json_str '')"
expect "json_int" 42 "$(json_int 42)"
expect "json_int not a number" null "$(json_int 4x)"
expect "json_bool" true "$(json_bool 1)"
expect "json_bool false" false "$(json_bool 0)"

# --- settings.conf -------------------------------------------------------------------
# A fake 'settings' for settings_apply, and getprop for is_lineage.
mkdir -p "$LOGDIR/bin"
cat >"$LOGDIR/bin/settings" <<'EOF'
#!/bin/sh
echo "$*" >>"$SETTINGS_LOG"
EOF
chmod 0755 "$LOGDIR/bin/settings"
settings_put() { "$LOGDIR/bin/settings" put global "$1" "$2"; }
SETTINGS_LOG=$LOGDIR/settings.log
export SETTINGS_LOG
getprop() {
	case $1 in
	ro.lineage.version) printf '%s' "${FAKE_LINEAGE-}" ;;
	ro.boot.qemu) printf '%s' "${FAKE_QEMU-}" ;;
	esac
}
FAKE_LINEAGE=
FAKE_QEMU=1
settings_apply >/dev/null
logged() { grep -q "$1" "$SETTINGS_LOG"; }
n=$(grep -c '^put global ' "$SETTINGS_LOG")
expect "settings_apply on the emulator: 13 values" 13 "$n"
if logged restricted_networking_mode; then
	bad "restricted_networking_mode set on the emulator"
else
	ok "restricted_networking_mode not set on the emulator"
fi
for kv in 'captive_portal_mode 0' 'ntp_server 127.0.0.1' 'private_dns_mode off' 'tether_offload_disabled 1' \
	'mobile_data 0' 'mobile_data_always_on 0' 'enable_cellular_on_boot 0'; do
	if logged "^put global $kv\$"; then ok "$kv (emulator)"; else bad "$kv (emulator)"; fi
done
if logged airplane_mode_radios; then
	bad "airplane_mode_radios set by settings_apply"
else
	ok "airplane_mode_radios not set by settings_apply (the cell radio's watch narrows it)"
fi
: >"$SETTINGS_LOG"
FAKE_LINEAGE=23.2-20261009-NIGHTLY-hotdog
FAKE_QEMU=
settings_apply >/dev/null
n=$(grep -c '^put global ' "$SETTINGS_LOG")
expect "settings_apply on LineageOS (the phone): 14 values" 14 "$n"
if logged '^put global restricted_networking_mode 1$'; then
	ok "restricted_networking_mode 1 on LineageOS"
else
	bad "restricted_networking_mode 1 on LineageOS"
fi
for kv in 'mobile_data 0' 'mobile_data_always_on 0' 'enable_cellular_on_boot 0'; do
	if logged "^put global $kv\$"; then ok "$kv on the phone"; else bad "$kv on the phone"; fi
done
if logged airplane_mode_radios; then bad "airplane_mode_radios set by settings_apply on the phone"; fi
# The keys uninstall.sh and customize.sh read from settings.conf.
keys=$(sed -n -e 's/^lineage://' -e 's/^phone://' -e 's/^cell://' -e 's/^\([a-z0-9_]*\)=.*/\1/p' "$SETTINGS_CONF" | tr '\n' ' ')
expect "settings.conf keys for settings.orig" \
	"captive_portal_mode captive_portal_detection_enabled ntp_server assisted_gps_enabled wifi_scan_always_enabled ble_scan_always_enabled private_dns_mode network_recommendations_enabled tether_offload_disabled non_persistent_mac_randomization_force_enabled restricted_networking_mode mobile_data mobile_data_always_on enable_cellular_on_boot airplane_mode_radios " \
	"$keys"
expect "the narrowed list in settings.conf is CELL_RADIOS" "$CELL_RADIOS" \
	"$(sed -n 's/^cell:airplane_mode_radios=//p' "$SETTINGS_CONF")"

# --- ports_bad: who holds the service ports (fixtures in PROC_NET) --------------
P=$LOGDIR/net
mkdir -p "$P"
H='  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode'
H6='  sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode'
tcp_line() { # LOCAL REMOTE STATE UID
	printf '   0: %s %s %s 00000000:00000000 00:00000000 00000000 %5s        0 1234 1 0000000000000000 100 0 0 10 0\n' "$1" "$2" "$3" "$4"
}
udp_line() { # LOCAL STATE UID
	printf '  100: %s 00000000:0000 %s 00000000:00000000 00:00000000 00000000 %5s        0 4321 2 0000000000000000 0\n' "$1" "$2" "$3"
}
reset_net() {
	printf '%s\n' "$H" >"$P/tcp"
	printf '%s\n' "$H" >"$P/udp"
	printf '%s\n' "$H6" >"$P/tcp6"
	printf '%s\n' "$H6" >"$P/udp6"
}
pb() { PROC_NET=$P ports_bad | sort | tr '\n' ';'; }
reset_net
expect "ports_bad: nothing listening" "" "$(pb)"
# tor and the filter on their ports; an app's connection redirected to
# 9040 (remote port 9040); tor's accepted connection; a TIME_WAIT entry
# (uid 0); the filter's upstream socket; another app on other ports.
{
	tcp_line 0100007F:2350 00000000:0000 0A 2950
	tcp_line 0100007F:14D7 00000000:0000 0A 2951
	tcp_line 0100007F:1504 00000000:0000 0A 2951
	tcp_line 0A00020F:9C40 5DB8D822:0050 01 10100
	tcp_line 0100007F:2350 0100007F:9C41 01 2950
	tcp_line 0100007F:2350 0100007F:9C42 06 0
	tcp_line 0100007F:9C43 0100007F:2350 01 10100
	tcp_line 0100007F:1F90 00000000:0000 0A 10200
} >>"$P/tcp"
{
	udp_line 0100007F:235D 07 2950
	udp_line 0100007F:14D7 07 2951
	udp_line 0100007F:C350 01 2951
} >>"$P/udp"
expect "ports_bad: tor and the filter on their ports" "" "$(pb)"
tcp_line 00000000:2350 00000000:0000 0A 10200 >>"$P/tcp"
expect "ports_bad: an app on 0.0.0.0:9040" "9040/tcp held by uid 10200;" "$(pb)"
reset_net
tcp_line 0100007F:2350 00000000:0000 0A 10200 >>"$P/tcp"
udp_line 0100007F:14D7 07 10200 >>"$P/udp"
tcp_line 0100007F:1504 00000000:0000 0A 0 >>"$P/tcp"
expect "ports_bad: TransPort, filter and status page taken" \
	"5335/udp held by uid 10200;5380/tcp held by uid 0;9040/tcp held by uid 10200;" "$(pb)"
reset_net
tcp_line 00000000000000000000000000000000:2350 00000000000000000000000000000000:0000 0A 10200 >>"$P/tcp6"
udp_line 0000000000000000FFFF00000100007F:235D 07 10300 >>"$P/udp6"
expect "ports_bad: an app on [::]:9040 and [::ffff:127.0.0.1]:9053" \
	"9040/tcp held by uid 10200;9053/udp held by uid 10300;" "$(pb)"
reset_net
# Bound to another address: cannot receive what is sent to 127.0.0.1.
tcp_line 0A00020F:2350 00000000:0000 0A 10200 >>"$P/tcp"
udp_line 0100A8C0:14D7 07 1000 >>"$P/udp"
# A UDP socket on 9040 or 5380: no service uses UDP there.
udp_line 0100007F:2350 07 10200 >>"$P/udp"
expect "ports_bad: other addresses and unused protocols are ignored" "" "$(pb)"
reset_net
# A connected UDP socket on 5335 counts.
udp_line 0100007F:14D7 01 10200 >>"$P/udp"
expect "ports_bad: a connected UDP socket on 5335" "5335/udp held by uid 10200;" "$(pb)"
reset_net
# Android's mDNS (uid 1020) on 0.0.0.0:5353, as the emulator showed it at
# boot: not a service port, so not a squatter.
udp_line 00000000:14E9 07 1020 >>"$P/udp"
expect "ports_bad: Android's mDNS on 0.0.0.0:5353 is not a service port" "" "$(pb)"
rm -f "$P/tcp"
expect "ports_bad: /proc/net/tcp unreadable fails closed" "$P/tcp is unreadable;" "$(pb)"
if PROC_NET=$P listeners_ok; then bad "listeners_ok with tcp unreadable"; else ok "listeners_ok false when unreadable"; fi
reset_net
if PROC_NET=$P listeners_ok; then ok "listeners_ok true with nothing listening"; else bad "listeners_ok: $PORTS_BAD"; fi

# --- start_dnsfilter: the CI's query-log switch, on the emulator only ----------
# A stand-in antumbra-run records its arguments; getprop answers from PROPS.
BIN=$LOGDIR/bin
PRIV=$LOGDIR/priv
mkdir -p "$BIN" "$PRIV"
RUN_ARGS=$LOGDIR/run-args
export RUN_ARGS
# shellcheck disable=SC2016 # expanded by the stand-in, not here
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >"$RUN_ARGS"\n' >"$BIN/antumbra-run"
: >"$BIN/antumbra-dnsfilter"
chmod 755 "$BIN/antumbra-run" "$BIN/antumbra-dnsfilter"
PROPS=
getprop() { printf '%s\n' "$PROPS" | sed -n "s/^$1=//p"; }
sd_flags() { # PROPS: start_dnsfilter's flags after the two list paths
	PROPS=$1
	rm -f "$RUN_ARGS"
	start_dnsfilter
	wait
	sed 's/.*dnsfilter\.list -list [^ ]*dnsfilter\.list *//' "$RUN_ARGS"
}
expect "start_dnsfilter: no query log on a phone, even with the switch" "" \
	"$(sd_flags 'debug.antumbra.log_queries=1')"
expect "start_dnsfilter: no query log on the emulator without the switch" "" "$(sd_flags 'ro.boot.qemu=1')"
expect "start_dnsfilter: the CI switch on the emulator" "-debug-log-queries -status-refresh 0" \
	"$(sd_flags "$(printf 'ro.boot.qemu=1\ndebug.antumbra.log_queries=1')")"

# --- The cell radio: parsers ---------------------------------------------------------
# Dumps shaped like Android 16's (TelecomServiceImpl, CallsManager, Call,
# Analytics; TelephonyRegistry), with nothing but placeholders where a
# number would be.

# telecom_fixture HISTORY STATE...: 'dumpsys telecom' with one live call per
# STATE and one Analytics entry per call in HISTORY, laid out as Android 16
# prints them (TelecomServiceImpl, CallsManager, Call.toString,
# Analytics.CallInfoImpl.toString under an IndentingPrintWriter).
# HISTORY is N (calls 1 to N, ordinary, ended) or a list of words: N (call
# N, ordinary, ended), N:KIND, or id:ID (an entry whose id is not
# TC@<number>). KIND: e (isEmergency: true), ecall or ecbm (in
# callProperties), missed (missedReason: [emergency] on an ordinary call),
# - (no isEmergency line), x (isEmergency: maybe), np (no callProperties
# line), 2 (two isEmergency lines), gone (no entry), noend (no endTime
# line), badend (endTime: soon), open (an ordinary call not ended yet:
# endTime: 0), or any of them with +open (not ended yet). An entry ends
# (endTime, milliseconds since the epoch) unless it is open. STATE is a
# call state, with :voip (a VoIP call), :ecall or :ecbm (in its prop=) and
# @N (its number; else 1, 2, ... in order).
tf_entry() { # ID KIND
	printf '  Call %s: {\n' "$1"
	echo '      startTime: 0'
	case $2 in
	*open) echo '      endTime: 0' ;;
	noend) ;;
	badend) echo '      endTime: soon' ;;
	*) echo '      endTime: 1000000000000' ;;
	esac
	printf '      %s\n' 'direction: OUTGOING' 'isAdditionalCall: false' 'isInterrupted: false'
	case ${2%+open} in
	e) echo '      isEmergency: true' ;;
	-) ;;
	x) echo '      isEmergency: maybe' ;;
	2) printf '      isEmergency: false\n      isEmergency: false\n' ;;
	*) echo '      isEmergency: false' ;;
	esac
	echo '      callTechnologies: [IMS ]'
	echo '      callTerminationReason: DisconnectCause [ Code: (LOCAL) Label: () Description: () Reason: (LOCAL) Tone: (-1) ]'
	if [ "${2%+open}" = missed ]; then echo '      missedReason: [emergency]'; else echo '      missedReason: []'; fi
	echo '      connectionService: com.android.phone/com.android.services.telephony.TelephonyConnectionService'
	echo '      isVideoCall: false'
	echo '      inCallServices: ['
	echo '          name: ComponentInfo{com.android.dialer/com.android.incallui.InCallServiceImpl} type: 1 is crashed: false service last time in ms: 0'
	echo '      ]'
	case ${2%+open} in
	ecall) echo '      callProperties: [ HD ecall]' ;;
	ecbm) echo '      callProperties: [ ecbm]' ;;
	np) ;;
	*) echo '      callProperties: [ HD]' ;;
	esac
	echo '      callSource: CALL_SOURCE_UNSPECIFIED'
	echo '  }'
	echo '  '
}
telecom_fixture() {
	_tf_h=$1
	shift
	echo 'CallsManager: '
	echo '  mCalls: '
	_tf_i=0
	for _tf_s in "$@"; do
		_tf_i=$((_tf_i + 1))
		_tf_n=$_tf_i
		case $_tf_s in *@*)
			_tf_n=${_tf_s#*@}
			_tf_s=${_tf_s%@*}
			;;
		esac
		_tf_v=false
		_tf_p=
		case $_tf_s in
		*:voip) _tf_v=true ;;
		*:ecall) _tf_p=' HD ecall' ;;
		*:ecbm) _tf_p=' ecbm' ;;
		esac
		_tf_s=${_tf_s%%:*}
		printf '    [Call id=TC@%s, state=%s, tpac=ComponentInfo{com.android.phone/com.android.services.telephony.TelephonyConnectionService}, ***, UserHandle{0}, cmgr=null, handle=tel:***, vidst=A, childs(0), has_parent(false), cap=[ hld mut], prop=[%s]], voip=%s\n' \
			"$_tf_n" "$_tf_s" "$_tf_p" "$_tf_v"
	done
	echo '  mCallAudioManager: '
	echo '    [Call id=TC@77, state=ACTIVE] listed by another section'
	echo '  mPendingRedirectedOutgoingCallInfo:'
	echo 'PhoneAccountRegistrar: '
	echo '  mPhoneAccounts:'
	echo 'Analytics:'
	case $_tf_h in
	*[!0-9]*) _tf_list=$_tf_h ;;
	*)
		_tf_list=
		_tf_i=1
		while [ "$_tf_i" -le "$_tf_h" ]; do
			_tf_list="$_tf_list $_tf_i"
			_tf_i=$((_tf_i + 1))
		done
		;;
	esac
	for _tf_w in $_tf_list; do
		case $_tf_w in
		id:*) tf_entry "${_tf_w#id:}" o ;;
		*:gone) ;;
		*:*) tf_entry "TC@${_tf_w%%:*}" "${_tf_w#*:}" ;;
		*) tf_entry "TC@$_tf_w" o ;;
		esac
	done
	echo '  CSW.aC: 3.50'
	echo '  Hardware Version: '
	echo '  Past analytics dumps: '
	echo 'Flag Configurations: '
	echo 'TransactionManager:'
	echo 'Historical Events:'
	echo '  CallTC@1 [2026-10-15 10:00:00.000](MO - outgoing)'
}

# registry_fixture RADIO PHONE0 [PHONE1]: 'dumpsys telephony.registry' with
# mRadioPowerState=RADIO and, per phone, "CALL RINGING FOREGROUND BACKGROUND
# ECBM SCBM" (the second phone idle unless given; "-" leaves it out).
registry_fixture() {
	_rf_radio=$1
	_rf_p0=$2
	_rf_p1=${3-0 0 0 0 0 0}
	echo 'last known state:'
	_rf_n=0
	for _rf_f in "$_rf_p0" "$_rf_p1"; do
		[ "$_rf_f" = - ] && continue
		# shellcheck disable=SC2086 # six numbers
		set -- $_rf_f
		echo "  Phone Id=$_rf_n"
		echo "    mCallState=$1"
		echo "    mRingingCallState=$2"
		echo "    mForegroundCallState=$3"
		echo "    mBackgroundCallState=$4"
		echo "    mPreciseCallState=Ringing call state: $2, Foreground call state: $3, Background call state: $4, Disconnect cause: -1, Precise disconnect cause: -1"
		echo "    mCallDisconnectCause=-1"
		echo "    mCallIncomingNumber=NUMBER-PLACEHOLDER"
		echo "    mServiceState={mVoiceRegState=1(OUT_OF_SERVICE), mDataRegState=1(OUT_OF_SERVICE)}"
		echo "    mECBMReason=0"
		echo "    mECBMDuration=$5"
		echo "    mSCBMReason=0"
		echo "    mSCBMDuration=$6"
		_rf_n=$((_rf_n + 1))
	done
	echo '  mPhoneCapability=null'
	[ "$_rf_radio" = - ] || echo "  mRadioPowerState=$_rf_radio"
	echo '  mEmergencyNumberList=[]'
	echo 'local logs:'
	echo '  notifyCallState: mCallState=2 mForegroundCallState=1 (after the part that is read)'
	echo '    mCallState=1'
}

ts() { telecom_fixture "$@" | telecom_state; }
expect "telecom_state: no calls, no history" "0 0 - - 0" "$(ts 0)"
expect "telecom_state: calls 1 to 3 in the past, none now" "0 3 o - 0" "$(ts 3)"
for st in RINGING DIALING CONNECTING NEW SELECT_PHONE_ACCOUNT ACTIVE ON_HOLD DISCONNECTING AUDIO_PROCESSING; do
	expect "telecom_state: a call in state $st counts" "1 1 o 1 0" "$(ts 1 "$st")"
done
expect "telecom_state: an active and a held call" "2 2 o 1,2 0" "$(ts 2 ACTIVE ON_HOLD)"
expect "telecom_state: a VoIP call counts" "1 1 o 1 0" "$(ts 1 ACTIVE:voip)"
expect "telecom_state: a call line in another section does not count" "0 0 - - 0" "$(ts 0)"
expect "telecom_state: the highest number from Analytics" "1 9 o 1 0" "$(ts 9 RINGING)"
# fails DESCRIPTION COMMAND...: the parser refuses the input (unknown).
fails() {
	_fl_d=$1
	shift
	if _fl_out=$("$@"); then bad "$_fl_d: accepted ($_fl_out)"; else ok "$_fl_d: unknown"; fi
}
tel_without() { telecom_fixture 2 RINGING | sed "/^$1\$/d" | telecom_state; }
tel_text() { printf '%s\n' "$1" | telecom_state; }
tel_bignum() { telecom_fixture 0 | sed 's/^  Past analytics dumps: $/  Call TC@12345678901: {/' | telecom_state; }
# Android 17 (TelecomServiceImpl on android17-release): no Analytics; the
# event log names calls "CallTC@<n>" without the space.
tel_17() {
	printf '%s\n' 'Init Path:' '  ...' 'CallsManager: ' '  mCalls: ' \
		'    [Call id=TC@1, state=ACTIVE, tpac=***, cmgr=null, handle=tel:***, vidst=A, childs(0), has_parent(false), cap=[ hld], prop=[]], voip=false' \
		'  mCallAudioManager: ' 'PhoneAccountRegistrar: ' 'Flag Configurations (Telecom): ' 'TransactionManager:' \
		'Historical Events:' '  CallTC@1 [2026-10-15 10:00:00.000](MO - outgoing)' | telecom_state "$@"
}
fails "telecom_state: no mCalls list" tel_without '  mCalls: '
fails "telecom_state: no Analytics" tel_without 'Analytics:'
fails "telecom_state: no CallsManager" tel_without 'CallsManager: '
fails "telecom_state: empty input" tel_text ''
fails "telecom_state: a missing service" tel_text "Can't find service: telecom"
fails "telecom_state: an implausible call number" tel_bignum
fails "telecom_state: Android 17 (no Analytics)" tel_17
fails "telecom_state: Android 17, a later look" tel_17 1 1 0
r=$(telecom_fixture 1 RINGING | sed 's/id=TC@1,/id=XY-1,/' | telecom_state)
expect "telecom_state: a call with an unusual id still counts (and cannot be classified)" "1 1 u - 0" "$r"

# --- telecom_state17: Android 17's call record (MOD15) ---------------------------
# In a subshell (t17_tests): the stand-ins below (the clock, the call log,
# cell_dump) do not reach the tests after it; the failures count does.
t17_tests() (
# Recorded-style stand-ins, in the layout of android17-release's Telecom
# (TelecomServiceImpl's dump: CallsManager's mCalls, then its event log,
# "Historical Events:"), the telephony registry's mEmergencyNumberList and
# 'content query' on the call log. Numbers: 112 (on the list) and the fake
# +10000000001 (not).
# t17_fixture [CALL...]: the dump, with the records in T17_RECS ("N:KIND"
# each: log (logged and ended), skip (not logged, ended), open (not ended),
# log2 (LOG_CALL twice), both (LOG_CALL and SKIP_CALL_LOG), none (neither,
# ended), sm:N or ext:N (a self-managed or external call, logged and
# ended), x (a record whose id is not TC@<number>)) and the listed calls
# (telecom_fixture's STATE[:voip|:ecall|:ecbm|:noprop][@N]); then TS17_END
# unless T17_CUT is 1, and T17_TAIL after it.
T17_RECS=
T17_CUT=0
T17_TAIL=
t17_rec() { # HEADING KIND
	echo "  $1 [Nov 23, 2026, 10:00:00 AM](MO - outgoing)(User=UserHandle{0})"
	printf '  \tTarget PhoneAccount: ComponentInfo{com.android.phone/com.android.services.telephony.TelephonyConnectionService}, ***, UserHandle{0} (Phone)\n'
	printf '  \tTo address: tel:*** Presentation: Allowed\n'
	echo '    10:00:00.001 - CREATED:PCR.oR@AAA'
	echo '    10:00:00.200 - SET_DIALING (ComponentInfo{com.android.phone/com.android.services.telephony.TelephonyConnectionService}, ***, UserHandle{0}):CSW.sD@AAc'
	echo '    10:00:00.300 - INFO (a note that names LOG_CALL and DESTROYED)'
	case $2 in open) ;; *)
		echo '    10:00:10.000 - SET_DISCONNECTED (disconnected set explicitly> DisconnectCause [ Code: (LOCAL) Label: () Description: () Reason: (LOCAL) Tone: (-1) ]):CSW.sDc@AAg'
		;;
	esac
	case $2 in
	log) echo '    10:00:10.010 - LOG_CALL (number=tel:***,postDial=null,pres=1,code=LOCAL)' ;;
	log2) printf '    10:00:10.010 - LOG_CALL (number=tel:***)\n    10:00:10.011 - LOG_CALL (number=tel:***)\n' ;;
	skip) echo '    10:00:10.010 - SKIP_CALL_LOG' ;;
	both) printf '    10:00:10.010 - LOG_CALL (number=tel:***)\n    10:00:10.011 - SKIP_CALL_LOG\n' ;;
	esac
	case $2 in open) ;; *) echo '    10:00:10.020 - DESTROYED' ;; esac
	echo '    Timings (average for this call, milliseconds):'
	echo '      bind_cs: 10.00'
}
t17_fixture() {
	echo 'Init Path: On boot'
	echo 'TelecomUI package: com.android.server.telecom'
	echo 'CallsManager: '
	echo '  mCalls: '
	_t7f_i=0
	for _t7f_s in "$@"; do
		_t7f_i=$((_t7f_i + 1))
		_t7f_n=$_t7f_i
		case $_t7f_s in *@*)
			_t7f_n=${_t7f_s#*@}
			_t7f_s=${_t7f_s%@*}
			;;
		esac
		_t7f_v=false
		_t7f_p=', prop=[]'
		case $_t7f_s in
		*:voip) _t7f_v=true ;;
		*:ecall) _t7f_p=', prop=[ HD ecall]' ;;
		*:ecbm) _t7f_p=', prop=[ ecbm]' ;;
		*:noprop) _t7f_p= ;;
		esac
		_t7f_s=${_t7f_s%%:*}
		printf '    [Call id=TC@%s, state=%s, tpac=ComponentInfo{com.android.phone/com.android.services.telephony.TelephonyConnectionService}, ***, UserHandle{0}, cmgr=null, handle=tel:***, vidst=A, childs(0), has_parent(false), cap=[ hld mut]%s], voip=%s\n' \
			"$_t7f_n" "$_t7f_s" "$_t7f_p" "$_t7f_v"
	done
	echo '  mCallAudioManager:'
	echo '    [Call id=TC@77, state=ACTIVE] listed by another section'
	echo '  mInCallController:'
	echo 'PhoneAccountRegistrar: '
	echo '  mPhoneAccounts:'
	echo 'Flag Configurations (framework - com.android.server.telecom): '
	printf '\tenableCallLog: true\n'
	echo 'TransactionManager: '
	if [ "$T17_RECS" = none ]; then
		echo 'No Historical Events Logged.'
	else
		echo 'Historical Events:'
		for _t7f_r in $T17_RECS; do
			case $_t7f_r in
			x) t17_rec 'CallTC@4_1' log ;;
			sm:*) t17_rec "SelfMgd CallTC@${_t7f_r#sm:}" log ;;
			ext:*) t17_rec "External CallTC@${_t7f_r#ext:}" log ;;
			*) t17_rec "CallTC@${_t7f_r%%:*}" "${_t7f_r#*:}" ;;
			esac
		done
	fi
	[ "$T17_CUT" = 1 ] || echo "$TS17_END"
	[ -z "$T17_TAIL" ] || echo "$T17_TAIL"
}
# The stand-ins telecom_state17 reads: the wall clock (FAKE_WALL), the
# telephony registry with each line of $LOGDIR/em17 as an
# mEmergencyNumberList line (and one in its local logs, which does not
# count), the call log ($LOGDIR/log17; the query's start goes to
# $LOGDIR/log17.from) and, for cell_look, Telecom's dump.
FAKE_WALL=1700000041
cell_wall() {
	[ "$FAKE_WALL" != - ] || return 1
	echo "$FAKE_WALL"
}
cell_dump() {
	case $1 in
	telecom)
		# shellcheck disable=SC2086 # the listed calls, one word each
		t17_fixture $C17_CALLS | sed "/^$TS17_END\$/d"
		;;
	telephony.registry)
		registry_fixture 1 '0 0 0 0 0 0' - | sed '/^  mEmergencyNumberList=/d;/^local logs:/,$d'
		sed 's/^/  mEmergencyNumberList=/' "$LOGDIR/em17" 2>/dev/null
		echo 'local logs:'
		echo '  mEmergencyNumberList={0=[[EmergencyNumber: 999, countryIso=zz]]}'
		;;
	esac
}
C17_CALLS=
cell_calllog() {
	echo "$1" >"$LOGDIR/log17.from"
	cat "$LOGDIR/log17" 2>/dev/null
}
CELL_AWK='awk'
EM17='{0=[[EmergencyNumber: 112, countryIso=zz, mnc=, src=database|modem_config, routing=EMERGENCY, categories=, urns=], [EmergencyNumber: 911, countryIso=zz, mnc=, src=database, routing=UNKNOWN, categories=POLICE|AMBULANCE, urns=]]}'
log17() { # ROW... ("DATE DURATION NUMBER"; none: no rows): a call log read to its end
	if [ "$#" = 0 ]; then
		echo 'No result found.'
	else
		_l7_i=0
		for _l7_r in "$@"; do
			# shellcheck disable=SC2086 # three words
			set -- $_l7_r
			echo "Row: $_l7_i date=$1, duration=$2, number=${3-}"
			_l7_i=$((_l7_i + 1))
		done
	fi
	echo "$TS17_LOG_END"
}
# t17 [CALL...] -- ARG...: telecom_state17 with these ARGs on t17_fixture's dump.
t17() {
	_t7a=
	while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
		_t7a="$_t7a $1"
		shift
	done
	[ "$#" = 0 ] || shift
	# shellcheck disable=SC2086 # the listed calls, one word each
	t17_fixture $_t7a | telecom_state17 "$@"
}
t17_reset() {
	T17_RECS='' T17_CUT=0 T17_TAIL='' FAKE_WALL=1700000041
	printf '%s\n' "$EM17" >"$LOGDIR/em17"
	log17 >"$LOGDIR/log17"
	rm -f "$LOGDIR/log17.from"
}
# The look before: 1700000000 at its end. This look starts at 1700000010
# and ends at FAKE_WALL; the call TC@1 first counted at the look before
# that has the zone 1700000000:1700000010.
W1=1:1700000000:1700000010:1
ORD='1700000005123 30 +10000000001'
t17_reset
expect "telecom_state17: no calls, an empty event log" "0 0 - - 0 - 1700000041" "$(T17_RECS=none t17)"
expect "telecom_state17: no calls, no records" "0 0 - - 0 - 1700000041" "$(t17)"
# A call listed now: as today.
T17_RECS=1:open
expect "telecom_state17: a call listed now counts, with its zone" "1 1 o 1 0 $W1 1700000011" \
	"$(FAKE_WALL=1700000011 t17 ACTIVE -- 0 - 0 0 - 1700000000 1700000010)"
expect "telecom_state17: a listed call with ecall is an emergency call" "1 1 e 1 0 $W1 1700000011" \
	"$(FAKE_WALL=1700000011 t17 ACTIVE:ecall -- 0 - 0 0 - 1700000000 1700000010)"
expect "telecom_state17: a listed call with ecbm is an emergency call" "1 1 e 1 0 $W1 1700000011" \
	"$(FAKE_WALL=1700000011 t17 ACTIVE:ecbm -- 0 - 0 0 - 1700000000 1700000010)"
expect "telecom_state17: a listed call without prop= cannot be told" "1 1 u 1 0 $W1 1700000011" \
	"$(FAKE_WALL=1700000011 t17 ACTIVE:noprop -- 0 - 0 0 - 1700000000 1700000010)"
expect "telecom_state17: a call still listed at the next look keeps its zone" "1 1 o 1 0 $W1 1700000041" \
	"$(t17 ACTIVE -- 1 1 0 0 "$W1" 1700000011 1700000040)"
expect "telecom_state17: a call listed at the first look has no zone" "1 1 o 1 0 1:-:-:1 1700000041" \
	"$(t17 ACTIVE -- '' '' '' '' '' '' 1700000040)"
r=$(t17_fixture ACTIVE | sed 's/id=TC@1,/id=XY-1,/' | telecom_state17 0 - 0 0 - 1700000000 1700000010)
expect "telecom_state17: a listed call with an unusual id cannot be told" "1 1 u 1 0 1:1700000000:1700000010:1 1700000041" "$r"
# A call seen before, not listed now: the call log.
T17_RECS=1:log
log17 "$ORD" >"$LOGDIR/log17"
expect "telecom_state17: an ordinary call ended, its row in the zone: ordinary" "0 1 o - 0 - 1700000041" \
	"$(t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
expect "telecom_state17: the call log is read from the zone's start" 1700000000000 "$(cat "$LOGDIR/log17.from")"
expect "telecom_state17: ... the same, not in LIVE: ordinary" "0 1 o - 0 - 1700000041" \
	"$(t17 -- 1 - 0 0 "$W1" 1700000011 1700000040)"
expect "telecom_state17: ... and then out of scope" "0 1 - - 0 - 1700000071" \
	"$(FAKE_WALL=1700000071 t17 -- 1 - 0 1 - 1700000041 1700000070)"
expect "telecom_state17: a logged call that began and ended between two looks: ordinary" \
	"0 1 o - 0 $W1 1700000041" "$(t17 -- 0 - 0 0 - 1700000000 1700000010)"
expect "telecom_state17: the same, a self-managed call's record" "0 1 o - 0 - 1700000041" \
	"$(T17_RECS=sm:1 t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
# Every other case: unknown.
log17 >"$LOGDIR/log17"
rm -f "$LOGDIR/log17.from"
T17_RECS=1:skip
expect "telecom_state17: an emergency call not logged (the default): unknown" "0 1 u - 0 - 1700000041" \
	"$(t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
expect "telecom_state17: ... the same, not in LIVE: still unknown" "0 1 u - 0 - 1700000041" \
	"$(t17 -- 1 - 0 0 "$W1" 1700000011 1700000040)"
if [ -e "$LOGDIR/log17.from" ]; then bad "telecom_state17: a call Telecom did not log: the call log read"; else ok "telecom_state17: a call Telecom did not log: the call log is not read"; fi
log17 "$ORD" >"$LOGDIR/log17"
expect "telecom_state17: not logged, another call's row in its zone: unknown" "0 1 u - 0 - 1700000041" \
	"$(t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
T17_RECS=1:log
for n in 112 +112 '1-1-2' 00112 911; do
	log17 "1700000005123 30 $n" >"$LOGDIR/log17"
	expect "telecom_state17: an emergency call logged by a carrier setting ($n, on the list): unknown" \
		"0 1 u - 0 - 1700000041" "$(t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
done
for n in '' NULL 'sip:someone@example.org' '+1000000000a'; do
	log17 "1700000005123 30 $n" >"$LOGDIR/log17"
	expect "telecom_state17: a row whose number is not a phone number ($n): unknown" \
		"0 1 u - 0 - 1700000041" "$(t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
done
for d in 1699999945123 1700000000999 1700000010000 1700000065123; do
	log17 "$d 30 +10000000001" >"$LOGDIR/log17"
	expect "telecom_state17: a row outside the zone (date $d): unknown" "0 1 u - 0 - 1700000041" \
		"$(t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
done
log17 '1700000001000 30 +10000000001' >"$LOGDIR/log17"
expect "telecom_state17: a row at the zone's first millisecond: ordinary" "0 1 o - 0 - 1700000041" \
	"$(t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
log17 '1700000005123 37 +10000000001' >"$LOGDIR/log17"
expect "telecom_state17: a row that ends after the look: unknown" "0 1 u - 0 - 1700000041" \
	"$(t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
log17 "$ORD" '1700000006000 3 +10000000002' >"$LOGDIR/log17"
expect "telecom_state17: two rows in the zone: unknown" "0 1 u - 0 - 1700000041" \
	"$(t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
log17 "$ORD" >"$LOGDIR/log17"
for v in '' x 'not a list' '{}' '{0=[]}' '{0=[[EmergencyNumber: 1x2, countryIso=zz]]}' \
	"$EM17
$EM17" '{0=[[EmergencyNumber: 112, countryIso=zz'; do
	printf '%s\n' "$v" >"$LOGDIR/em17"
	[ -n "$v" ] || : >"$LOGDIR/em17"
	expect "telecom_state17: an unreadable emergency number list ($(printf '%s' "$v" | head -c 20)): unknown" \
		"0 1 u - 0 - 1700000041" "$(t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
done
printf '%s\n' "$EM17" >"$LOGDIR/em17"
log17 "$ORD" | sed '$d' >"$LOGDIR/log17"
expect "telecom_state17: a call log not read to its end: unknown" "0 1 u - 0 - 1700000041" \
	"$(t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
for v in '' 'Error while accessing provider:call_log' "Row: 0 date=1700000005123, number=+10000000001
$TS17_LOG_END" "Row: 0 date=1700000005123, duration=30, number=+10000000001
$TS17_LOG_END
Row: 1 date=1700000005124, duration=30, number=+10000000002" "No result found.
Row: 0 date=1700000005123, duration=30, number=+10000000001
$TS17_LOG_END" "Row: 0 date=1700000005123, duration=30, number=+1000
0000001
$TS17_LOG_END" "$TS17_LOG_END"; do
	printf '%s\n' "$v" >"$LOGDIR/log17"
	expect "telecom_state17: an unreadable call log ($(printf '%s' "$v" | head -n 1 | head -c 24)): unknown" \
		"0 1 u - 0 - 1700000041" "$(t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
done
log17 "$ORD" >"$LOGDIR/log17"
for k in log2 both none open; do
	exp="0 1 u - 0 - 1700000041"
	[ "$k" != open ] || exp="0 1 u 1 0 $W1 1700000041"
	expect "telecom_state17: a record that does not say logged once and ended ($k): unknown" "$exp" \
		"$(T17_RECS=1:$k t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
done
expect "telecom_state17: a call not listed and not ended stays in LIVE, unknown" "0 1 u 1 0 $W1 1700000071" \
	"$(T17_RECS=1:open FAKE_WALL=1700000071 t17 -- 1 1 0 0 "$W1" 1700000041 1700000070)"
expect "telecom_state17: a call in LIVE whose record is gone: unknown" "0 0 u - 0 - 1700000041" \
	"$(T17_RECS='' t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
expect "telecom_state17: a call without its zone: unknown" "0 1 u - 0 - 1700000041" \
	"$(t17 -- 1 1 0 0 - 1700000011 1700000040)"
expect "telecom_state17: a call whose look counted two: unknown" "0 1 u - 0 - 1700000041" \
	"$(t17 -- 1 1 0 0 1:1700000000:1700000010:2 1700000011 1700000040)"
expect "telecom_state17: a call between two looks, no clock at the look before: unknown" "0 1 u - 0 1:-:-:1 1700000041" \
	"$(t17 -- 0 - 0 0 - - 1700000010)"
expect "telecom_state17: ... the clock set back: no zone, unknown" "0 1 u - 0 1:-:-:1 1700000041" \
	"$(t17 -- 0 - 0 0 - 1700000020 1700000010)"
expect "telecom_state17: ... no clock after the dump: unknown" "0 1 u - 0 $W1 -" \
	"$(FAKE_WALL=- t17 -- 0 - 0 0 - 1700000000 1700000010)"
expect "telecom_state17: the module's first look, a call over: unknown" "0 1 u - 0 1:-:-:1 1700000041" \
	"$(t17 -- '' '' '' '' '' '' 1700000040)"
expect "telecom_state17: two calls between two looks, one row: unknown" \
	"0 2 u - 0 1:1700000000:1700000010:2,2:1700000000:1700000010:2 1700000041" \
	"$(T17_RECS='1:log 2:skip' t17 -- 0 - 0 0 - 1700000000 1700000010)"
expect "telecom_state17: a number without its record (event log overrun): unknown" \
	"0 2 u - 0 2:1700000000:1700000010:2 1700000041" "$(T17_RECS=2:log t17 -- 0 - 0 0 - 1700000000 1700000010)"
expect "telecom_state17: a record twice: unknown" "0 1 u - 0 - 1700000041" \
	"$(T17_RECS='1:log 1:log' t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
expect "telecom_state17: a record whose id is not TC@<number>: unknown" "0 1 u - 1 - 1700000041" \
	"$(T17_RECS='1:log x' t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)"
expect "telecom_state17: ... and at the next look, with the same count" "0 1 - - 1 - 1700000071" \
	"$(T17_RECS='1:log x' FAKE_WALL=1700000071 t17 -- 1 - 1 1 - 1700000041 1700000070)"
expect "telecom_state17: Telecom restarted (SINCE above LASTID): unknown" "0 1 u - 0 1:1700000000:1700000010:1 1700000041" \
	"$(t17 -- 5 - 0 5 - 1700000000 1700000010)"
for o in o u; do
	r=$(t17 -- 1 1 0 0 "$W1" 1700000011 1700000040)
	case $r in *10000000001* | *112*) bad "telecom_state17 prints a phone number ($r)" ;; *) ok "telecom_state17 prints no phone number ($o)" ;; esac
	log17 '1700000005123 30 112' >"$LOGDIR/log17"
done
r=$(cell_match17 1700000041 1:1700000000:1700000010 2:1700000020:1700000030)
expect "cell_match17: only the ids and letters" "1 u
2 u" "$r"
log17 "$ORD" '1700000025000 2 +10000000002' >"$LOGDIR/log17"
r=$(cell_match17 1700000041 1:1700000000:1700000010 2:1700000020:1700000030)
expect "cell_match17: two calls, two zones, a row each" "1 o
2 o" "$r"
expect "cell_match17: the call log from the earliest zone" 1700000000000 "$(cat "$LOGDIR/log17.from")"
# The dump itself.
log17 "$ORD" >"$LOGDIR/log17"
T17_RECS=1:log
t17_ended() { t17 -- 1 1 0 0 "$W1" 1700000011 1700000040; }
T17_CUT=1
fails "telecom_state17: the dump cut short (no end line)" t17_ended
T17_TAIL='*** SERVICE telecom DUMP TIMEOUT (3000ms) EXPIRED ***'
fails "telecom_state17: dumpsys gave up" t17_ended
T17_CUT=0
T17_TAIL=x
fails "telecom_state17: a line after the end line" t17_ended
T17_TAIL=''
expect "telecom_state17: ... and without it, read" "0 1 o - 0 - 1700000041" "$(t17_ended)"
# shellcheck disable=SC2317,SC2329 # called through fails
t17_without() { t17_fixture | sed "/^$1/d" | telecom_state17 1 1 0 0 "$W1" 1700000011 1700000040; }
fails "telecom_state17: no CallsManager" t17_without 'CallsManager:'
fails "telecom_state17: no mCalls" t17_without '  mCalls:'
fails "telecom_state17: no event log" t17_without 'Historical Events:'
# shellcheck disable=SC2317,SC2329 # called through fails
t17_analytics() { t17_fixture | sed 's/^TransactionManager: $/Analytics:/' | telecom_state17 1 1 0 0 "$W1" 1700000011 1700000040; }
fails "telecom_state17: an Analytics section (Android 16's format)" t17_analytics
# shellcheck disable=SC2317,SC2329 # called through fails
t17_on16() { t17_fixture ACTIVE | telecom_state; }
fails "telecom_state: Android 17's dump (the Android 16 path)" t17_on16
# shellcheck disable=SC2317,SC2329 # called through fails
t17_a16() { telecom_fixture 1 | telecom_state17 1 1 0 0 "$W1" 1700000011 1700000040; }
fails "telecom_state17: Android 16's dump" t17_a16
# shellcheck disable=SC2317,SC2329 # called through fails
t17_empty() { printf '' | telecom_state17; }
fails "telecom_state17: empty input" t17_empty
# shellcheck disable=SC2317,SC2329 # called through fails
t17_missing() { printf '%s\n' "Can't find service: telecom" "$TS17_END" | telecom_state17; }
fails "telecom_state17: a missing service" t17_missing
expect "cell_emergency_list: the registry's line, from its last known state" "$EM17" "$(cell_emergency_list)"
expect "num_ge: equal" yes "$(num_ge 1700000000 1700000000 && echo yes || echo no)"
expect "num_ge: greater, same length" yes "$(num_ge 1700000010 1700000009 && echo yes || echo no)"
expect "num_ge: smaller, same length" no "$(num_ge 1699999999999 1700000000000 && echo yes || echo no)"
expect "num_ge: longer" yes "$(num_ge 10000000000 9999999999 && echo yes || echo no)"
expect "num_ge: shorter" no "$(num_ge 999 1000 && echo yes || echo no)"
# cell_look on Android 17 (ro.build.version.sdk 37): the dump, its end line,
# the clock before it; cell_note keeps WIN and WALL for the next look.
(
	CELL_API=37 CELL_ID=1 CELL_LIVE=1 CELL_XN=0 CELL_FROM=0 CELL_WIN=$W1 CELL_WALL=1700000011
	FAKE_WALL=1700000040
	T17_RECS=1:log C17_CALLS=''
	cell_look
	echo "$CL_KIND $CL_ID $CL_LIVE $CL_WIN"
) >"$LOGDIR/c17" 2>&1
expect "cell_look on Android 17: the call over, its row: ordinary" "o 1 - -" "$(cat "$LOGDIR/c17")"
(
	CELL_API=37 CELL_ID=0 CELL_LIVE=- CELL_XN=0 CELL_FROM=0 CELL_WIN=- CELL_WALL=1700000000
	FAKE_WALL=1700000010
	T17_RECS=1:open C17_CALLS=ACTIVE
	cell_look
	cell_note 100
	echo "$CL_KIND $CELL_ID $CELL_LIVE $CELL_WIN $CELL_WALL"
) >"$LOGDIR/c17" 2>&1
expect "cell_look and cell_note on Android 17: a call listed, its zone and the clock kept" \
	"o 1 1 1:1700000000:1700000010:1 1700000010" "$(cat "$LOGDIR/c17")"
(
	CELL_API=36 CELL_ID=1 CELL_LIVE=1 CELL_XN=0 CELL_FROM=0
	T17_RECS=1:log C17_CALLS=''
	cell_look
	echo "$CL_KIND $CL_CALL"
) >"$LOGDIR/c17" 2>&1
expect "cell_look on Android 16 with Android 17's dump: unknown (the Analytics path)" "unknown unknown" "$(cat "$LOGDIR/c17")"
(
	CELL_API=
	# shellcheck disable=SC2317,SC2329 # called by cell_android17
	getprop() { [ "$1" = ro.build.version.sdk ] && echo 37; }
	cell_android17 && echo "17 $CELL_API" || echo 16
	CELL_API=
	# shellcheck disable=SC2317,SC2329 # called by cell_android17
	getprop() { [ "$1" = ro.build.version.sdk ] && echo 36; }
	cell_android17 && echo 17 || echo "16 $CELL_API"
	CELL_API=
	# shellcheck disable=SC2317,SC2329 # called by cell_android17
	getprop() { return 1; }
	cell_android17 && echo 17 || echo "16 unread:$CELL_API"
) >"$LOGDIR/c17" 2>&1
expect "cell_android17: by the API level, read once" "17 37
16 36
16 unread:" "$(cat "$LOGDIR/c17")"
echo "$fails" >"$LOGDIR/fails17"
)
t17_tests
fails=$(cat "$LOGDIR/fails17")

rs() { registry_fixture "$@" | registry_state; }
I='0 0 0 0 0 0'
expect "registry_state: two idle phones, radio off" "0 0 off" "$(rs 0 "$I")"
expect "registry_state: one phone, radio on" "0 0 on" "$(rs 1 "$I" -)"
expect "registry_state: radio unavailable" "0 0 wait" "$(rs 2 "$I")"
expect "registry_state: ringing (mCallState=1)" "1 0 on" "$(rs 1 '1 5 0 0 0 0')"
expect "registry_state: off-hook (mCallState=2)" "1 0 on" "$(rs 1 '2 0 0 0 0 0')"
expect "registry_state: active (foreground 1)" "1 0 on" "$(rs 1 '0 0 1 0 0 0')"
expect "registry_state: on hold (background 2)" "1 0 on" "$(rs 1 '0 0 0 2 0 0')"
expect "registry_state: dialing (foreground 3)" "1 0 on" "$(rs 1 '0 0 3 0 0 0')"
expect "registry_state: incoming (ringing 5)" "1 0 on" "$(rs 1 '0 5 0 0 0 0')"
expect "registry_state: disconnecting (foreground 8)" "1 0 on" "$(rs 1 '0 0 8 0 0 0')"
expect "registry_state: the second phone busy" "1 0 on" "$(rs 1 "$I" '2 0 1 0 0 0')"
expect "registry_state: disconnected (7) and not valid (-1) are idle" "0 0 on" "$(rs 1 '0 7 -1 7 0 0')"
expect "registry_state: emergency callback mode for calls" "0 1 on" "$(rs 1 '0 0 0 0 300000 0')"
expect "registry_state: emergency callback mode for texts" "0 1 on" "$(rs 1 '0 0 0 0 0 300000')"
reg_second_short() { registry_fixture 0 "$I" "$I" | sed '/Phone Id=1/,$ {/mBackgroundCallState/d;}' | registry_state; }
reg_text() { printf '%s\n' "$1" | registry_state; }
fails "registry_state: no phone" rs 1 - -
fails "registry_state: no mRadioPowerState" rs - "$I"
fails "registry_state: an unknown radio state (3)" rs 3 "$I"
fails "registry_state: a state that is not a number" rs 0 '0 0 x 0 0 0'
fails "registry_state: a field missing for the second phone" reg_second_short
fails "registry_state: empty input" reg_text ''
fails "registry_state: a missing service" reg_text "Can't find service: telephony.registry"
r=$(rs 1 '1 5 0 0 0 0')
case $r in *PLACEHOLDER* | *NUMBER*) bad "registry_state prints the incoming number" ;; *) ok "registry_state never prints the incoming number" ;; esac

expect "ecbm_value true" 1 "$(ecbm_value true)"
expect "ecbm_value false" 0 "$(ecbm_value false)"
expect "ecbm_value unset" 0 "$(ecbm_value '')"
expect "ecbm_value 0" 0 "$(ecbm_value 0)"
expect "ecbm_value 1" 1 "$(ecbm_value 1)"
expect "ecbm_value something else counts as on" 1 "$(ecbm_value maybe)"

# --- phone_proc: the phone process (the real function, on this host's /proc) ---
# A stand-in toybox whose pidof prints FAKE_PIDOF (exits 1 when it is
# empty), and real processes: sleep, and a copy of it whose name holds ") ".
# shellcheck disable=SC2016 # the stand-in's lines, expanded when it runs
printf '%s\n' '#!/bin/sh' '[ "$1 $2" = "pidof com.android.phone" ] || exit 2' \
	'[ -n "${FAKE_PIDOF-}" ] || exit 1' 'echo "$FAKE_PIDOF"' >"$LOGDIR/toybox"
chmod +x "$LOGDIR/toybox"
# pp PIDOF: the library's phone_proc (sourced again in a subshell, over the
# stand-in above) with that answer from pidof; prints what it prints on
# standard output and standard error, then "rc=N", on one line.
pp() {
	(
		_pp_tb=$LOGDIR/toybox
		# The library as sourced above (already checked there), so that
		# this subshell has the real phone_proc and not the stand-in.
		# shellcheck source=/dev/null
		. "$MODULE/lib/antumbra.sh"
		TB=$_pp_tb
		FAKE_PIDOF=$1
		export FAKE_PIDOF
		phone_proc
		echo "rc=$?"
	) 2>&1 | tr '\n' ' ' | sed 's/ $//'
}
# start_of PID: field 22 of /proc/PID/stat (the start time), counted after
# the name.
start_of() { sed 's/.*) //' "/proc/$1/stat" | awk '{ print $20 }'; }
cp /bin/sleep "$LOGDIR/x) 1 2"
sleep 60 &
pp1=$!
"$LOGDIR/x) 1 2" 60 &
pp2=$!
expect "phone_proc: a running process: PID:START (field 22 of its stat)" "$pp1:$(start_of "$pp1") rc=0" "$(pp "$pp1")"
expect "phone_proc: a name with ') ' in it: the fields after the name" "$pp2:$(start_of "$pp2") rc=0" "$(pp "$pp2")"
r=$(pp "$pp1")
case $r in "$pp1:"[1-9]*' rc=0') ok "phone_proc: the start time is a number above 0" ;; *) bad "phone_proc: the start time: [$r]" ;; esac
expect "phone_proc: two processes of that name: not one (rc 1)" "rc=1" "$(pp "$pp1 $pp2")"
expect "phone_proc: not running (pidof exits 1): rc 1" "rc=1" "$(pp '')"
expect "phone_proc: pidof answers something else: rc 1" "rc=1" "$(pp x)"
expect "phone_proc: pidof answers a name /proc has (self): rc 1, not the shell's own" "rc=1" "$(pp self)"
kill "$pp1" "$pp2" 2>/dev/null
wait "$pp1" "$pp2" 2>/dev/null
expect "phone_proc: the process gone before its stat is read: rc 1, nothing on standard error" "rc=1" "$(pp "$pp1")"

# --- The module's word (MOD11): what the calls were ------------------------------------
# tsa SINCE LIVE XN HISTORY STATE...: telecom_state with the last look's
# LASTID, LIVE and XN (empty: the module's first look).
tsa() {
	_ta_s=$1 _ta_l=$2 _ta_x=$3
	shift 3
	telecom_fixture "$@" | telecom_state "$_ta_s" "$_ta_l" "$_ta_x"
}
# hundred FROM TO: the words FROM to TO.
hundred() {
	_hu=$1
	while [ "$_hu" -le "$2" ]; do
		printf '%s ' "$_hu"
		_hu=$((_hu + 1))
	done
}
expect "kind: calls 1 to 3 ordinary, first look" "0 3 o - 0" "$(tsa '' '' '' 3)"
expect "kind: calls 1 to 3 ordinary, all seen at the last look (SINCE 3)" "0 3 - - 0" "$(tsa 3 - 0 3)"
expect "kind: call 4 an emergency call (isEmergency: true)" "0 4 e - 0" "$(tsa 3 - 0 '1 2 3 4:e')"
expect "kind: call 2 an emergency call before the last look, call 4 ordinary" "0 4 o - 0" "$(tsa 3 - 0 '1 2:e 3 4')"
expect "kind: call 4 flagged by the network (ecall in callProperties, isEmergency false)" "0 4 e - 0" \
	"$(tsa 3 - 0 '1 2 3 4:ecall')"
expect "kind: call 4 made in callback mode (ecbm in callProperties)" "0 4 e - 0" "$(tsa 3 - 0 '1 2 3 4:ecbm')"
expect "kind: a live call flagged by the network (prop ecall)" "1 4 e 4 0" "$(tsa 3 - 0 '1 2 3 4' 'ACTIVE:ecall@4')"
expect "kind: a live call in callback mode (prop ecbm)" "1 4 e 4 0" "$(tsa 3 - 0 '1 2 3 4' 'ACTIVE:ecbm@4')"
expect "kind: a live ordinary call, numbered at the last look" "1 4 o 4 0" "$(tsa 4 4 0 '1 2 3 4' 'ON_HOLD@4')"
expect "kind: a live emergency call, numbered at the last look" "1 4 e 4 0" "$(tsa 4 4 0 '1 2 3 4:e' 'ACTIVE@4')"
expect "kind: call 2 listed at the last look, ended, its entry now flagged ecall" "0 3 e - 0" "$(tsa 3 2 0 '1 2:ecall 3')"
expect "kind: call 2 listed at the last look, ended, ordinary" "0 3 o - 0" "$(tsa 3 2 0 3)"
# safety-1: a call first counted at a look (FROM, SINCE] is read again at
# the next; it stays in scope while it is listed or its entry has not
# ended (LIVE carries both), and leaves the scope only once a look sees it
# unlisted and ended. Telecom prints its call list before Analytics,
# without a lock: an entry can be seen while its call is not listed yet.
# tsf SINCE LIVE XN FROM HISTORY STATE...: tsa with the last look's FROM.
tsf() {
	_tf_s=$1 _tf_l=$2 _tf_x=$3 _tf_f=$4
	shift 4
	telecom_fixture "$@" | telecom_state "$_tf_s" "$_tf_l" "$_tf_x" "$_tf_f"
}
expect "scope: look k, call 4 in Analytics only (not listed yet), open: ordinary so far, kept in LIVE" "0 4 o 4 0" \
	"$(tsf 3 - 0 2 '1 2 3 4:open')"
expect "scope: look k+1, call 4 ended, its entry now flagged ecall: emergency" "0 4 e - 0" "$(tsf 4 - 0 3 '1 2 3 4:ecall')"
expect "scope: look k+1, call 4 ended, its entry now isEmergency: true: emergency" "0 4 e - 0" "$(tsf 4 - 0 3 '1 2 3 4:e')"
expect "scope: look k+1, call 4 ended (kept in LIVE), its entry now flagged ecall: emergency" "0 4 e - 0" \
	"$(tsf 4 4 0 3 '1 2 3 4:ecall')"
expect "scope: look k+1, call 4 not listed and still open: unknown, kept" "0 4 u 4 0" "$(tsf 4 4 0 3 '1 2 3 4:open')"
expect "scope: look k+1, call 4 not listed, still open, ecall so far: unknown, kept (read once listed or ended)" \
	"0 4 u 4 0" "$(tsf 4 4 0 3 '1 2 3 4:ecall+open')"
expect "scope: look k+1, call 4 not listed, still open, isEmergency: true so far: unknown, kept" "0 4 u 4 0" \
	"$(tsf 4 4 0 3 '1 2 3 4:e+open')"
expect "scope: look k+1, call 4 ended, ordinary: ordinary" "0 4 o - 0" "$(tsf 4 4 0 3 '1 2 3 4')"
expect "scope: look k+1, call 4 listed now (open): ordinary, in LIVE" "1 4 o 4 0" "$(tsf 4 4 0 3 '1 2 3 4:open' 'ACTIVE@4')"
expect "scope: look k+1, call 4 listed now, isEmergency: true: emergency" "1 4 e 4 0" \
	"$(tsf 4 4 0 3 '1 2 3 4:e+open' 'ACTIVE@4')"
# The finding the scope rule was changed for: the entry open and not
# listed at three looks and more; it must stay in scope until a look reads
# it ended.
expect "scope: look k+2, call 4 below FROM, kept in LIVE, still not listed and open: unknown, kept" "0 4 u 4 0" \
	"$(tsf 4 4 0 4 '1 2 3 4:open')"
expect "scope: look k+3, ... the same: unknown, kept" "0 4 u 4 0" "$(tsf 4 4 0 4 '1 2 3 4:open')"
expect "scope: ... then ended between two looks, flagged ecall: emergency, out of LIVE" "0 4 e - 0" \
	"$(tsf 4 4 0 4 '1 2 3 4:ecall')"
expect "scope: ... or ended, ordinary: ordinary" "0 4 o - 0" "$(tsf 4 4 0 4 '1 2 3 4')"
expect "scope: ... or listed at last: read by its entry, in LIVE" "1 4 e 4 0" "$(tsf 4 4 0 4 '1 2 3 4:ecall+open' 'ACTIVE@4')"
expect "scope: ... a call new at this look beside it: unknown, both kept" "0 5 u 4,5 0" \
	"$(tsf 4 4 0 4 '1 2 3 4:open 5:open')"
expect "scope: a kept call whose entry is gone (Telecom keeps 100): unknown, then no longer kept" "0 5 u - 0" \
	"$(tsf 5 4 0 5 '1 2 3 4:gone 5')"
expect "scope: an open entry below FROM, not kept, not listed: unknown, kept from now on" "0 4 u 3 0" \
	"$(tsf 4 - 0 4 '1 2 3:open 4')"
expect "scope: look k+2, call 4 read after its end at k+1: out of scope" "0 4 - - 0" "$(tsf 4 - 0 4 '1 2 3 4:ecall')"
expect "scope: listed at the last look, not now, still open: unknown, kept" "0 4 u 4 0" "$(tsf 4 4 0 4 '1 2 3 4:open')"
expect "scope: listed at the last look, not now, ended: ordinary" "0 4 o - 0" "$(tsf 4 4 0 4 '1 2 3 4')"
expect "scope: listed at the last look, not now, still open, no FROM given: unknown, kept" "0 4 u 4 0" \
	"$(tsa 4 4 0 '1 2 3 4:open')"
expect "scope: listed now and open: ordinary" "1 4 o 4 0" "$(tsf 4 4 0 4 '1 2 3 4:open' 'ACTIVE@4')"
expect "scope: unknown: an entry in scope without endTime (kept: it may not have ended)" "0 4 u 4 0" \
	"$(tsf 3 - 0 3 '1 2 3 4:noend')"
expect "scope: unknown: an entry in scope with endTime: soon" "0 4 u 4 0" "$(tsf 3 - 0 3 '1 2 3 4:badend')"
# tel_end4 TEXT: calls 1 to 4, call 4's endTime line replaced by TEXT (\n
# for two lines), read with SINCE 3, LIVE -, XN 0, FROM 3.
tel_end4() {
	telecom_fixture '1 2 3 4' | sed "/^  Call TC@4: {\$/,/^  }\$/s/^      endTime: .*\$/      $1/" | telecom_state 3 - 0 3
}
expect "scope: unknown: an entry with two endTime lines" "0 4 u 4 0" "$(tel_end4 'endTime: 1\n      endTime: 1')"
expect "scope: unknown: a negative endTime" "0 4 u 4 0" "$(tel_end4 'endTime: -5')"
expect "scope: unknown: an endTime with a leading 0" "0 4 u 4 0" "$(tel_end4 'endTime: 01')"
expect "scope: unknown: an endTime of digits and more ('1760000000000 (pending)')" "0 4 u 4 0" \
	"$(tel_end4 'endTime: 1760000000000 (pending)')"
expect "scope: unknown: an endTime with a unit ('5s')" "0 4 u 4 0" "$(tel_end4 'endTime: 5s')"
expect "scope: an endTime of 13 digits: ended, ordinary" "0 4 o - 0" "$(tel_end4 'endTime: 1760000000000')"
expect "scope: an old entry without endTime (it may not have ended): unknown, kept" "0 4 u 2 0" \
	"$(tsf 3 - 0 3 '1 2:noend 3 4')"
expect "scope: unknown: a call first counted at the last look, its entry gone" "0 5 u - 0" "$(tsf 5 - 0 3 '1 2 3 4:gone 5')"
expect "scope: unknown: FROM above SINCE" "0 4 u - 0" "$(tsf 4 - 0 5 '1 2 3 4')"
expect "scope: unknown: FROM not a number" "0 4 u - 0" "$(tsf 4 - 0 x '1 2 3 4')"
expect "scope: unknown: FROM of ten digits" "0 4 u - 0" "$(tsf 4 - 0 1234567890 '1 2 3 4')"
expect "scope: FROM 0 (after the first look): every call read again, ordinary" "0 4 o - 0" "$(tsf 4 - 0 0 '1 2 3 4')"
expect "scope: FROM 0: an old call never ended (dropped before Telecom listed it): unknown, kept" "0 4 u 2 0" \
	"$(tsf 4 - 0 0 '1 2:open 3 4')"
expect "scope: Telecom restarted (SINCE above LASTID): every entry read, unknown" "0 2 u - 0" "$(tsf 9 - 0 7 2)"
expect "scope: call 5 new, call 4 read again: both ordinary, 5 kept" "0 5 o 5 0" "$(tsf 4 - 0 3 '1 2 3 4 5:open')"
expect "scope: call 5 new and emergency, call 4 read again" "0 5 e 5 0" "$(tsf 4 - 0 3 '1 2 3 4 5:e+open')"
expect "kind: a missed call (missedReason: [emergency]) is ordinary" "0 4 o - 0" "$(tsa 3 - 0 '1 2 3 4:missed')"
expect "kind: a VoIP call through Telecom is ordinary" "1 4 o 4 0" "$(tsa 3 - 0 4 'ACTIVE:voip@4')"
expect "kind: unknown: the entry of call 3 is missing (SINCE 2)" "0 4 u - 0" "$(tsa 2 - 0 '1 2 3:gone 4')"
expect "kind: unknown: a live call without an entry" "1 5 u 5 0" "$(tsa 4 - 0 4 'DIALING@5')"
expect "kind: unknown: call 2 listed at the last look, its entry gone" "0 3 u - 0" "$(tsa 3 2 0 '1 2:gone 3')"
expect "kind: unknown: an entry without isEmergency" "0 4 u - 0" "$(tsa 3 - 0 '1 2 3 4:-')"
expect "kind: unknown: isEmergency: maybe" "0 4 u - 0" "$(tsa 3 - 0 '1 2 3 4:x')"
expect "kind: unknown: an entry without callProperties" "0 4 u - 0" "$(tsa 3 - 0 '1 2 3 4:np')"
expect "kind: unknown: two isEmergency lines" "0 4 u - 0" "$(tsa 3 - 0 '1 2 3 4:2')"
expect "kind: emergency beats unknown" "0 5 e - 0" "$(tsa 3 - 0 '1 2 3 4:x 5:e')"
r=$(telecom_fixture 4 'ACTIVE@4' | sed 's/id=TC@4,/id=XY-1,/' | telecom_state 3 - 0)
expect "kind: unknown: a live call whose id is not TC@<number>" "1 4 u - 0" "$r"
r=$(telecom_fixture 4 'ACTIVE@4' | sed 's/ prop=\[\]\]/]/' | telecom_state 3 - 0)
expect "kind: unknown: a live call without prop=" "1 4 u 4 0" "$r"
expect "kind: unknown: Telecom restarted (SINCE 9 above LASTID 3)" "0 3 u - 0" "$(tsa 9 - 0 3)"
expect "kind: unknown: Telecom's Analytics cleared (SINCE 3, no entry)" "0 0 u - 0" "$(tsa 3 - 0 0)"
expect "kind: unknown: first look, 101 calls, 100 entries kept" "0 101 u - 0" "$(tsa '' '' '' "$(hundred 2 101)")"
expect "kind: first look, 100 calls, all kept" "0 100 o - 0" "$(tsa '' '' '' 100)"
expect "kind: unknown: a new entry without a TC@ number (a conference part)" "0 3 u - 1" "$(tsa 3 - 0 '1 2 3 id:TC@2_1')"
expect "kind: the same entry without a number at the next look: ordinary" "0 4 o - 1" "$(tsa 3 - 1 '1 2 3 4 id:TC@2_1')"
expect "kind: unknown: such an entry on the first look" "0 2 u - 1" "$(tsa '' '' '' '1 2 id:com.example.voip@1')"
expect "kind: unknown: such an entry once Telecom keeps 100" "0 101 u - 1" \
	"$(tsa 101 - 1 "$(hundred 3 101) id:com.example.voip@1")"
expect "kind: unknown: a SINCE that is not a number" "0 3 u - 0" "$(tsa x - 0 3)"
# A dump cut short (dumpsys gave up, 'timeout' ended it, Telecom was busy):
# Analytics lists the newest call last, so a cut loses it first. Without
# the end of Analytics the dump is refused (unknown), never "no new call".
# tel_cut ADDRESS: call 4, an emergency call, in Analytics; SINCE 3; the
# dump cut just before the line ADDRESS (a sed address; empty: the whole
# dump).
tel_cut() { telecom_fixture '1 2 3 4:e' | sed "${1:+$1,\$d}" | telecom_state 3 - 0; }
tel_no_end() { telecom_fixture '1 2 3 4:e' | sed '/^  Hardware Version: $/d' | telecom_state 3 - 0; }
expect "kind: the whole dump, call 4 an emergency call (SINCE 3)" "0 4 e - 0" "$(tel_cut '')"
fails "kind: a dump cut between two entries (before call 4's)" tel_cut '/^  Call TC@4: {$/'
fails "kind: a dump cut inside an entry" tel_cut '/^      isEmergency: true$/'
fails "kind: a dump cut just after the last entry's '}'" tel_cut '/^  CSW.aC: /'
fails "kind: a dump without the end of Analytics" tel_no_end
# tel_cut_bytes MARK N: the dump cut N bytes after the start of the line
# MARK (a sed address), with no newline at its end.
tel_cut_bytes() {
	_tb=$(telecom_fixture '1 2 3 4:e' | sed "$1,\$d" | wc -c)
	telecom_fixture '1 2 3 4:e' | head -c $((_tb + $2)) | telecom_state 3 - 0
}
fails "kind: a dump cut inside its end line, without a final newline" tel_cut_bytes '/^  Hardware Version: $/' 10
# The last entry's "  }" and the empty line after it are 4 bytes from CSW.
fails "kind: a dump cut right after the last '}', without its newline" tel_cut_bytes '/^  CSW.aC: /' -4
# tel_timeout ADDRESS: tel_cut ADDRESS, then dumpsys's own line when it
# gives up.
tel_timeout() {
	telecom_fixture '1 2 3 4:e' | sed "$1,\$d" | {
		cat
		printf '\n%s\n\n' "*** SERVICE 'telecom' DUMP TIMEOUT (3000ms) EXPIRED ***"
	} | telecom_state 3 - 0
}
fails "kind: dumpsys gave up between two entries" tel_timeout '/^  Call TC@4: {$/'
fails "kind: dumpsys gave up after Analytics" tel_timeout '/^Flag Configurations: $/'
expect "kind: a dump that ends after Analytics still counts (every entry is in)" "0 4 e - 0" \
	"$(tel_cut '/^Flag Configurations: $/')"
expect "kind: ... ordinary calls likewise" "0 4 o - 0" "$(telecom_fixture 4 | sed '/^  Past analytics dumps: $/,$d' | telecom_state 3 - 0)"
r=$(tsa '' '' '' '1 2:e 3:ecall 4:missed' 'ACTIVE:ecall@4' 'RINGING@5')
case $r in
*tel:* | *[!0-9a-z,\ -]*) bad "kind: the output holds only numbers and letters ($r)" ;;
*) ok "kind: the output holds only numbers and letters" ;;
esac

# --- The cell radio: holds ---------------------------------------------------------------
# hold NOW CALL CBM LAST: cell_hold's answer ("free" when nothing holds).
hold() {
	CL_CALL=$2 CL_CBM=$3 CELL_LAST=$4
	cell_hold "$1" || echo free
}
expect "cell_hold: a call" call "$(hold 1000 1 0 '')"
expect "cell_hold: callback mode" callback "$(hold 1000 0 1 '')"
expect "cell_hold: the call state unknown" unknown "$(hold 1000 unknown 0 '')"
expect "cell_hold: callback mode unknown" unknown "$(hold 1000 0 unknown '')"
expect "cell_hold: no time since boot (NOW 0)" unknown "$(hold 0 0 0 '')"
expect "cell_hold: an event 200 s ago" recent "$(hold 1200 0 0 1000)"
expect "cell_hold: an event 299 s ago" recent "$(hold 1299 0 0 1000)"
expect "cell_hold: an event 300 s ago: released" free "$(hold 1300 0 0 1000)"
expect "cell_hold: the clock below the event" recent "$(hold 900 0 0 1000)"
expect "cell_hold: nothing" free "$(hold 1000 0 0 '')"
expect "cell_hold: unknown before call" unknown "$(hold 1000 unknown 1 1000)"
expect "cell_hold: call before callback" call "$(hold 1000 1 1 1000)"
expect "cell_hold: callback before recent" callback "$(hold 1000 0 1 1000)"

# note NOW CALL CBM ID RADIO: cell_note on a look, then print CELL_LAST.
note() {
	CL_CALL=$2 CL_CBM=$3 CL_ID=$4 CL_RADIO=$5 CL_KIND=- CL_ALONE=0 CL_LIVE=- CL_XN=0 CL_PHONE=$FAKE_PROC
	cell_note "$1"
	echo "${CELL_LAST:-none}"
}
cell_fresh() {
	CELL_LAST='' CELL_BUSY=0 CELL_ID='' CELL_RADIO='' CELL_MINE_AT=''
	CELL_LIVE='' CELL_XN='' CELL_EM_AT='' CELL_UNK_AT='' CELL_EM_SEEN=0 CELL_UNK_SEEN=0
	CELL_FROM='' CELL_PHONE='' FAKE_PROC=1234:5678
}
cell_fresh
expect "cell_note: first look, no call ever" none "$(note 100 0 0 0 off)"
cell_fresh
note 100 0 0 2 off >/dev/null
expect "cell_note: first look, calls earlier in this boot" 100 "$CELL_LAST"
cell_fresh
note 100 0 0 2 off >/dev/null
CELL_LAST=
note 110 0 0 2 off >/dev/null
expect "cell_note: the same call number again" "" "$CELL_LAST"
note 120 0 0 3 off >/dev/null
expect "cell_note: the call number moved up (a short call between looks)" 120 "$CELL_LAST"
note 130 0 0 1 off >/dev/null
expect "cell_note: the call number moved down (Telecom restarted)" 130 "$CELL_LAST"
cell_fresh
note 100 0 0 0 off >/dev/null
note 110 0 0 0 on >/dev/null
expect "cell_note: the radio came on by something else" 110 "$CELL_LAST"
cell_fresh
note 100 0 0 0 off >/dev/null
CELL_MINE_AT=105
note 110 0 0 0 on >/dev/null
expect "cell_note: the radio came on by the module (Phone mode)" "" "$CELL_LAST"
cell_fresh
note 100 1 0 1 on >/dev/null
note 110 1 0 1 on >/dev/null
expect "cell_note: a call: the event is now" 110 "$CELL_LAST"
note 120 0 0 1 on >/dev/null
expect "cell_note: the call is over: its end counts from this look" 120 "$CELL_LAST"
note 130 0 0 1 on >/dev/null
expect "cell_note: no new event after that" 120 "$CELL_LAST"
cell_fresh
note 100 unknown unknown '' unknown >/dev/null
expect "cell_note: nothing readable counts as a call" 100 "$CELL_LAST"
note 140 0 0 0 off >/dev/null
expect "cell_note: readable again: 5 minutes from then" 140 "$CELL_LAST"
# FROM: the last readable look's counter, so that the calls it first
# counted are read once more (safety-1).
cell_fresh
note 100 0 0 3 off >/dev/null
expect "cell_note: FROM after the first look: 0 (every call read again)" 0 "$CELL_FROM"
note 110 0 0 5 off >/dev/null
expect "cell_note: FROM: the counter at the look before" 3 "$CELL_FROM"
note 120 unknown unknown '' unknown >/dev/null
expect "cell_note: FROM: an unreadable look changes nothing" "3/5" "$CELL_FROM/$CELL_ID"
note 130 0 0 5 off >/dev/null
expect "cell_note: FROM: the counter unchanged: nothing read again from then on" 5 "$CELL_FROM"
note 140 0 0 2 off >/dev/null
expect "cell_note: FROM: the counter went down (Telecom restarted): 0" 0 "$CELL_FROM"
# LIVE: a call not over at the last look (listed, or its entry not ended)
# that is over now ended between the two looks: an event (a call listed
# only between two looks, its entry open and unlisted at the looks before).
cell_fresh
note 100 0 0 4 off >/dev/null
CELL_LAST='' CELL_LIVE=4
CL_CALL=0 CL_CBM=0 CL_ID=4 CL_RADIO=off CL_KIND=u CL_ALONE=0 CL_LIVE=4 CL_XN=0 CL_PHONE=$FAKE_PROC
cell_note 110
expect "cell_note: a call still not over (its entry open, not listed): no event" "" "$CELL_LAST"
note 120 0 0 4 off >/dev/null
expect "cell_note: ... over now (its entry read ended, or gone): the event is now" 120 "$CELL_LAST"
expect "cell_note: ... and LIVE as this look printed it" - "$CELL_LIVE"

# --- The module's word (MOD11): the last 5 minutes ----------------------------------
# word NOW CALL CBM KIND ID [RADIO [ALONE]]: a look (CL_*, as cell_look sets
# them) taken into the watch at NOW, the records past their 5 minutes
# forgotten, and the word printed.
word() {
	CL_CALL=$2 CL_CBM=$3 CL_KIND=$4 CL_ID=$5 CL_RADIO=${6:-off} CL_ALONE=${7:-0} CL_LIVE=- CL_XN=0 CL_PHONE=$FAKE_PROC
	cell_note "$1"
	cell_forget "$1"
	cell_word "$1"
}
records() { echo "${CELL_LAST:--}/${CELL_EM_AT:--}/${CELL_UNK_AT:--}"; }
# wx DESCRIPTION EXPECTED NOW CALL CBM KIND ID [RADIO [ALONE]]: word in this
# shell (the watch keeps its state from one look to the next), checked.
wx() {
	_wx_d=$1 _wx_e=$2
	shift 2
	word "$@" >"$LOGDIR/word"
	expect "$_wx_d" "$_wx_e" "$(cat "$LOGDIR/word")"
}
# phone_mode on|off: a Phone-mode session with the module's switch-on done
# (the only place a call can read ordinary), or a session that keeps the
# radio off (every session until WEL8).
phone_mode() {
	if [ "$1" = on ]; then
		S_STARTED=1 SES_CELL=phone CELL_ON_DONE=1 RADIOS=''
	else
		S_STARTED=1 SES_CELL=off CELL_ON_DONE=0 RADIOS=''
	fi
}
phone_mode on
cell_fresh
wx "word: no call in this boot: none" "none 0" 100 0 0 - 0
cell_fresh
word 100 1 0 o 1 >/dev/null
wx "word: ordinary: an ordinary call in progress" "ordinary 0" 110 1 0 o 1
wx "word: ordinary: the call ended (seen at this look)" "ordinary 0" 120 0 0 o 1
wx "word: ordinary: 299 s after the look that saw the end" "ordinary 0" 419 0 0 - 1
wx "word: ordinary: none 300 s after it" "none 0" 420 0 0 - 1
expect "word: ordinary: then nothing is kept about the call" "-/-/-" "$(records)"
cell_fresh
word 100 0 0 - 3 >/dev/null
wx "word: ordinary: a short call between two looks (Telecom's counter moved)" "ordinary 0" 110 0 0 o 4
cell_fresh
wx "word: emergency: an emergency call in progress" "emergency 400" 100 1 0 e 1
wx "word: emergency: still in progress" "emergency 410" 110 1 0 e 1
wx "word: emergency: the call ended (its entry, at this look)" "emergency 420" 120 0 0 e 1
wx "word: emergency: 5 minutes from the look after the end" "emergency 430" 130 0 0 - 1
wx "word: emergency: 299 s after it" "emergency 430" 429 0 0 - 1
wx "word: emergency: none 300 s after it" "none 0" 430 0 0 - 1
expect "word: emergency: then nothing is kept about the call" "-/-/-" "$(records)"
cell_fresh
word 100 0 0 - 0 >/dev/null
wx "word: emergency: callback mode now" "emergency 410" 110 0 1 - 0
wx "word: emergency: callback mode over" "emergency 420" 120 0 0 - 0
wx "word: emergency: 299 s after the look that saw callback mode end" "emergency 420" 419 0 0 - 0
wx "word: emergency: 300 s after it" "none 0" 420 0 0 - 0
cell_fresh
word 100 0 0 - 1 >/dev/null
wx "word: unknown: a call that cannot be classified" "unknown 0" 110 0 0 u 2
wx "word: unknown: the look after it" "unknown 0" 120 0 0 - 2
wx "word: unknown: 299 s after that look" "unknown 0" 419 0 0 - 2
wx "word: unknown: none 300 s after it" "none 0" 420 0 0 - 2
cell_fresh
wx "word: unknown: the call state cannot be read" "unknown 0" 100 unknown unknown unknown ''
wx "word: unknown: readable again, for 5 minutes" "unknown 0" 110 0 0 - 0
wx "word: unknown: ... none after them" "none 0" 410 0 0 - 0
cell_fresh
wx "word: unknown: callback mode cannot be read" "unknown 0" 100 0 unknown - 0
wx "word: unknown: callback mode readable again: the look after" "unknown 0" 110 0 0 - 0
wx "word: unknown: ... 299 s after that look" "unknown 0" 409 0 0 - 0
wx "word: unknown: ... none 300 s after it" "none 0" 410 0 0 - 0
cell_fresh
wx "word: unknown: Telecom cannot be read" "unknown 0" 100 0 0 unknown ''
cell_fresh
word 100 0 0 - 0 off >/dev/null
wx "word: unknown: the radio on by something else, no call (an emergency text)" "unknown 0" 110 0 0 - 0 on
cell_fresh
word 100 0 0 - 0 off >/dev/null
CELL_MINE_AT=105
wx "word: the radio on by the module (Phone mode): none" "none 0" 110 0 0 - 0 on
cell_fresh
wx "word: unknown: a call in the registry that Telecom does not list" "unknown 0" 100 1 0 - 0 off 1
cell_fresh
wx "word: unknown: no time since boot (NOW 0)" "unknown 0" 0 0 0 - 0
cell_fresh
word 100 0 0 - 1 >/dev/null
word 110 0 0 u 2 >/dev/null
wx "word: emergency before unknown" "emergency 420" 120 0 0 e 3
cell_fresh
word 100 0 0 - 1 >/dev/null
word 110 0 0 u 2 >/dev/null
wx "word: unknown before ordinary" "unknown 0" 120 0 0 o 3
wx "word: unknown before ordinary, a later ordinary call" "unknown 0" 300 0 0 o 4
wx "word: unknown before ordinary, 5 minutes after the doubt: still unknown (the later call renewed it)" \
	"unknown 0" 420 0 0 - 4
wx "word: ... until 5 minutes after the later call" "unknown 0" 599 0 0 - 4
wx "word: ... then none, never ordinary" "none 0" 600 0 0 - 4
cell_fresh
word 100 0 0 e 1 >/dev/null
wx "word: an ordinary call during an emergency's 5 minutes: emergency" "emergency 420" 120 0 0 o 2
# android-1 (b): a sign or a doubt still kept lasts until 5 minutes after
# the look that saw the last call end, not 5 minutes after it was seen.
cell_fresh
word 100 0 0 - 0 >/dev/null
wx "word (b): callback mode" "emergency 410" 110 0 1 - 0
wx "word (b): ... over, an ordinary call begins" "emergency 420" 120 1 0 o 1
t=130
while [ "$t" -lt 400 ]; do
	word "$t" 1 0 o 1 >/dev/null
	t=$((t + 10))
done
wx "word (b): ... the call lasts past callback mode's 5 minutes: still emergency, its end moving on" \
	"emergency 700" 400 1 0 o 1
wx "word (b): ... the call ended (this look saw it)" "emergency 710" 410 0 0 o 1
wx "word (b): ... 299 s after the look that saw the end" "emergency 710" 709 0 0 - 1
wx "word (b): ... 300 s after it: none" "none 0" 710 0 0 - 1
cell_fresh
word 100 0 0 - 3 >/dev/null
wx "word (b): a call that cannot be classified" "unknown 0" 110 0 0 u 4
wx "word (b): ... a 6-minute ordinary call begins 200 s later" "unknown 0" 300 1 0 o 5
t=310
while [ "$t" -lt 660 ]; do
	word "$t" 1 0 o 5 >/dev/null
	t=$((t + 10))
done
wx "word (b): ... more than 5 minutes after the doubt, during the call: unknown" "unknown 0" 660 1 0 o 5
wx "word (b): ... the call ended: unknown" "unknown 0" 670 0 0 o 5
wx "word (b): ... 299 s after the look that saw the end: unknown" "unknown 0" 969 0 0 - 5
wx "word (b): ... 300 s after it: none, never ordinary" "none 0" 970 0 0 - 5
cell_fresh
word 100 0 0 u 1 >/dev/null
word 110 0 0 - 1 >/dev/null
wx "word (b): a doubt with no call after it: none 5 minutes after the look after it" "none 0" 410 0 0 - 1
wx "word (b): ... a later ordinary call is not covered by the old doubt: ordinary" "ordinary 0" 420 0 0 o 2
# The same without a look in between: cell_note forgets a record past its 5
# minutes before the event could renew it.
cell_fresh
word 100 0 0 u 1 >/dev/null
word 110 0 0 - 1 >/dev/null
wx "word (b): a doubt past its 5 minutes at the next look, which sees a new call: not renewed, ordinary" \
	"ordinary 0" 420 0 0 o 2
# android-1 (a): outside Phone mode the cell radio is off by design, so a
# carrier call there is an emergency call, a Wi-Fi call (switched off by
# MOD7 and stopped by the firewall, both unverified on the phone) or
# follows a switch-on by something else, which the module cannot tell
# apart: every call reads unknown.
for m in 'S_STARTED=0' 'SES_CELL=off' 'RADIOS=waiting' 'RADIOS=switched' 'CELL_ON_DONE=0'; do
	cell_fresh
	phone_mode on
	eval "$m"
	word 100 0 0 - 3 >/dev/null
	wx "word (a): outside Phone mode ($m): a short ordinary call: unknown" "unknown 0" 110 0 0 o 4
done
phone_mode off
cell_fresh
word 100 0 0 - 0 >/dev/null
wx "word (a): outside Phone mode: an ordinary call in progress: unknown" "unknown 0" 110 1 0 o 1
wx "word (a): ... the call ended: unknown" "unknown 0" 120 0 0 o 1
wx "word (a): ... the look after the end: unknown" "unknown 0" 130 0 0 - 1
wx "word (a): ... 299 s after it: unknown" "unknown 0" 429 0 0 - 1
wx "word (a): ... then none" "none 0" 430 0 0 - 1
cell_fresh
word 100 0 0 - 1 >/dev/null
wx "word (a): outside Phone mode: an emergency call still reads emergency" "emergency 410" 110 0 0 e 2
cell_fresh
wx "word (a): outside Phone mode: no call: none" "none 0" 100 0 0 - 0
phone_mode on
# android-1 (c): the phone process not running, or another one than at the
# last look: Telecom's emergency check can fail then.
cell_fresh
wx "word (c): the phone process at the first look of the boot: none" "none 0" 100 0 0 - 0
FAKE_PROC=999:1
wx "word (c): another phone process (restarted), no call: unknown" "unknown 0" 110 0 0 - 0
expect "word (c): ... not a call-like event (nothing for MOD6 to hold)" "-/-/110" "$(records)"
wx "word (c): ... the same one at the next look: still unknown (the look after)" "unknown 0" 120 0 0 - 0
wx "word (c): ... 299 s after that look" "unknown 0" 419 0 0 - 0
wx "word (c): ... 300 s after it: none" "none 0" 420 0 0 - 0
expect "word (c): ... then nothing is kept" "-/-/-" "$(records)"
cell_fresh
word 100 0 0 - 0 >/dev/null
FAKE_PROC=1234:9999
wx "word (c): the same pid, another start time (a new process): unknown" "unknown 0" 110 0 0 - 0
cell_fresh
word 100 0 0 - 0 >/dev/null
FAKE_PROC=-
wx "word (c): the phone process not running: unknown" "unknown 0" 110 0 0 - 0
cell_fresh
FAKE_PROC=-
wx "word (c): ... not running at the first look of the boot: unknown" "unknown 0" 100 0 0 - 0
cell_fresh
CELL_RADIO=on
word 100 0 0 - 3 on >/dev/null
FAKE_PROC=999:1
word 110 0 0 - 3 on >/dev/null
wx "word (c)+(b): a restart, then an ordinary call 200 s later: unknown" "unknown 0" 300 1 0 o 4 on
t=310
while [ "$t" -lt 670 ]; do
	word "$t" 1 0 o 4 on >/dev/null
	t=$((t + 10))
done
wx "word (c)+(b): ... the call ended 6 minutes later: unknown" "unknown 0" 670 0 0 o 4 on
wx "word (c)+(b): ... 299 s after the look that saw the end: unknown" "unknown 0" 969 0 0 - 4 on
wx "word (c)+(b): ... 300 s after it: none, never ordinary" "none 0" 970 0 0 - 4 on
FAKE_PROC=1234:5678
cell_fresh
word 100 1 0 e 1 >/dev/null
CELL_EM_AT=0 CELL_EM_SEEN=0
expect "word: a clock below the record clears nothing" "emergency 300" "$(CELL_LAST=500; cell_forget 0; cell_word 1)"

# decide NOW AIR OFF_FOR NARROW LOOK_AGE CALL RADIO [WANT]: cell_decide in a
# given state (WANT: off, phone (started), failsafe).
decide() {
	CELL_AIR=$2 CELL_AIR_OFF_AT=$(($1 - $3)) CELL_NARROW=$4 CELL_LOOKED=$(($1 - $5))
	CL_CALL=$6 CL_CBM=0 CL_RADIO=$7 CELL_LAST='' CELL_TRY_AT='' CELL_ON_DONE=0
	RADIOS='' S_STARTED=0 SES_CELL=off
	case ${8:-off} in
	phone) S_STARTED=1 SES_CELL=phone ;;
	failsafe) RADIOS=waiting ;;
	esac
	cell_decide "$1"
}
expect "cell_decide: airplane mode unreadable" none "$(decide 1000 '' 100 1 0 0 on)"
expect "cell_decide: the radio on, list not narrowed, airplane off 5 s" "wait narrow" "$(decide 1000 0 5 0 0 0 on)"
expect "cell_decide: airplane off 30 s: narrow first" narrow "$(decide 1000 0 30 0 0 0 on)"
expect "cell_decide: narrowed, radio on, nothing holds, fresh look" off "$(decide 1000 0 100 1 0 0 on)"
expect "cell_decide: ... a look 3 s old: look again first" look "$(decide 1000 0 100 1 3 0 on)"
expect "cell_decide: ... a look 2 s old (the turn before): look again first" look "$(decide 1000 0 100 1 2 0 on)"
expect "cell_decide: ... a look 1 s old: look again first" look "$(decide 1000 0 100 1 1 0 on)"
expect "cell_decide: ... the fail-safe with a look from the turn before: look again first" look \
	"$(decide 1000 0 100 1 2 0 on failsafe)"
expect "cell_decide: ... Phone mode's switch-on with a look from the turn before: look again first" look \
	"$(decide 1000 0 100 1 2 0 off phone)"
expect "cell_decide: ... during a call" "held call" "$(decide 1000 0 100 1 0 1 on)"
expect "cell_decide: ... during a call, an old look: held (no new look needed)" "held call" "$(decide 1000 0 100 1 9 1 on)"
expect "cell_decide: radio off" none "$(decide 1000 0 100 1 0 0 off)"
expect "cell_decide: radio unavailable" none "$(decide 1000 0 100 1 0 0 wait)"
expect "cell_decide: radio unknown" "held unknown" "$(decide 1000 0 100 1 0 unknown unknown)"
expect "cell_decide: airplane mode on" none "$(decide 1000 1 0 1 0 0 off)"
expect "cell_decide: Phone mode, airplane on, list not narrowed: power" power "$(decide 1000 1 0 0 0 0 off phone)"
expect "cell_decide: Phone mode, airplane off 5 s, not narrowed" "wait narrow" "$(decide 1000 0 5 0 0 0 off phone)"
expect "cell_decide: Phone mode, narrowed, radio off" power "$(decide 1000 0 100 1 0 0 off phone)"
expect "cell_decide: Phone mode, radio already on" keys "$(decide 1000 0 100 1 0 0 on phone)"
expect "cell_decide: fail-safe before the list is narrowed" failsafe "$(decide 1000 0 5 0 0 0 off failsafe)"
expect "cell_decide: fail-safe during a call" "held call" "$(decide 1000 0 5 0 0 1 on failsafe)"
CELL_LOOKED=''
expect "cell_decide: no look yet" look "$(CELL_AIR=0 cell_decide 1000)"

# --- The cell radio: the watch, turn by turn ----------------------------------------
# Stand-ins for Android: the Settings.Global store (a file), airplane mode
# as ConnectivityService and the phone process (PhoneGlobals) handle it,
# the dumps from variables, and every action recorded in STEPS.
G=$LOGDIR/global
STEPS=$LOGDIR/steps
settings_put() {
	echo "put $1 $2" >>"$STEPS"
	{
		grep -v "^$1=" "$G"
		printf '%s=%s\n' "$1" "$2"
	} >"$G.new"
	mv -f "$G.new" "$G"
}
setting_get() {
	[ -z "${FAKE_NO_SETTINGS-}" ] || return 1
	sed -n "s/^$1=//p" "$G"
}
fake_set() { # KEY VALUE, as Android itself writes it (not recorded)
	{
		grep -v "^$1=" "$G"
		printf '%s=%s\n' "$1" "$2"
	} >"$G.new"
	mv -f "$G.new" "$G"
}
airplane_set() {
	echo "airplane $1" >>"$STEPS"
	_as_cell=$(setting_get cell_on)
	_as_list=$(setting_get airplane_mode_radios)
	case $1 in
	enable)
		fake_set airplane_mode_on 1
		case $_as_list in '' | *cell*)
			if [ "${_as_cell:-1}" = 1 ]; then
				fake_set cell_on 2
				fake_set enable_cellular_on_boot 0
				FAKE_RADIO=0
			fi
			;;
		esac
		;;
	disable)
		fake_set airplane_mode_on 0
		if [ "$_as_cell" = 2 ]; then
			fake_set cell_on 1
			fake_set enable_cellular_on_boot 1
			FAKE_RADIO=1
		fi
		;;
	esac
}
# phone_restart: the phone process starts again (a crash, or a restart of
# system_server), as in Android 16: a new process (pid and start time);
# ServiceStateTracker reads enable_cellular_on_boot (unset: on) and
# airplane mode once, and keeps the radio off unless the first is not 0
# and the second is off; PhoneGlobals, with cell_on 2 and airplane mode
# off, switches it on (and stores 1).
phone_restart() {
	FAKE_PROC=$((${FAKE_PROC%%:*} + 1)):$((${FAKE_PROC#*:} + 100))
	_pr_boot=$(setting_get enable_cellular_on_boot)
	_pr_air=$(setting_get airplane_mode_on)
	FAKE_RADIO=0
	if [ "${_pr_boot:-1}" != 0 ] && [ "$_pr_air" != 1 ]; then FAKE_RADIO=1; fi
	if [ "$(setting_get cell_on)" = 2 ] && [ "$_pr_air" != 1 ]; then
		fake_set cell_on 1
		fake_set enable_cellular_on_boot 1
		FAKE_RADIO=1
	fi
}
# As the real one does, it marks that mobile data is no longer the
# module's on (cell_data_step).
mobile_data_off() {
	echo "mobile data off" >>"$STEPS"
	CELL_DATA_ON=0
}
mobile_data_on() { echo "data enable" >>"$STEPS"; }
settings_list() { cat "$G"; }
framework_ready() { [ -z "${FAKE_NO_SETTINGS-}" ]; }
wifi_off() { echo "wifi off" >>"$STEPS"; }
bluetooth_off() { echo "bluetooth off" >>"$STEPS"; }
cell_dump() {
	if [ "${FAKE_BROKEN:-0}" = 1 ]; then
		echo "Can't find service: $1"
		return 1
	fi
	# shellcheck disable=SC2086 # one word per call
	case $1 in
	telecom) telecom_fixture "$FAKE_HISTORY" $FAKE_CALLS | sed "${FAKE_CUT:+$FAKE_CUT,\$d}" ;;
	telephony.registry) registry_fixture "$FAKE_RADIO" "$FAKE_PHONE0" "$I" ;;
	esac
}
# FAKE_CUT: a sed address; Telecom's dump ends just before it (cut short).
FAKE_CUT=
PROPS='gsm.sim.state=ABSENT,ABSENT'
# watch_reset: a start with the radio off since power-on.
watch_reset() {
	printf 'airplane_mode_on=0\ncell_on=1\nenable_cellular_on_boot=0\nairplane_mode_radios=cell,bluetooth,uwb,wifi,wimax\n' >"$G"
	FAKE_RADIO=0 FAKE_HISTORY=0 FAKE_CALLS='' FAKE_PHONE0=$I FAKE_BROKEN=0 FAKE_NO_SETTINGS='' FAKE_CUT=''
	PROPS='gsm.sim.state=ABSENT,ABSENT'
	CELL_AIR='' CELL_AIR_OFF_AT=0 CELL_NARROW=0 CELL_ECM='' CELL_SIM='' CELL_LOOKED='' CELL_LOOK_NEXT=0
	CELL_LAST='' CELL_BUSY=0 CELL_ID='' CELL_RADIO='' CELL_MINE_AT='' CELL_ON_DONE=0 CELL_TRY_AT='' CELL_HELD=''
	CELL_READ='' CELL_CLOCKLESS=0 CL_CALL=unknown CL_CBM=unknown CL_ID='' CL_RADIO=unknown
	CELL_LIVE='' CELL_XN='' CELL_EM_AT='' CELL_UNK_AT='' CELL_EM_SEEN=0 CELL_UNK_SEEN=0
	CELL_FROM='' CELL_PHONE='' CL_PHONE=- FAKE_PROC=1234:5678
	CELL_WORD='' CELL_WORD_BAD=0 CELL_BAD_AT=0 CELL_BAD_KIND='' CELL_TOLD_AT='' CELL_IMS=off CELL_IMS_AT=0 CELL_IMS_NEXT=0
	CL_KIND=unknown CL_LIVE='' CL_XN='' CL_ALONE=0
	RADIOS='' S_STARTED=0 SES_CELL=off S_PROBLEM='' P_CELL=''
	: >"$STEPS"
	: >"$LOGDIR/module.log"
	NOW=1000
}
# turn [SECONDS]: the clock moves on, and the watch takes a turn (with
# TELL=1 followed by the word to Welcome, as service.sh does).
turn() {
	NOW=$((NOW + ${1:-2}))
	cell_step "$NOW"
	[ "${TELL:-0}" = 0 ] || cell_tell "$NOW"
}
# run_for SECONDS [STEP]: turns STEP seconds apart (default 2); the last
# one ends exactly SECONDS later.
run_for() {
	_rf_end=$((NOW + $1))
	while [ "$NOW" -lt "$_rf_end" ]; do
		_rf_s=${2:-2}
		[ $((_rf_end - NOW)) -ge "$_rf_s" ] || _rf_s=$((_rf_end - NOW))
		turn "$_rf_s"
	done
}
did() { grep -q -x -F "$1" "$STEPS"; }
did_not() { ! grep -q -x -F "$1" "$STEPS"; }
said() { grep -q -F "$1" "$LOGDIR/module.log"; }
said_last() { tail -n 1 "$LOGDIR/module.log" | grep -q -F "$1"; }
steps_empty() { [ ! -s "$STEPS" ]; }
# before A B: the first step A came before the first step B.
before() {
	_bf_a=$(grep -n -x -F "$1" "$STEPS" | head -n 1 | cut -d: -f1)
	_bf_b=$(grep -n -x -F "$2" "$STEPS" | head -n 1 | cut -d: -f1)
	[ -n "$_bf_a" ] && [ -n "$_bf_b" ] && [ "$_bf_a" -lt "$_bf_b" ]
}
# airplane_steps: the airplane-mode steps taken, joined with commas.
airplane_steps() { grep '^airplane ' "$STEPS" | tr '\n' ,; }
step_check() { # DESCRIPTION COMMAND...
	_sc_d=$1
	shift
	if "$@"; then ok "$_sc_d"; else bad "$_sc_d"; fi
}
# radio_up: the watch with the list narrowed and the radio switched on by
# something else; the hold that this starts has just begun.
radio_up() {
	watch_reset
	run_for 32
	FAKE_RADIO=1
	: >"$STEPS"
	: >"$LOGDIR/module.log"
	turn 60
}

watch_reset
turn 0
step_check "watch: the first turn looks, and leaves an idle radio alone" did_not "airplane enable"
step_check "watch: no narrowing in the first 29 s of airplane mode off" eval 'run_for 28; did_not "put airplane_mode_radios cell"'
turn 2
step_check "watch: the list narrowed after 30 s of airplane mode off" did "put airplane_mode_radios cell"
step_check "watch: an idle radio is never switched" eval 'run_for 400 10; did_not "airplane enable" && did_not "airplane disable"'

watch_reset
fake_set airplane_mode_on 1
run_for 120 10
step_check "watch: never narrowed while airplane mode is on" did_not "put airplane_mode_radios cell"
fake_set airplane_mode_on 0
turn 2
step_check "watch: airplane mode switched off by something else holds the radio" said "airplane mode switched off by something else"
FAKE_RADIO=1
turn 2
step_check "watch: off waits for the narrowed list" eval 'run_for 26; did_not "airplane enable"'
run_for 320 10
step_check "watch: 5 minutes after airplane mode went off, the radio is switched off" did "airplane enable"
step_check "watch: ... after the list was narrowed" before "put airplane_mode_radios cell" "airplane enable"

# android-1 (c): a restart of the phone process is a doubt for the word
# only, not a call-like event: 200 s after the radio came on, it does not
# hold the radio past the 5 minutes that the switch-on started.
radio_up
run_for 200 10
FAKE_PROC=4321:9
run_for 90 10
run_for 8
step_check "hold (c): the phone process restarted 200 s after the radio came on: still held at 298 s" did_not "airplane enable"
turn 2
step_check "hold (c): ... released at 300 s, as without the restart" did "airplane enable"
FAKE_PROC=1234:5678

# Held: the radio switched on by something else (an emergency text, or
# the emergency-call path), with airplane mode already off.
radio_up
step_check "hold: the radio on by something else: held (recent)" said "held: recent"
step_check "hold: the radio on: mobile data off again" did "mobile data off"
step_check "hold: the radio on: enable_cellular_on_boot 1 while held" did "put enable_cellular_on_boot 1"
step_check "hold: ... not 0" did_not "put enable_cellular_on_boot 0"
run_for 290 10
run_for 8
step_check "hold: still held 298 s after it was seen" did_not "airplane enable"
step_check "hold: enable_cellular_on_boot still 1 at 298 s" did_not "put enable_cellular_on_boot 0"
turn 2
step_check "hold: released at 300 s: the radio off by airplane mode" did "airplane enable"
step_check "hold: release logged" said "the cell radio off (airplane mode"
step_check "hold: released: enable_cellular_on_boot 0 just before the switch-off" before \
	"put enable_cellular_on_boot 0" "airplane enable"

# The look a switch-off uses is taken in the same turn: a call that begins
# to ring between two turns, right after a look, stops the release.
radio_up
run_for 230 10
turn 10
CELL_LAST=$((NOW - CELL_AFTER + 1))
: >"$STEPS"
FAKE_CALLS=RINGING FAKE_HISTORY=1 FAKE_PHONE0='1 5 0 0 0 0'
turn 2
step_check "hold: a call ringing since the last turn's look: no switch-off" did_not "airplane enable"
step_check "hold: ... a look was taken in this turn" test "$CELL_LOOKED" = "$NOW"
step_check "hold: ... held (call)" said_last "held: call"

# Switched on again right after the module's switch-off, before its next
# turn (an emergency text, the person): still an event.
radio_up
run_for 300 10
step_check "hold: (the radio off after the hold)" did "airplane enable"
fake_set airplane_mode_on 0
fake_set cell_on 1
FAKE_RADIO=1
: >"$STEPS"
: >"$LOGDIR/module.log"
turn 2
step_check "hold: airplane mode off again right after the switch-off: seen" said "switched off by something else"
run_for 290 10
step_check "hold: ... held 5 minutes" did_not "airplane enable"
run_for 20
step_check "hold: ... then released" did "airplane enable"

for c in RINGING DIALING ACTIVE ON_HOLD CONNECTING; do
	radio_up
	FAKE_CALLS=$c FAKE_HISTORY=1
	run_for 12
	step_check "hold: a call $c in Telecom: held (call)" said "held: call"
	run_for 400 10
	step_check "hold: a call $c: still held after 400 s" did_not "airplane enable"
done
for p in '1 5 0 0 0 0' '2 0 1 0 0 0' '2 0 0 2 0 0'; do
	radio_up
	FAKE_PHONE0=$p
	run_for 400 10
	step_check "hold: the registry alone shows a call ($p): held" eval 'said "held: call" && did_not "airplane enable"'
done

radio_up
FAKE_CALLS=ACTIVE FAKE_HISTORY=1
run_for 400 10
FAKE_CALLS=''
run_for 10
step_check "hold: the call ended: held (recent)" said_last "held: recent"
run_for 280 10
run_for 6
step_check "hold: still held just under 5 minutes after the end" did_not "airplane enable"
run_for 14
step_check "hold: released once 5 minutes have passed since the end" did "airplane enable"

radio_up
PROPS='gsm.sim.state=ABSENT,ABSENT
ril.cdma.inecmmode=true'
turn 2
step_check "hold: emergency callback mode (the property): held (callback)" said "held: callback"
run_for 400 10
step_check "hold: callback mode: still held after 400 s" did_not "airplane enable"
PROPS='gsm.sim.state=ABSENT,ABSENT
ril.cdma.inecmmode=false'
run_for 290 10
step_check "hold: callback mode over: held for 5 more minutes" did_not "airplane enable"
run_for 30
step_check "hold: callback mode over: released after 5 minutes" did "airplane enable"

for p in '0 0 0 0 300000 0' '0 0 0 0 0 300000'; do
	radio_up
	FAKE_PHONE0=$p
	run_for 400 10
	step_check "hold: callback mode in the registry ($p): held" eval 'said "held: callback" && did_not "airplane enable"'
	FAKE_PHONE0=$I
	run_for 290 10
	step_check "hold: callback mode in the registry over: held 5 more minutes" did_not "airplane enable"
	run_for 30
	step_check "hold: callback mode in the registry over: released" did "airplane enable"
done

radio_up
FAKE_BROKEN=1
run_for 40
step_check "hold: the state cannot be read: held (unknown)" said "held: unknown"
run_for 400 10
step_check "hold: unknown: still held after 400 s" did_not "airplane enable"
FAKE_BROKEN=0
run_for 40
step_check "hold: readable again: logged" said "can be read again"
run_for 250 10
step_check "hold: readable again: held for 5 more minutes" did_not "airplane enable"
run_for 50
step_check "hold: readable again: released after 5 minutes" did "airplane enable"

radio_up
run_for 250 10
FAKE_HISTORY=9
run_for 12
run_for 50 10
step_check "hold: a call that began and ended between two looks: held" did_not "airplane enable"
run_for 250 10
step_check "hold: released 5 minutes after the call number moved" did "airplane enable"

radio_up
NOW=0
FAKE_RADIO=1
CELL_LAST=''
cell_step 0
cell_step 0
step_check "hold: no time since boot: held (unknown)" did_not "airplane enable"
NOW=5000
run_for 290 10
step_check "hold: the time since boot readable again: held 5 more minutes" did_not "airplane enable"
run_for 20
step_check "hold: ... then released" did "airplane enable"

# getprop failing for the callback-mode property: held as unknown.
radio_up
# shellcheck disable=SC2317,SC2329 # called by cell_look
getprop() { return 127; }
run_for 12
step_check "hold: the callback-mode property cannot be read: held (unknown)" said "held: unknown"
getprop() { printf '%s\n' "$PROPS" | sed -n "s/^$1=//p"; }

# Allowed during a hold: mobile data off; enable_cellular_on_boot is kept
# at 1, so that a restart of the phone process does not switch the radio
# off (it would read 0).
radio_up
FAKE_CALLS=ACTIVE FAKE_HISTORY=1
turn 2
: >"$STEPS"
fake_set enable_cellular_on_boot 0
turn 2
step_check "during a call: enable_cellular_on_boot 1 again" did "put enable_cellular_on_boot 1"
step_check "during a call: no airplane step" did_not "airplane enable"
FAKE_RADIO=0
phone_restart
expect "during a call: a restart of the phone process keeps the radio on" 1 "$FAKE_RADIO"

# The module switched the radio off; then an emergency call: Android's
# path switches airplane mode off and the radio on, and stores
# enable_cellular_on_boot=1. Mobile data off again, and 1 kept through the
# call, callback mode and the 5 minutes after, even across a restart of
# the phone process; then 0 again and the radio off.
radio_up
run_for 300 10
step_check "emergency call: (the radio off after the hold)" did "airplane enable"
: >"$STEPS"
: >"$LOGDIR/module.log"
fake_set airplane_mode_on 0
fake_set cell_on 1
fake_set enable_cellular_on_boot 1
FAKE_RADIO=1 FAKE_CALLS=ACTIVE FAKE_HISTORY=2 FAKE_PHONE0='2 0 1 0 0 0'
turn 2
step_check "emergency call: enable_cellular_on_boot set by a switch-on: mobile data off again" eval \
	'said "changed to 1 by something else" && did "mobile data off"'
step_check "emergency call: enable_cellular_on_boot left at 1" did_not "put enable_cellular_on_boot 0"
run_for 60 10
FAKE_CALLS='' FAKE_PHONE0=$I
PROPS='gsm.sim.state=ABSENT,ABSENT
ril.cdma.inecmmode=true'
run_for 60 10
phone_restart
expect "emergency callback mode: a restart of the phone process keeps the radio on" 1 "$FAKE_RADIO"
run_for 200 10
step_check "emergency callback mode: no switch-off, enable_cellular_on_boot still 1" eval \
	'did_not "airplane enable" && did_not "put enable_cellular_on_boot 0"'
PROPS='gsm.sim.state=ABSENT,ABSENT
ril.cdma.inecmmode=false'
run_for 290 10
phone_restart
expect "callback mode over 290 s ago: a restart of the phone process keeps the radio on" 1 "$FAKE_RADIO"
step_check "callback mode over 290 s ago: still no switch-off" did_not "airplane enable"
run_for 20
step_check "callback mode over 5 minutes ago: enable_cellular_on_boot 0, then the radio off" before \
	"put enable_cellular_on_boot 0" "airplane enable"

# The radio off since power-on (enable_cellular_on_boot=0 stored); an
# emergency call switches it on without changing any setting. The watch
# stores 1 while the call and callback mode last.
watch_reset
run_for 40
: >"$STEPS"
FAKE_RADIO=1 FAKE_CALLS=DIALING FAKE_HISTORY=1 FAKE_PHONE0='2 0 3 0 0 0'
run_for 70
step_check "radio on for a call from power-on: enable_cellular_on_boot 1" did "put enable_cellular_on_boot 1"
FAKE_CALLS='' FAKE_PHONE0='0 0 0 0 300000 0'
run_for 30 10
phone_restart
expect "radio on for a call from power-on, callback mode: a restart keeps it on" 1 "$FAKE_RADIO"

# A VoIP call with the cell radio off: nothing to keep on.
watch_reset
run_for 40
: >"$STEPS"
FAKE_CALLS=ACTIVE:voip FAKE_HISTORY=1
run_for 70
expect "VoIP call, the cell radio off: the call is seen" 1 "$CL_CALL"
step_check "VoIP call, the cell radio off: enable_cellular_on_boot stays 0" did_not "put enable_cellular_on_boot 1"
: >"$STEPS"
PROPS='gsm.sim.state=LOADED,ABSENT'
turn 2
step_check "a SIM's state changed: mobile data off" did "mobile data off"

# The fail-safe during a call: Wi-Fi and mobile data at once, the cell
# radio and Bluetooth after the hold.
radio_up
FAKE_CALLS=ACTIVE FAKE_HISTORY=1
turn 2
: >"$STEPS"
RADIOS=wanted
turn 2
step_check "fail-safe: Wi-Fi off at once during a call" did "wifi off"
step_check "fail-safe: mobile data off at once during a call" did "mobile data off"
step_check "fail-safe: no airplane step during a call" did_not "airplane enable"
step_check "fail-safe: no Bluetooth off during a call" did_not "bluetooth off"
expect "fail-safe: waiting" waiting "$RADIOS"
expect "fail-safe: status says the rest follows, not why" "cellular radio and Bluetooth off shortly" "$P_CELL"
case $S_PROBLEM$P_CELL in *call*) bad "fail-safe: status mentions a call" ;; *) ok "fail-safe: status says nothing of a call" ;; esac
run_for 400 10
step_check "fail-safe: still waiting while the call lasts" did_not "airplane enable"
FAKE_CALLS=''
run_for 290 10
step_check "fail-safe: waiting 5 minutes after the call" did_not "airplane enable"
run_for 30
step_check "fail-safe: the cell radio off after the hold" did "airplane enable"
step_check "fail-safe: Bluetooth off after the hold" did "bluetooth off"
expect "fail-safe: switched" switched "$RADIOS"
expect "fail-safe: nothing waits any more" "" "$P_CELL"

# The fail-safe with nothing holding it: all at once, even before the list
# is narrowed (Wi-Fi goes off with airplane mode then, as wanted here).
watch_reset
turn 0
RADIOS=wanted
turn 2
step_check "fail-safe, no call: Wi-Fi off" did "wifi off"
step_check "fail-safe, no call: airplane mode on" did "airplane enable"
step_check "fail-safe, no call: Bluetooth off" did "bluetooth off"

# Phone mode (WEL8 supplies the choice; session_cell says "off" today).
watch_reset
SES_CELL=phone
run_for 60
step_check "Phone mode: nothing before Start (D12)" did_not "airplane disable"
S_STARTED=1
turn 2
step_check "Phone mode: switched on at Start" did "airplane disable"
step_check "Phone mode: mobile data off before the switch-on" before "mobile data off" "airplane enable"
step_check "Phone mode: mobile_data_always_on 0 before the switch-on" before "put mobile_data_always_on 0" "airplane enable"
expect "Phone mode: enable then disable (the radio was off since power-on)" "airplane enable,airplane disable," \
	"$(airplane_steps)"
: >"$STEPS"
turn 2
step_check "Phone mode: enable_cellular_on_boot 0 again after the switch-on" did "put enable_cellular_on_boot 0"
step_check "Phone mode: mobile data off again after the switch-on" did "mobile data off"
run_for 600 10
step_check "Phone mode: the module's own switch-on is not switched off" did_not "airplane enable"
FAKE_RADIO=0
: >"$STEPS"
run_for 20
step_check "Phone mode: the phone process restarted (radio off): on again" did "airplane disable"
run_for 20
fake_set airplane_mode_on 1
fake_set cell_on 2
FAKE_RADIO=0
: >"$STEPS"
run_for 400 10
step_check "Phone mode: airplane mode switched on by the person is left alone" eval 'did_not "airplane disable"'

watch_reset
SES_CELL=phone
fake_set airplane_mode_on 1
fake_set cell_on 2
run_for 10
S_STARTED=1
turn 2
expect "Phone mode, airplane mode on: only 'disable'" "airplane disable," "$(airplane_steps)"

watch_reset
SES_CELL=phone
run_for 40
FAKE_CALLS=ACTIVE:voip FAKE_HISTORY=1
S_STARTED=1
run_for 100 10
step_check "Phone mode: the switch-on (enable and disable) waits during a call" eval \
	'did_not "airplane enable" && did_not "airplane disable"'
step_check "Phone mode: ... logged" said "held: call"

watch_reset
SES_CELL=phone
FAKE_RADIO=1
run_for 40
S_STARTED=1
: >"$STEPS"
turn 2
step_check "Phone mode, the radio already on: no airplane step" eval 'did_not "airplane enable" && did_not "airplane disable"'
step_check "Phone mode, the radio already on: mobile data off" did "mobile data off"

watch_reset
SES_CELL=off
S_STARTED=1
run_for 60
step_check "session off: no switch-on after Start" did_not "airplane disable"

# The module's files gone (Magisk itself uninstalled while the loop still
# runs) after uninstall.sh's restore: the watch writes nothing more.
watch_reset
run_for 40
: >"$STEPS"
{
	grep -v -e '^enable_cellular_on_boot=' -e '^airplane_mode_radios=' "$G"
	echo 'airplane_mode_radios=cell,bluetooth,uwb,wifi,wimax'
} >"$G.new"
mv -f "$G.new" "$G"
FAKE_RADIO=1
conf_kept=$SETTINGS_CONF
SETTINGS_CONF=$LOGDIR/removed/settings.conf
run_for 120 10
SETTINGS_CONF=$conf_kept
step_check "module removed: the restored values are left alone" steps_empty

# Shutdown: airplane mode stored off without a broadcast, unless held.
watch_reset
fake_set airplane_mode_on 1
fake_set cell_on 2
run_for 400 10
: >"$STEPS"
cell_shutdown "$NOW"
expect "shutdown: cell_on 1, then airplane mode 0, no airplane step" "put cell_on 1,put airplane_mode_on 0," \
	"$(tr '\n' , <"$STEPS")"
watch_reset
fake_set airplane_mode_on 1
fake_set cell_on 2
FAKE_CALLS=ACTIVE:voip FAKE_HISTORY=1
run_for 20
: >"$STEPS"
cell_shutdown "$NOW"
step_check "shutdown during a call: airplane mode left as it is" eval 'did_not "put airplane_mode_on 0" && did_not "put cell_on 1"'
step_check "shutdown during a call: logged" said "shutdown: airplane mode left as it is, held: call"
watch_reset
fake_set airplane_mode_on 1
fake_set cell_on 2
run_for 20
FAKE_BROKEN=1
: >"$STEPS"
cell_shutdown "$NOW"
step_check "shutdown, the state unreadable: airplane mode left as it is" did_not "put airplane_mode_on 0"
watch_reset
run_for 20
: >"$STEPS"
cell_shutdown "$NOW"
step_check "shutdown, airplane mode off and cell_on 1: nothing to store" steps_empty

# --- The module's word (MOD11): telling Welcome ---------------------------------------
# Stand-ins: the device owner (FAKE_OWNER) and 'content call' (word_send),
# which records its arguments in WORDS and prints FAKE_ANSWER, or nothing
# (the real tool prints a refusal on standard error and exits 0).
WORDS=$LOGDIR/words
FAKE_OWNER=1
OK_ANSWER='Result: Bundle[{v=1}]'
FAKE_ANSWER=$OK_ANSWER
welcome_is_owner() { [ "$FAKE_OWNER" = 1 ]; }
word_send() {
	echo "$*" >>"$WORDS"
	[ -z "$FAKE_ANSWER" ] || printf '%s\n' "$FAKE_ANSWER"
	return 0
}
words_n() { grep -c "${1:-.}" "$WORDS"; }
last_word() { tail -n 1 "$WORDS"; }
# told KIND UNTIL [IMS IMS_AT]: the arguments of a word told after the look
# taken now.
told() {
	echo "--extra v:i:1 --extra calls:s:$1 --extra at:l:$CELL_LOOKED --extra until:l:$2 --extra ims:s:${3:-off} --extra ims_at:l:${4:-0}"
}
FAKE_ANSWER=$OK_ANSWER
if welcome_tell ordinary 1234 0 off 0; then ok "welcome_tell: true on Welcome's answer"; else bad "welcome_tell: refused Welcome's answer"; fi
expect "welcome_tell: the arguments" \
	"--extra v:i:1 --extra calls:s:ordinary --extra at:l:1234 --extra until:l:0 --extra ims:s:off --extra ims_at:l:0" "$(last_word)"
for a in '' 'Result: Bundle[{v=2}]' 'Result: null' "$OK_ANSWER
$OK_ANSWER" "Error while accessing provider:org.antumbra.welcome.state"; do
	FAKE_ANSWER=$a
	d=$(printf '%s' "$a" | tr '\n' '|')
	if welcome_tell none 1 0 off 0; then bad "welcome_tell: took [$d] as Welcome's answer"; else ok "welcome_tell: false on [$d]"; fi
done
FAKE_ANSWER=$OK_ANSWER

TELL=1
# last_kind, last_at: the calls word and the look's time of the last word
# told; words_since N: the words told after the first N.
last_kind() { last_word | sed -n 's/.* calls:s:\([a-z]*\) .*/\1/p'; }
last_at() { last_word | sed -n 's/.* at:l:\([0-9]*\) .*/\1/p'; }
words_since() { tail -n +$(($1 + 1)) "$WORDS"; }
# The phone process's IMS dump in a Phone-mode session: nothing here (read
# as unknown); the IMS section below has its own.
# shellcheck disable=SC2317,SC2329 # called by ims_step
ims_dump() { :; }
watch_reset
: >"$WORDS"
turn 0
expect "tell: the first turn tells Welcome 'none' (replacing an earlier run's word)" "$(told none 0)" "$(last_word)"
run_for 400 10
expect "tell: nothing more while nothing happens" 1 "$(words_n)"
# android-1 (a): an ordinary call outside Phone mode (every session until
# WEL8; a VoIP call through Telecom, or a call on a radio the module did
# not switch on): unknown while it lasts and for 5 minutes after it,
# told once, never ordinary.
FAKE_CALLS=ACTIVE FAKE_HISTORY='1:open' FAKE_PHONE0='2 0 1 0 0 0'
began=$NOW
run_for 70 10
expect "tell (a): outside Phone mode, during an ordinary call: unknown" unknown "$(last_kind)"
step_check "tell (a): ... from a look during the call" test "$(last_at)" -gt "$began"
n=$(words_n)
run_for 100 10
expect "tell (a): ... told once while it lasts" "$n" "$(words_n)"
FAKE_CALLS='' FAKE_HISTORY=1 FAKE_PHONE0=$I
run_for 10 10
end=$CELL_LOOKED
run_for 280 10
expect "tell (a): ... 280 s after the end: still unknown" unknown "$(last_kind)"
# The doubt counts from the look after the end; the radio, released by
# then, is looked at every 60 s.
run_for 90 10
expect "tell (a): ... 5 minutes after the look after the end: none" none "$(last_kind)"
n=$(words_n)
run_for 600 10
expect "tell (a): then no word at all" "$n" "$(words_n)"
expect "tell (a): then nothing is kept about the call" "-/-/-" "$(records)"
expect "tell (a): never ordinary" 0 "$(words_n calls:s:ordinary)"
step_check "tell (a): (the end was seen)" test "$end" -gt 0
# A VoIP call (Telecom lists it, voip=true) outside Phone mode: the same.
watch_reset
: >"$WORDS"
turn 0
FAKE_CALLS=ACTIVE:voip FAKE_HISTORY='1:open'
run_for 70 10
FAKE_CALLS='' FAKE_HISTORY=1
run_for 400 10
expect "tell (a): a VoIP call outside Phone mode: unknown, then none, never ordinary" "unknown,none,0" \
	"$(words_since 1 | sed -n 's/.* calls:s:\([a-z]*\) .*/\1/p' | tr '\n' ,)$(words_n calls:s:ordinary)"

# Emergency callback mode (the registry): emergency, until 5 minutes after
# the look; the radio stays as MOD6 holds it.
watch_reset
: >"$WORDS"
turn 0
FAKE_PHONE0='0 0 0 0 300000 0'
run_for 70 10
expect "tell: callback mode: emergency until 5 minutes after the look" \
	"$(told emergency $((CELL_LOOKED + 300)))" "$(last_word)"
FAKE_PHONE0=$I
run_for 20 10
em_at=$CELL_EM_AT
run_for 200 10
expect "tell: callback mode over: still emergency, until 5 minutes after the look that saw it end" \
	"$(told emergency $((em_at + 300)))" "$(last_word)"
run_for 100 10
expect "tell: callback mode over 5 minutes ago: none" "$(told none 0)" "$(last_word)"

# An emergency call between two looks (Telecom's entry).
watch_reset
: >"$WORDS"
turn 0
FAKE_HISTORY='1:e'
run_for 70 10
expect "tell: an emergency call between two looks: emergency" "$(told emergency $((CELL_EM_AT + 300)))" "$(last_word)"
step_check "tell: ... the radio left alone (no switch-on, no switch-off)" did_not "airplane enable"

# The state cannot be read: unknown, told once while it lasts.
watch_reset
: >"$WORDS"
turn 0
FAKE_BROKEN=1
run_for 120 10
case $(last_word) in
*' calls:s:unknown '*' until:l:0 '*) ok "tell: the state cannot be read: unknown" ;;
*) bad "tell: the state cannot be read: unknown: got [$(last_word)]" ;;
esac
expect "tell: unknown is told once while it lasts" 1 "$(words_n calls:s:unknown)"

# Not the device owner: nothing is sent, until Welcome is.
watch_reset
: >"$WORDS"
FAKE_OWNER=0
turn 0
FAKE_CALLS=ACTIVE FAKE_HISTORY='1:open'
run_for 100 10
step_check "tell: nothing sent while Welcome is not the device owner" test ! -s "$WORDS"
FAKE_OWNER=1
run_for 10 10
expect "tell: Welcome the device owner: the word is sent" "$(told unknown 0)" "$(last_word)"

# Welcome refuses (one without module_word answers "Result: null"): logged
# once; tried again every 300 s, not after each look, but at once for a
# word of another kind or an emergency word; logged once when it takes
# the word again. The log never names a word.
watch_reset
: >"$WORDS"
FAKE_ANSWER='Result: null'
turn 0
expect "tell: Welcome refuses: logged once" 1 "$(grep -c "did not take the module's word" "$LOGDIR/module.log")"
run_for 600 10
expect "tell (r-2): Welcome refuses: tried again every 300 s, not after each look (3 tries in 600 s)" 3 "$(words_n)"
n=$(words_n)
FAKE_CALLS=ACTIVE FAKE_HISTORY='1:open' FAKE_PHONE0='2 0 1 0 0 0'
run_for 60 10
expect "tell (r-2): ... a word of another kind: tried at once (the next look)" "$((n + 1)) unknown" "$(words_n) $(last_kind)"
run_for 60 10
expect "tell (r-2): ... not again while it stays the same" "$((n + 1))" "$(words_n)"
FAKE_CALLS='' FAKE_HISTORY=1 FAKE_PHONE0='0 0 0 0 300000 0'
run_for 30 10
expect "tell (r-2): ... an emergency word: tried after each look" "$((n + 4)) emergency" "$(words_n) $(last_kind)"
FAKE_PHONE0=$I
FAKE_ANSWER=$OK_ANSWER
run_for 10 10
expect "tell: Welcome takes it again: logged once" 1 "$(grep -c "takes the module's word again" "$LOGDIR/module.log")"
expect "tell: ... the refusal logged once in all" 1 "$(grep -c "did not take the module's word" "$LOGDIR/module.log")"
step_check "tell: the log names no word" test -z "$(grep -E 'ordinary|calls:|until:|ims:|ims=' "$LOGDIR/module.log")"
FAKE_CALLS='' FAKE_HISTORY=0

# Phone mode (WEL8 supplies the choice; session_cell says "off" today):
# the only place a call can read ordinary.
# phone_on: a Phone-mode session after Start, the module's switch-on done,
# nothing going on (the IMS reading, unknown here, is told every 300 s).
phone_on() {
	watch_reset
	: >"$WORDS"
	S_STARTED=1 SES_CELL=phone
	turn 0
	run_for 100 10
	: >"$STEPS"
	: >"$LOGDIR/module.log"
}
phone_on
step_check "tell: Phone mode on (the switch-on done, the radio on)" test "$CELL_ON_DONE$FAKE_RADIO" = 11
expect "tell: Phone mode on: none" none "$(last_kind)"
n=$(words_n)
FAKE_CALLS=ACTIVE FAKE_HISTORY='1:open' FAKE_PHONE0='2 0 1 0 0 0'
run_for 120 10
expect "tell: Phone mode, during an ordinary call: ordinary" ordinary "$(last_kind)"
expect "tell (r-2): ... one word during the call (it changed once), not one per look" 1 "$(words_since "$n" | grep -c .)"
FAKE_CALLS='' FAKE_HISTORY=1 FAKE_PHONE0=$I
run_for 10 10
end=$CELL_LOOKED
expect "tell: the call ended: ordinary, from the look that saw the end" "ordinary $end" "$(last_kind) $(last_at)"
n=$(words_n)
run_for 50 10
expect "tell (r-2): after the call: a word after each look again" 5 "$(words_since "$n" | grep -c 'calls:s:ordinary ')"
run_for 230 10
expect "tell: 280 s after the end: still ordinary" ordinary "$(last_kind)"
run_for 30 10
expect "tell: 5 minutes after the end: none" none "$(last_kind)"
n=$(words_n)
run_for 600 10
expect "tell: then nothing but none (the IMS reading every 300 s)" 0 "$(words_since "$n" | grep -c -v 'calls:s:none ')"
expect "tell: then nothing is kept about the call" "-/-/-" "$(records)"
# An emergency call in Phone mode: emergency after each look (its end moves on).
phone_on
n=$(words_n)
FAKE_CALLS=ACTIVE FAKE_HISTORY='1:e+open' FAKE_PHONE0='2 0 1 0 0 0'
run_for 60 10
expect "tell (r-2): an emergency call: a word after each look, its end moving on" "6 $((CELL_LOOKED + 300))" \
	"$(words_since "$n" | grep -c 'calls:s:emergency ') $(last_word | sed -n 's/.* until:l:\([0-9]*\) .*/\1/p')"
FAKE_CALLS='' FAKE_HISTORY=0 FAKE_PHONE0=$I
# safety-1 in the watch: call 1 seen in Analytics only (not listed yet,
# open) at one look; flagged by the network and ended before the next.
phone_on
FAKE_HISTORY='1:open'
run_for 10 10
expect "tell (safety-1): a call in Analytics only, not listed, open: ordinary so far" ordinary "$(last_kind)"
FAKE_HISTORY='1:ecall'
run_for 10 10
expect "tell (safety-1): ... flagged ecall and ended by the next look: emergency" emergency "$(last_kind)"
phone_on
FAKE_HISTORY='1:open'
run_for 10 10
run_for 10 10
expect "tell (safety-1): ... still unlisted and open at the next look: unknown" unknown "$(last_kind)"
FAKE_HISTORY=1
run_for 400 10
expect "tell (safety-1): ... never ordinary after the doubt" 1 "$(words_n calls:s:ordinary)"
FAKE_HISTORY=0
# The entry open and not listed at many looks (Telecom's timing; the third
# review's case): the call stays in scope, unknown at every look, until a
# look reads its entry ended. Here it is listed only between two looks,
# flagged ecall by the network and ended there; an ordinary call follows
# between two later looks. Emergency, never ordinary, from the look that
# read the end until 5 minutes after the later call.
phone_on
FAKE_HISTORY='1:open'
run_for 10 10
expect "tell (safety-1): a call in Analytics only, not listed, open: ordinary so far" ordinary "$(last_kind)"
n=$(words_n)
run_for 150 10
expect "tell (safety-1): ... open and not listed at 15 more looks: unknown" unknown "$(last_kind)"
expect "tell (safety-1): ... still read at every look (kept in LIVE)" "1 1" "$CELL_LIVE $CELL_ID"
FAKE_HISTORY='1:ecall'
run_for 10 10
end=$CELL_LOOKED
expect "tell (safety-1): ... listed, flagged ecall and ended between two looks: emergency, 5 minutes from the look" \
	"emergency $end $((end + 300))" "$(last_kind) $(last_at) $(last_word | sed -n 's/.* until:l:\([0-9]*\) .*/\1/p')"
expect "tell (safety-1): ... the look that read the end is a call-like event" "$end" "$CELL_LAST"
run_for 250 10
FAKE_HISTORY='1:ecall 2'
run_for 20 10
expect "tell (safety-1): ... an ordinary call 260 s after: still emergency" emergency "$(last_kind)"
run_for 600 10
expect "tell (safety-1): ... then none, never ordinary after the first look" "none 0" \
	"$(last_kind) $(words_since "$n" | grep -c 'calls:s:ordinary ')"
FAKE_HISTORY=0
# The same turn by turn, with the call in the registry while it is listed:
# call 1's entry open and not listed from 1110 to 1260, the call listed
# from 1262 to 1268 only (between two looks), flagged ecall by the network
# at 1265 and ended at 1268; an ordinary call 2 listed from 1522 to 1528,
# between two looks too (Welcome would see it end at 1528). Emergency from
# the look at 1270 until 5 minutes after the look that saw call 2 end,
# never ordinary.
phone_on
FAKE_HISTORY='1:open'
run_for 10 10
n=$(words_n)
run_for 150 10
FAKE_CALLS=DIALING@1 FAKE_PHONE0='2 0 1 0 0 0'
turn 2
FAKE_HISTORY='1:ecall+open' FAKE_CALLS=ACTIVE:ecall@1
turn 3
FAKE_HISTORY='1:ecall' FAKE_CALLS='' FAKE_PHONE0=$I
turn 3
expect "tell (safety-1, turn by turn): ... no look while call 1 was listed" 1260 "$CELL_LOOKED"
turn 2
expect "tell (safety-1, turn by turn): ... the look after call 1's end: emergency" "emergency 1270" "$(last_kind) $(last_at)"
run_for 250 10
FAKE_HISTORY='1:ecall 2:open' FAKE_CALLS=ACTIVE@2 FAKE_PHONE0='2 0 1 0 0 0'
turn 2
FAKE_HISTORY='1:ecall 2' FAKE_CALLS='' FAKE_PHONE0=$I
turn 6
turn 2
expect "tell (safety-1, turn by turn): ... the look after call 2's end: emergency, 5 minutes from it" \
	"emergency 1530 1830" "$(last_kind) $(last_at) $(last_word | sed -n 's/.* until:l:\([0-9]*\) .*/\1/p')"
run_for 600 10
expect "tell (safety-1, turn by turn): ... then none, never ordinary after the first look" "none 0" \
	"$(last_kind) $(words_since "$n" | grep -c 'calls:s:ordinary ')"
FAKE_HISTORY=0
# A call Telecom dropped before listing it (no account to place it): its
# entry never ends, so in Phone mode the word stays unknown while Telecom
# keeps that entry, an ordinary call after it included.
phone_on
FAKE_HISTORY='1:open'
run_for 10 10
n=$(words_n)
run_for 600 10
expect "tell (safety-1): a call dropped before Telecom listed it: unknown, 10 minutes later too" unknown "$(last_kind)"
FAKE_HISTORY='1:open 2'
run_for 400 10
expect "tell (safety-1): ... an ordinary call after it: unknown, never ordinary after the first look" "unknown 0" \
	"$(last_kind) $(words_since "$n" | grep -c 'calls:s:ordinary ')"
FAKE_HISTORY=0
# Telecom's dump cut short (dumpsys gave up, or Telecom was busy) after an
# ordinary call: Analytics lists the newest call last, so the cut loses
# it, here an emergency call. Unknown, never ordinary; then emergency once
# the whole dump is read.
phone_on
FAKE_HISTORY=1
run_for 10 10
expect "tell: an ordinary call between two looks: ordinary" ordinary "$(last_kind)"
n=$(words_n)
FAKE_HISTORY='1 2:e' FAKE_CUT='/^  Call TC@2: {$/'
run_for 10 10
expect "tell: Telecom's dump cut before the newest entry: unknown" unknown "$(last_kind)"
FAKE_CUT=''
run_for 30 10
expect "tell: the whole dump again: emergency" emergency "$(last_kind)"
step_check "tell: no ordinary word once the dump was cut" test -z "$(words_since "$n" | grep -F 'calls:s:ordinary ')"
FAKE_HISTORY=0
# android-1 (c): the phone process restarted (Telecom's emergency check
# fails while it does): unknown for 5 minutes, no radio step and no hold
# for it; then (b): a 6-minute call that follows keeps it unknown until 5
# minutes after its end.
phone_on
FAKE_PROC=4321:9
run_for 10 10
expect "tell (c): the phone process restarted: unknown" unknown "$(last_kind)"
step_check "tell (c): ... no radio step" steps_empty
step_check "tell (c): ... nothing logged" test ! -s "$LOGDIR/module.log"
run_for 100 10
FAKE_CALLS=ACTIVE FAKE_HISTORY='1:open' FAKE_PHONE0='2 0 1 0 0 0'
run_for 360 10
FAKE_CALLS='' FAKE_HISTORY=1 FAKE_PHONE0=$I
n=$(words_n)
run_for 10 10
end=$CELL_LOOKED
run_for 290 10
expect "tell (c)+(b): ... 290 s after the end of a 6-minute call that followed: still unknown" unknown "$(last_kind)"
run_for 300 10
expect "tell (c)+(b): ... then none" none "$(last_kind)"
expect "tell (c)+(b): ... never ordinary" 0 "$(words_since "$n" | grep -c 'calls:s:ordinary ')"
phone_on
FAKE_PROC=-
run_for 10 10
expect "tell (c): the phone process not running: unknown" unknown "$(last_kind)"
phone_on
phone_restart
run_for 10 10
expect "tell (c): MOD6's stand-in restart of the phone process: unknown" unknown "$(last_kind)"
FAKE_CALLS='' FAKE_HISTORY=0 FAKE_PROC=1234:5678
S_STARTED=0 SES_CELL=off

# service.sh: a turn that looked tells Welcome the word, then checks the
# ports again at once, so that neither the look nor the word (up to 10 s)
# is added to the next turn's wait (regressions-3); the live list of apps
# with carrier privileges (MOD10) comes after the word on the cell radio,
# and a turn that read or told it checks the ports too; so does a turn in
# which the look (UI2) asked the settings provider, or the launcher (UI4)
# a system service.
# line_of PATTERN: the number of the one line of service.sh that is
# exactly PATTERN (a fixed string, the indentation included).
line_of() { grep -n -x -F "$1" "$MODULE/service.sh" | sed 's/:.*//'; }
# shellcheck disable=SC2016 # lines of service.sh, not expanded here
r="$(line_of '		cell_step "$NOW"') $(line_of '		cell_tell "$NOW"') $(line_of '		cell_offer_tell "$NOW"')"
# shellcheck disable=SC2016 # lines of service.sh, not expanded here
r="$r $(line_of '		priv_step "$NOW"') $(line_of '		look_step "$NOW"') $(line_of '		launcher_step "$NOW"')"
# shellcheck disable=SC2016 # lines of service.sh, not expanded here
r="$r $(line_of '		{ [ "$CELL_LOOKED" = "$NOW" ] || [ "$CELL_OFFER_TOLD" = "$NOW" ] || [ "$PRIV_TURN" = "$NOW" ] || [ "$LOOK_TURN" = "$NOW" ] || [ "$LAUNCH_TURN" = "$NOW" ]; } && ports_check')"
case $r in
[0-9]*' '[0-9]*' '[0-9]*' '[0-9]*' '[0-9]*' '[0-9]*' '[0-9]*)
	# shellcheck disable=SC2086 # seven line numbers
	set -- $r
	step_check "service.sh: look, word, word on the cell radio, the live list, the palette, the launcher, then the port check, one after the other ($r)" \
		test "$2" = $(($1 + 1)) -a "$3" = $(($2 + 1)) -a "$4" = $(($3 + 1)) -a "$5" = $(($4 + 1)) -a "$6" = $(($5 + 1)) -a "$7" = $(($6 + 1))
	;;
*) bad "service.sh: look, words, then the port check: lines not found ($r)" ;;
esac


# A call in the registry that Telecom does not list (it began between the
# two dumps, or Telecom missed it): unknown while it lasts and for the 5
# minutes after, never ordinary.
watch_reset
: >"$WORDS"
turn 0
FAKE_PHONE0='2 0 1 0 0 0'
run_for 70 10
expect "tell: a call in the registry that Telecom does not list: unknown" unknown "$(last_kind)"
FAKE_PHONE0=$I
run_for 10 10
end=$CELL_LOOKED
run_for 280 10
expect "tell: ... 280 s after its end: still unknown" unknown "$(last_kind)"
run_for 30 10
expect "tell: ... 5 minutes after its end: none" "$(told none 0)" "$(last_word)"
expect "tell: ... never ordinary" 0 "$(words_n calls:s:ordinary)"
step_check "tell: ... (its end was seen)" test "$end" -gt 0

# Airplane mode switched off by something else (the emergency path, an
# emergency text), the radio still off: unknown for 5 minutes, never
# ordinary.
watch_reset
: >"$WORDS"
turn 0
fake_set airplane_mode_on 1
run_for 70 10
fake_set airplane_mode_on 0
turn 2
step_check "tell: (airplane mode off by something else, seen)" said "airplane mode switched off by something else"
run_for 10 10
expect "tell: airplane mode off by something else, the radio still off: unknown" unknown "$(last_kind)"
run_for 280 10
expect "tell: ... 290 s after it: still unknown" unknown "$(last_kind)"
run_for 30 10
expect "tell: ... 5 minutes after it: none" "$(told none 0)" "$(last_word)"
expect "tell: ... never ordinary" 0 "$(words_n calls:s:ordinary)"
step_check "tell: ... (the radio stayed off)" test "$FAKE_RADIO" = 0
# The same during an emergency sign's 5 minutes: airplane mode switched off
# by something else is a call-like event, so it renews the sign.
watch_reset
: >"$WORDS"
turn 0
fake_set airplane_mode_on 1
run_for 70 10
FAKE_PHONE0='0 0 0 0 300000 0'
run_for 70 10
FAKE_PHONE0=$I
run_for 20 10
em_at=$CELL_EM_AT
run_for 200 10
fake_set airplane_mode_on 0
turn 2
off_at=$NOW
expect "tell: callback mode, then airplane mode off by something else: emergency, 5 minutes from then" \
	"$(told emergency $((off_at + 300)))" "$(last_word)"
run_for 150 10
expect "tell: ... past callback mode's 5 minutes: still emergency" "emergency 1" \
	"$(last_kind) $(test "$NOW" -gt $((em_at + 300)) && echo 1)"

# The time since boot unreadable, then readable again: unknown for the 5
# minutes from then, never ordinary.
watch_reset
: >"$WORDS"
turn 0
run_for 70 10
NOW=0
cell_step 0
cell_tell 0
cell_step 0
cell_tell 0
NOW=5000
turn 0
expect "tell: the time since boot readable again: unknown" unknown "$(last_kind)"
run_for 290 10
expect "tell: ... 290 s later: still unknown" unknown "$(last_kind)"
run_for 20 10
expect "tell: ... 5 minutes later: none" "$(told none 0)" "$(last_word)"
expect "tell: ... never ordinary" 0 "$(words_n calls:s:ordinary)"
TELL=0
FAKE_CALLS='' FAKE_HISTORY=0

# --- The module's word (MOD11): IMS registration -------------------------------------
# ims_fixture PHONE...: the phone process's dump (DebugService, PhoneFactory,
# Phone and ImsPhone as Android 16 prints them) with one phone per PHONE:
# STATE[:LAST] (STATE 0, 1, 2 or anything; LAST: WWAN, WLAN, reg (registering),
# unreg (unregistered)), "-" (no ImsPhone), "nostate", "twostates", or
# 17:STATE[:LAST] (Android 17: an emergency registration line, state 2).
ims_fixture() {
	echo 'SERVICE com.android.phone/.TelephonyDebugService 6a1 pid=1234 user=0'
	echo '  Client:'
	echo '    PhoneFactory:'
	echo '     sMadeDefaults=true'
	_if_i=0
	for _if_p in "$@"; do
		echo "      Phone: subId=$_if_i"
		echo '       isInEmergencyCall()=false'
		echo '       isInEcm()=false'
		echo '      ++++++++++++++++++++++++++++++++'
		if [ "$_if_p" != - ]; then
			echo '      ImsPhone extends:'
			echo '       isInEmergencyCall()=false'
			echo '      ++++++++++++++++++++++++++++++++'
			echo '      ImsPhone:'
			echo '        mDefaultPhone = Handler (com.android.internal.telephony.GsmCdmaPhone) {1a2b}'
			echo '        mIsPhoneInEcmState = false'
			_if_st=${_if_p#17:}
			_if_last=
			case $_if_st in *:*)
				_if_last=${_if_st#*:}
				_if_st=${_if_st%%:*}
				;;
			esac
			case $_if_st in
			nostate) ;;
			twostates) printf '        mImsMmTelRegistrationState = 2\n        mImsMmTelRegistrationState = 2\n' ;;
			*) echo "        mImsMmTelRegistrationState = $_if_st" ;;
			esac
			case $_if_p in 17:*) echo '        mImsMmTelEmergencyRegistrationState = 2' ;; esac
			echo '        mLastKnownRoamingState = 0'
			echo '       Registration Log:'
			echo '        2026-10-15T10:00:00.000 - handleImsRegistering: onImsMmTelProgressing imsRadioTech=LTE'
			case $_if_last in
			WWAN | WLAN) echo "        2026-10-15T10:00:01.000 - handleImsRegistered: onImsMmTelConnected imsTransportType=$_if_last" ;;
			reg) echo '        2026-10-15T10:00:02.000 - handleImsRegistering: onImsMmTelProgressing imsRadioTech=LTE' ;;
			unreg) echo '        2026-10-15T10:00:02.000 - handleImsUnregistered: onImsMmTelDisconnected imsRadioTech=LTE reason=0' ;;
			esac
			echo '      ++++++++++++++++++++++++++++++++'
		fi
		_if_i=$((_if_i + 1))
	done
	echo '    UiccController:'
	echo '    ++++++++++++++++++++++++++++++++'
}
ims() { ims_fixture "$@" | ims_state; }
expect "ims_state: registered over the cell network (WWAN)" cell "$(ims 2:WWAN)"
expect "ims_state: registered over Wi-Fi (WLAN: Wi-Fi calling)" wifi "$(ims 2:WLAN)"
expect "ims_state: registered, no registration line in the log" registered "$(ims 2)"
expect "ims_state: registered, the log's last line not a registration" registered "$(ims 2:reg)"
expect "ims_state: not registered (0)" none "$(ims 0:unreg)"
expect "ims_state: registering (1)" none "$(ims 1:reg)"
expect "ims_state: two phones, one registered over the cell network" cell "$(ims 0 2:WWAN)"
expect "ims_state: two phones on different bearers" registered "$(ims 2:WWAN 2:WLAN)"
expect "ims_state: one phone without IMS" none "$(ims 0 -)"
expect "ims_state: Android 17's emergency registration is not read" none "$(ims 17:0)"
expect "ims_state: Android 17, registered" cell "$(ims 17:2:WWAN)"
ims_text() { printf '%s\n' "$1" | ims_state; }
fails "ims_state: a block without the state line" ims nostate
fails "ims_state: two state lines in a block" ims twostates
fails "ims_state: a state that is not 0, 1 or 2" ims x
fails "ims_state: state 3" ims 3
fails "ims_state: no ImsPhone block" ims - -
fails "ims_state: the service not running" ims_text 'No services match: com.android.phone/com.android.phone.TelephonyDebugService'
fails "ims_state: empty input" ims_text ''

# ims_step, with a stand-in dump.
FAKE_IMS=$(ims_fixture 2:WWAN)
ims_dump() {
	echo "ims dump" >>"$STEPS"
	printf '%s\n' "$FAKE_IMS"
}
ims_at() { # NOW STARTED CELL ON_DONE RADIO CALL: ims_step in that state
	: >"$STEPS"
	S_STARTED=$2 SES_CELL=$3 CELL_ON_DONE=$4 CL_RADIO=$5 CL_CALL=$6 CL_CBM=0 CELL_LAST='' CELL_LOOKED=$1
	ims_step "$1"
}
CELL_IMS=cell CELL_IMS_AT=500 CELL_IMS_NEXT=0
ims_at 1000 1 off 1 on 0
expect "ims_step: outside Phone mode: off" "off 0" "$CELL_IMS $CELL_IMS_AT"
step_check "ims_step: outside Phone mode: no dump" steps_empty
ims_at 1000 0 phone 0 off 0
step_check "ims_step: Phone mode before Start: no dump" steps_empty
ims_at 1000 1 phone 1 on 1
step_check "ims_step: during a call: no dump" steps_empty
ims_at 1000 1 phone 0 off 0
step_check "ims_step: before the module's switch-on: no dump" steps_empty
ims_at 1000 1 phone 1 on 0
expect "ims_step: Phone mode, the radio on, nothing holding: read" "cell 1000" "$CELL_IMS $CELL_IMS_AT"
ims_at 1290 1 phone 1 on 0
step_check "ims_step: not again within 300 s" steps_empty
FAKE_IMS='No services match'
ims_at 1300 1 phone 1 on 0
expect "ims_step: an unreadable dump: unknown" "unknown 1300" "$CELL_IMS $CELL_IMS_AT"
# The word in Phone mode carries the IMS reading, told when it changes and
# every 300 s.
: >"$WORDS"
CELL_WORD='' CELL_WORD_BAD=0 CELL_TOLD_AT='' CELL_EM_AT='' CELL_UNK_AT='' CL_CALL=0 CL_CBM=0
CELL_IMS=cell CELL_IMS_AT=1300
CELL_LOOKED=1310
cell_tell 1310
expect "tell: Phone mode: the IMS reading goes with the word" "$(told none 0 cell 1300)" "$(last_word)"
CELL_LOOKED=1400
cell_tell 1400
expect "tell: Phone mode: not again before 300 s" 1 "$(words_n)"
CELL_LOOKED=1610
cell_tell 1610
expect "tell: Phone mode: again 300 s later" 2 "$(words_n)"
CELL_IMS=wifi CELL_IMS_AT=1615 CELL_LOOKED=1620
cell_tell 1620
expect "tell: Phone mode: at once when the reading changes" "$(told none 0 wifi 1615)" "$(last_word)"
CELL_IMS=off CELL_IMS_AT=0 S_STARTED=0 SES_CELL=off

# --- WEL8: the Phone-mode gate --------------------------------------------------------
# cell_gate reads the gate file (CELL_GATE_FILE, the tests' own) with the
# owner check replaced (FAKE_GATE_OWNER).
gate_of() {
	printf '%b' "$1" >"$CELL_GATE_FILE"
	cell_gate
}
rm -f "$CELL_GATE_FILE"
expect "cell_gate: no file (as installed): off" off "$(cell_gate)"
CELL_EMULATOR=0
expect "cell_gate: phone" phone "$(gate_of 'phone\n')"
expect "cell_gate: phone without a newline" phone "$(gate_of 'phone')"
expect "cell_gate: data on a phone: phone (until FW9 and CI12)" phone "$(gate_of 'data\n')"
expect "cell_gate: data on a phone with CELL_DATA_ON_PHONE=1: data" data "$(CELL_DATA_ON_PHONE=1; gate_of 'data\n')"
CELL_EMULATOR=1
expect "cell_gate: data on the emulator" data "$(gate_of 'data\n')"
expect "cell_gate: the first line only" data "$(gate_of 'data\nphone\n')"
for c in 'PHONE\n' 'Phone\n' 'phone data\n' 'phone \n' ' phone\n' '\n' '' 'phone\r\n' 'off\n' 'calls\n' \
	'\nphone\n' 'phone\tx\n' 'dat\n' 'datas\n'; do
	expect "cell_gate: only the exact words count: [$c]" off "$(gate_of "$c")"
done
printf 'phone\n' >"$CELL_GATE_FILE"
expect "cell_gate: another owner, or group or others may write: off" off "$(FAKE_GATE_OWNER=bad cell_gate)"
mv "$CELL_GATE_FILE" "$LOGDIR/gate-target"
ln -s "$LOGDIR/gate-target" "$CELL_GATE_FILE"
expect "cell_gate: a link: off" off "$(cell_gate)"
rm -f "$CELL_GATE_FILE"
mkdir "$CELL_GATE_FILE"
expect "cell_gate: a directory: off" off "$(cell_gate)"
rmdir "$CELL_GATE_FILE"
expect "cell_gate: the file is the contract's" /data/adb/antumbra-cell \
	"$(sed -n 's/^CELL_GATE_FILE=//p' "$MODULE/lib/antumbra.sh")"

# install.md's commands for the gate, as adb and su carry them out. 'adb
# shell' joins its arguments with spaces and quotes nothing (as ssh does);
# the phone's shell, as the shell user, parses that line, and a
# redirection in it runs there, before su, where /data/adb cannot be
# written. Played here: each documented line runs in this shell with a
# stand-in adb that keeps the joined line; that line runs in a shell to
# which /data/adb does not exist (the shell user cannot create or read
# anything in it); the stand-in su joins its arguments after -c, as
# Magisk's does, and runs them where /data/adb exists (root). A command
# that would fail on the phone fails here too (the control: the form the
# guide gave first).
AS=$LOGDIR/adbsim
mkdir -p "$AS/bin" "$AS/root/data/adb"
cat >"$AS/bin/adb" <<'FAKE'
#!/bin/sh
[ "$1" = shell ] || exit 2
shift
printf '%s\n' "$*" >"$AS_LINE"
FAKE
cat >"$AS/bin/su" <<'FAKE'
#!/bin/sh
[ "$1" = -c ] || exit 2
shift
echo "su -c $*" >>"$AS_SU_LOG"
exec /bin/sh -c "$(printf '%s\n' "$*" | sed "s|$AS_SHELL|$AS_ROOT|g")"
FAKE
chmod +x "$AS/bin/adb" "$AS/bin/su"
# as_phone LINE: LINE typed on the host; prints what the phone's shell
# prints (and its errors). Both run in /bin/sh: busybox's own sh would run
# its su applet rather than the stand-in.
as_phone() {
	rm -f "$AS/line"
	env AS_LINE="$AS/line" PATH="$AS/bin:$PATH" /bin/sh -c "$1" || return 1
	[ -s "$AS/line" ] || return 1
	env AS_SHELL="$AS/shell" AS_ROOT="$AS/root" AS_SU_LOG="$AS/su.log" PATH="$AS/bin:$PATH" \
		/bin/sh -c "$(sed "s|/data/adb|$AS/shell/data/adb|g" "$AS/line")" 2>&1
}
# gate_shown: the check command shows the file 0600, saying phone.
gate_shown() {
	_gs=$(as_phone "$(gate_cmd 'ls -l')")
	printf '%s\n' "$_gs" | grep -q '^-rw------- ' && printf '%s\n' "$_gs" | grep -q -x phone
}
INSTALL_MD=$MODULE/../docs/install.md
# shellcheck disable=SC2016 # Markdown's backticks, not the shell's
gate_cmds=$(sed -n -e 's/^ *\(adb shell .*antumbra-cell.*\)$/\1/p' \
	-e 's/.*`\(adb shell [^`]*antumbra-cell[^`]*\)`.*/\1/p' "$INSTALL_MD")
gate_cmd() { printf '%s\n' "$gate_cmds" | grep -F -- "$1"; }
expect "install.md: three commands for the gate (write, check, delete)" "3 1 1 1" \
	"$(printf '%s\n' "$gate_cmds" | grep -c .) $(gate_cmd '> /data/adb/antumbra-cell' | grep -c .) \
$(gate_cmd 'ls -l' | grep -c .) $(gate_cmd 'rm -f' | grep -c .)"
: >"$AS/su.log"
as_phone "$(gate_cmd '> /data/adb/antumbra-cell')" >"$AS/out" 2>&1
expect "install.md: the gate written as root, 0600, saying phone" "600 phone" \
	"$(stat -c %a "$AS/root/data/adb/antumbra-cell" 2>/dev/null) $(cat "$AS/root/data/adb/antumbra-cell" 2>/dev/null)"
expect "install.md: ... read as the gate" phone "$(CELL_GATE_FILE=$AS/root/data/adb/antumbra-cell cell_gate)"
step_check "install.md: ... the redirection ran in su" grep -q -F "su -c echo phone > " "$AS/su.log"
step_check "install.md: the check shows the file's mode and its word" gate_shown
as_phone "$(gate_cmd 'rm -f')" >/dev/null 2>&1
step_check "install.md: the gate deleted" test ! -e "$AS/root/data/adb/antumbra-cell"
# shellcheck disable=SC2016 # the guide's first form, as typed on the host
as_phone 'adb shell su -c "printf '\''phone\n'\'' > /data/adb/antumbra-cell && chmod 0600 /data/adb/antumbra-cell"' >/dev/null 2>&1
step_check "install.md control: a redirection outside su's one argument writes nothing" \
	test ! -e "$AS/root/data/adb/antumbra-cell"
expect "cell_gate: mobile data through Tor is the emulator's only, until FW9 and CI12" 0 \
	"$(sed -n 's/^CELL_DATA_ON_PHONE=//p' "$MODULE/lib/antumbra.sh")"
CELL_EMULATOR=0

# cell_effective: the lowest of the choice, the gate at Start and the gate now.
S_STARTED=0 SES_CELL=data SES_GATE=data CELL_GATE=data
expect "cell_effective: before Start: none" none "$(cell_effective)"
S_STARTED=1
for c in off phone data; do
	for g0 in off phone data; do
		for g in off phone data; do
			e=$c
			[ "$(cell_rank "$g0")" -ge "$(cell_rank "$e")" ] || e=$g0
			[ "$(cell_rank "$g")" -ge "$(cell_rank "$e")" ] || e=$g
			expect "cell_effective: choice $c, gate at Start $g0, gate now $g" "$e" \
				"$(SES_CELL=$c SES_GATE=$g0 CELL_GATE=$g cell_effective)"
		done
	done
done
expect "cell_effective: a gate raised during the session changes nothing" off \
	"$(SES_CELL=phone SES_GATE=off CELL_GATE=data cell_effective)"
expect "cell_effective: a gate lowered during the session counts at once" phone \
	"$(SES_CELL=data SES_GATE=data CELL_GATE=phone cell_effective)"
expect "cell_rank: anything else is off" 0 "$(cell_rank Phone)"
S_STARTED=0 SES_CELL=off SES_GATE=phone CELL_GATE=phone

# --- WEL8: the cell radio and mobile data per session, turn by turn ---------------------
# wel8_reset GATE CHOICE: a start with the radio off since power-on, the
# gate file saying GATE ("-": no file), the session's choice CHOICE (not
# started yet), the firewall live, nothing told to Welcome yet.
wel8_reset() {
	watch_reset
	if [ "$1" = - ]; then rm -f "$CELL_GATE_FILE"; else printf '%s\n' "$1" >"$CELL_GATE_FILE"; fi
	FAKE_GATE_OWNER=ok CELL_GATE=off CELL_GATE_SEEN='' SES_GATE=off SES_CELL=$2 S_FW_STATE=live CELL_DATA_ON=0
	CELL_OFFER='' CELL_OFFER_AT='' CELL_OFFER_SID='' CELL_OFFER_BAD=0 CELL_OFFER_BAD_AT=0 CELL_OFFER_TOLD=''
	WELCOME_SID=0123456789abcdef
}
# wel8_start: the session starts as session_read starts it (the gate in
# force latched).
wel8_start() {
	SES_GATE=$(cell_gate)
	CELL_GATE=$SES_GATE
	S_STARTED=1
}
count() { grep -c -x -F "$1" "$STEPS"; }
# before_last A B: the last step A came before the last step B.
before_last() {
	_bl_a=$(grep -n -x -F "$1" "$STEPS" | tail -n 1 | cut -d: -f1)
	_bl_b=$(grep -n -x -F "$2" "$STEPS" | tail -n 1 | cut -d: -f1)
	[ -n "$_bl_a" ] && [ -n "$_bl_b" ] && [ "$_bl_a" -lt "$_bl_b" ]
}

# 1. Calls and texts chosen, no gate (every phone as installed): the radio
# stays off, before and after Start.
wel8_reset - phone
run_for 60
wel8_start
run_for 600 10
step_check "gate off: Phone chosen: the radio never switched on" did_not "airplane disable"
step_check "gate off: Phone chosen: logged" said "this phone's Phone-mode gate: off"
step_check "gate off: not Phone mode" eval '! cell_phone_mode'
expect "gate off: ims off" "off 0" "$CELL_IMS $CELL_IMS_AT"

# 2. The gate raised during a session started without it: nothing changes
# until the next start.
printf 'phone\n' >"$CELL_GATE_FILE"
run_for 600 10
step_check "gate raised during the session: logged" said "Phone-mode gate now phone"
step_check "gate raised during the session: the radio still off" did_not "airplane disable"

# 3. Calls and texts with the gate: switched on at Start only (D12).
wel8_reset phone phone
run_for 60
step_check "gate phone: nothing before Start (D12)" did_not "airplane disable"
wel8_start
turn 2
step_check "gate phone: switched on at Start" did "airplane disable"
run_for 60 10
step_check "gate phone: Phone mode" cell_phone_mode
step_check "gate phone: mobile data never switched on" did_not "data enable"
# The gate taken away during the session, no call: off at the next look.
: >"$STEPS"
rm -f "$CELL_GATE_FILE"
run_for 20 10
step_check "gate removed during a Phone session, no call: the radio off" did "airplane enable"
step_check "gate removed: no longer Phone mode" eval '! cell_phone_mode'
step_check "gate removed: logged" said "Phone-mode gate now off"
step_check "gate removed: the session keeps it: logged" said "the Phone-mode gate went down to off; it stays so for this session"
# The gate written again in the same session: the lower gate holds until
# the next start, also when airplane mode then reads off with the radio
# off (as after a phone-process restart), where Phone mode would switch
# the radio on.
: >"$STEPS"
: >"$LOGDIR/module.log"
printf 'phone\n' >"$CELL_GATE_FILE"
run_for 30 10
step_check "gate removed, then written again: seen" said "Phone-mode gate now phone"
expect "gate removed, then written again: the session keeps off (gate, carried out, wanted)" "off off off" \
	"$SES_GATE $(cell_effective) $(cell_want)"
step_check "gate removed, then written again: not Phone mode" eval '! cell_phone_mode'
fake_set airplane_mode_on 0
fake_set cell_on 1
FAKE_RADIO=0
run_for 600 10
step_check "gate removed, then written again: the radio never switched on again" did_not "airplane disable"
expect "gate removed, then written again: no second lowering logged" 0 \
	"$(grep -c 'it stays so for this session' "$LOGDIR/module.log")"
# The same after a call: held for 5 minutes after it.
wel8_reset phone phone
run_for 40
wel8_start
run_for 60 10
FAKE_CALLS=ACTIVE FAKE_HISTORY=1 FAKE_PHONE0='2 0 1 0 0 0'
run_for 30 10
FAKE_CALLS='' FAKE_PHONE0=$I
run_for 10 10
: >"$STEPS"
rm -f "$CELL_GATE_FILE"
run_for 280 10
step_check "gate removed right after a call: held (5 minutes after the call)" did_not "airplane enable"
step_check "gate removed right after a call: ... logged" said "held: recent"
run_for 30 10
step_check "gate removed right after a call: off 5 minutes after it" did "airplane enable"

# 4. Mobile data through Tor (the emulator: the gate may say data).
CELL_EMULATOR=1
wel8_reset data data
run_for 60
step_check "data: nothing before Start" eval 'did_not "airplane disable" && did_not "data enable"'
wel8_start
turn 2
step_check "data: the radio switched on at Start" did "airplane disable"
step_check "data: mobile data not yet (the radio not read on yet)" did_not "data enable"
turn 2
step_check "data: mobile data on once the radio reads on" did "data enable"
step_check "data: ... after the switch-on" before "airplane disable" "data enable"
step_check "data: ... and after the switch-on's own mobile data off" before_last "mobile data off" "data enable"
step_check "data: logged" said "mobile data on (the session's Internet is mobile data)"
run_for 120 10
expect "data: once" 1 "$(count "data enable")"
step_check "data: Phone mode (calls and texts come with it)" cell_phone_mode
# A SIM's state changes: mobile data off for every SIM, then on again for
# the session; not held by a call.
FAKE_CALLS=ACTIVE FAKE_HISTORY=1 FAKE_PHONE0='2 0 1 0 0 0'
run_for 20 10
: >"$STEPS"
PROPS='gsm.sim.state=LOADED,ABSENT'
run_for 20 10
step_check "data: a SIM change: mobile data off, then on again (a call does not hold it)" \
	before "mobile data off" "data enable"
FAKE_CALLS='' FAKE_PHONE0=$I
# The person switches airplane mode on, then off: the radio and mobile data
# come back.
run_for 10 10
: >"$STEPS"
fake_set airplane_mode_on 1
fake_set cell_on 2
FAKE_RADIO=0
run_for 30 10
step_check "data: airplane mode on by the person: left alone" eval 'did_not "airplane disable" && did_not "data enable"'
fake_set airplane_mode_on 0
fake_set cell_on 1
fake_set enable_cellular_on_boot 1
FAKE_RADIO=1
run_for 30 10
step_check "data: airplane mode off again: mobile data off, then on again" before_last "mobile data off" "data enable"
# The gate lowered to phone: mobile data off at once, the radio stays on.
: >"$STEPS"
printf 'phone\n' >"$CELL_GATE_FILE"
turn 2
step_check "data, the gate lowered to phone: mobile data off at once" did "mobile data off"
step_check "data, the gate lowered to phone: logged" said "mobile data off (this phone's gate no longer allows it)"
run_for 400 10
step_check "data, the gate lowered to phone: the radio stays on, mobile data stays off" eval \
	'did_not "airplane enable" && did_not "data enable"'
step_check "data, the gate lowered to phone: still Phone mode" cell_phone_mode
# Written back to data in the same session: mobile data stays off until
# the next start.
: >"$STEPS"
printf 'data\n' >"$CELL_GATE_FILE"
run_for 60 10
step_check "data, the gate lowered to phone, then data again: mobile data stays off" did_not "data enable"
expect "data, the gate lowered to phone, then data again: phone carried out" "phone phone" "$SES_GATE $(cell_effective)"

# Not before the firewall is live; never while the fail-safe holds the radios.
wel8_reset data data
run_for 40
S_FW_STATE=armed
wel8_start
run_for 60 10
step_check "data: not while the firewall is not live" did_not "data enable"
S_FW_STATE=live
run_for 10 10
step_check "data: ... on once it is live" did "data enable"
wel8_reset data data
run_for 40
wel8_start
RADIOS=switched
run_for 60 10
step_check "data: never once the fail-safe switched the radios off" did_not "data enable"
RADIOS=''
CELL_EMULATOR=0

# 5. Mobile data kept off in every session that did not choose it.
wel8_reset phone phone
run_for 40
wel8_start
run_for 60 10
: >"$STEPS"
fake_set mobile_data1 1
run_for 10 10
step_check "Phone session: mobile data switched on in Settings: off again" did "mobile data off"
step_check "Phone session: ... logged" said "mobile data was switched on; off again"
fake_set mobile_data1 0
: >"$STEPS"
run_for 60 10
step_check "Phone session: nothing more once it is off" did_not "mobile data off"
wel8_reset phone off
FAKE_RADIO=1
run_for 20 10
: >"$STEPS"
fake_set mobile_data 1
run_for 10 10
step_check "before Start, the radio on by something else: mobile data off again" did "mobile data off"
fake_set mobile_data 0
wel8_reset - off
run_for 40
wel8_start
run_for 60 10
fake_set mobile_data2 1
: >"$STEPS"
run_for 120 10
step_check "Phone off, the radio read off: nothing read or written" did_not "mobile data off"
fake_set mobile_data2 0

# 6. MOD11's "ordinary" in a mobile-data session (Phone mode), and IMS.
CELL_EMULATOR=1
wel8_reset data data
TELL=1
: >"$WORDS"
run_for 40
wel8_start
run_for 60 10
FAKE_CALLS=ACTIVE FAKE_HISTORY='1:open' FAKE_PHONE0='2 0 1 0 0 0'
run_for 40 10
expect "data session: an ordinary call reads ordinary (Phone mode)" ordinary "$(last_kind)"
FAKE_CALLS='' FAKE_HISTORY=1 FAKE_PHONE0=$I
run_for 20 10
expect "data session: the call ended: ordinary" ordinary "$(last_kind)"
printf 'off\n' >"$CELL_GATE_FILE"
run_for 10 10
step_check "data session, the gate taken away: not Phone mode" eval '! cell_phone_mode'
expect "data session, the gate taken away: IMS off" "off 0" "$CELL_IMS $CELL_IMS_AT"
TELL=0
CELL_EMULATOR=0

# --- WEL8: the module's word on the cell radio (module_cell) ------------------------------
CELLS=$LOGDIR/cells
FAKE_CELL_ANSWER=$OK_ANSWER
cell_send() {
	echo "$*" >>"$CELLS"
	[ -z "$FAKE_CELL_ANSWER" ] || printf '%s\n' "$FAKE_CELL_ANSWER"
	return 0
}
cells_n() { if [ -s "$CELLS" ]; then grep -c . "$CELLS"; else echo 0; fi; }
last_cell() { tail -n 1 "$CELLS"; }
cell_args() { echo "--extra v:i:1 --extra gate:s:$1 --extra cell:s:$2 --extra radio:s:$3 --extra at:l:$4"; }
# offer_for SECONDS: turns 10 s apart, each followed by the word on the
# cell radio, as in service.sh's loop.
offer_for() {
	_of_end=$((NOW + $1))
	while [ "$NOW" -lt "$_of_end" ]; do
		turn 10
		cell_offer_tell "$NOW"
	done
}
wel8_reset phone phone
: >"$CELLS"
turn 0
cell_offer_tell "$NOW"
expect "module_cell: the first turn: the gate, nothing carried out yet, the radio as looked at" \
	"$(cell_args phone none off 1000)" "$(last_cell)"
expect "module_cell: ... the try noted for the port check" 1000 "$CELL_OFFER_TOLD"
offer_for 290
expect "module_cell: nothing more while nothing changes" 1 "$(cells_n)"
offer_for 10
expect "module_cell: again every 300 s, with the last look's time" "2 $(cell_args phone none off "$CELL_LOOKED")" \
	"$(cells_n) $(last_cell)"
WELCOME_SID=fedcba9876543210
offer_for 10
expect "module_cell: Welcome's process started again (a new session ID): told again" 3 "$(cells_n)"
printf 'data\n' >"$CELL_GATE_FILE"
offer_for 10
expect "module_cell: data on a phone is still phone: nothing new" 3 "$(cells_n)"
CELL_EMULATOR=1
offer_for 10
expect "module_cell: the gate changed: told" "$(cell_args data none off "$CELL_LOOKED")" "$(last_cell)"
CELL_EMULATOR=0
printf 'phone\n' >"$CELL_GATE_FILE"
offer_for 10
wel8_start
n=$(cells_n)
offer_for 10
expect "module_cell: at Start: what the module carries out" "phone" \
	"$(last_cell | sed -n 's/.*cell:s:\([a-z]*\) .*/\1/p')"
offer_for 20
no_at() { sed 's/ --extra at:l:[0-9]*$//'; }
expect "module_cell: the radio read on after the switch-on: told" "$(cell_args phone phone on 0 | no_at)" \
	"$(last_cell | no_at)"
step_check "module_cell: one word per change" test "$(cells_n)" -le $((n + 3))
FAKE_OWNER=0
n=$(cells_n)
rm -f "$CELL_GATE_FILE"
offer_for 400
expect "module_cell: never while Welcome is not the device owner" "$n" "$(cells_n)"
FAKE_OWNER=1
offer_for 10
expect "module_cell: ... told once it is (the gate gone: the radio off)" "$(cell_args off off off "$CELL_LOOKED")" \
	"$(last_cell)"
# Welcome refuses it (a Welcome from before WEL8: "Unknown method").
: >"$LOGDIR/module.log"
FAKE_CELL_ANSWER=''
printf 'phone\n' >"$CELL_GATE_FILE"
n=$(cells_n)
offer_for 10
expect "module_cell: Welcome refuses it: tried" $((n + 1)) "$(cells_n)"
# Again after 30 s, then after twice as long each time, up to 300 s.
k=1
for wait in 30 60 120 240 300 300; do
	offer_for $((wait - 10))
	expect "module_cell: Welcome refuses it: not again before $wait s" $((n + k)) "$(cells_n)"
	offer_for 10
	k=$((k + 1))
	expect "module_cell: Welcome refuses it: tried again after $wait s" $((n + k)) "$(cells_n)"
done
expect "module_cell: the refusal logged once" 1 "$(grep -c 'did not take the module.s word on the cell radio' "$LOGDIR/module.log")"
FAKE_CELL_ANSWER=$OK_ANSWER
offer_for 310
expect "module_cell: taken again: logged once" 1 "$(grep -c "takes the module's word on the cell radio again" "$LOGDIR/module.log")"
step_check "module_cell: the log names no word" test -z "$(grep -E 'gate:s|cell:s|radio:s|at:l' "$LOGDIR/module.log")"
# While the module reads Welcome's row without the cell column (an older
# Welcome, WELCOME_OLD), it carries out nothing above off for it: the gate
# told is off, whatever the file says; the real gate again once the row is
# read with the column.
last_gate() { last_cell | sed -n 's/.*gate:s:\([a-z]*\) .*/\1/p'; }
wel8_reset phone off
: >"$CELLS"
offer_for 10
expect "module_cell: the gate file says phone: told phone" phone "$(last_gate)"
WELCOME_OLD=1
offer_for 10
expect "module_cell: Welcome's row read without the cell column: the gate told is off" off "$(last_gate)"
offer_for 300
step_check "module_cell: ... and stays off while it is" test -z "$(grep -v -F 'gate:s:off' "$CELLS" | sed 1d)"
WELCOME_OLD=0
offer_for 10
expect "module_cell: the row read with the column again: the gate told is phone" phone "$(last_gate)"
step_check "module_cell: status.json holds nothing of it" test -z "$(sed -n '/^status_write() {$/,/^}$/p' \
	"$MODULE/lib/antumbra.sh" | grep -E 'GATE|SES_CELL|CL_RADIO|CELL_|SIM|sim')"
expect "module_cell: the method and the provider" "module_cell content://org.antumbra.welcome.state" \
	"$CELL_OFFER_METHOD $WORD_URI"

# --- WEL8: session_read and session_cell (service.sh, cut out of it) ------------------------
eval "$(sed -n '/^session_cell() {$/,/^}$/p' "$MODULE/service.sh")"
eval "$(sed -n '/^session_row() {$/,/^}$/p' "$MODULE/service.sh")"
eval "$(sed -n '/^session_read() {$/,/^}$/p' "$MODULE/service.sh")"
PRIV=$LOGDIR/priv
mkdir -p "$PRIV"
SID=0123456789abcdef0123456789abcdef
# FAKE_ROW_OUT: what 'content query' prints (output and error) for the new
# projection; FAKE_OLD_ROW: its row for the old one.
welcome_row() { printf '%s\n' "$FAKE_ROW_OUT" | welcome_row_pick; }
welcome_query() {
	echo "query $1" >>"$STEPS"
	[ -n "$FAKE_OLD_ROW" ] || return 1
	printf '%s\n' "$FAKE_OLD_ROW"
}
row_of() { echo "Row: 0 started=$1, tor_mode=$2, mac=new, session_id=$SID, cell=$3"; }
# shellcheck disable=SC2016 # a stack trace, as the tool prints it
UNKNOWN_CELL='Error while accessing provider:org.antumbra.welcome.state
java.lang.IllegalArgumentException: Unknown column: cell
	at org.antumbra.welcome.StateRow.columns(StateProvider.kt:96)
	at android.content.ContentProvider$Transport.query(ContentProvider.java:285)'
sr_reset() {
	# shellcheck disable=SC2034 # read by session_read
	S_STARTED=0 WELCOME_OLD=0 WELCOME_OLD_SID='' SES_CELL=off SES_GATE=off FAKE_OLD_ROW='' P_WELCOME='' FAKE_OWNER=1
	: >"$LOGDIR/module.log"
	: >"$STEPS"
	rm -f "$PRIV/session"
}
sr() { if session_read >/dev/null 2>&1; then echo started; else echo waiting; fi; }
expect "session_cell: off" off "$(session_cell "$(row_of 1 direct off)")"
expect "session_cell: phone" phone "$(session_cell "$(row_of 1 offline phone)")"
expect "session_cell: data" data "$(session_cell "$(row_of 1 bridges data)")"
for c in '' Phone 'phone ' calls none; do
	if session_cell "$(row_of 1 direct "$c")" >/dev/null; then bad "session_cell: took [$c]"; else ok "session_cell: refuses [$c]"; fi
done
if session_cell "$(row_of 1 offline data)" >/dev/null; then bad "session_cell: took data with offline"; else
	ok "session_cell: refuses data in an offline session"
fi
expect "welcome_row_pick: a row (after a line on standard error)" "$(row_of 0 offline off)" \
	"$(printf 'WARNING: linker: something\n%s\n' "$(row_of 0 offline off)" | welcome_row_pick)"
expect "welcome_row_pick: an older Welcome" 2 "$(printf '%s\n' "$UNKNOWN_CELL" | welcome_row_pick; echo $?)"
expect "welcome_row_pick: nothing" 1 "$(printf '' | welcome_row_pick; echo $?)"
for e in 'Error while accessing provider:org.antumbra.welcome.state' \
	'java.lang.IllegalArgumentException: Unknown column: cellular' \
	'java.lang.SecurityException: uid 2000 may not read the Antumbra session' 'No result found.'; do
	expect "welcome_row_pick: [$e]: still waiting" 1 "$(printf '%s\n' "$e" | welcome_row_pick; echo $?)"
done
sr_reset
printf 'phone\n' >"$CELL_GATE_FILE"
FAKE_ROW_OUT=$(row_of 0 offline off)
WELCOME_SID=''
expect "session_read: not started: waiting" waiting "$(sr)"
session_read >/dev/null 2>&1
expect "session_read: before Start the session ID is noted (a new Welcome process)" "$SID" "$WELCOME_SID"
FAKE_ROW_OUT=$(row_of 1 direct phone)
session_read >/dev/null 2>&1
expect "session_read: Phone with the gate: the choice and the gate latched" "1 phone phone" \
	"$S_STARTED $SES_CELL $SES_GATE"
expect "session_read: the root-only record has the cell and the gate" \
	"session_id=$SID tor_mode=direct mac=new cell=phone gate=phone" "$(tr '\n' ' ' <"$PRIV/session" | sed 's/ $//')"
step_check "session_read: logged" said "session started (tor direct, MAC new, cell radio phone, gate phone)"
sr_reset
rm -f "$CELL_GATE_FILE"
FAKE_ROW_OUT=$(row_of 1 offline phone)
session_read >/dev/null 2>&1
expect "session_read: Phone without the gate: the choice kept, the gate off" "1 phone off off" \
	"$S_STARTED $SES_CELL $SES_GATE $(cell_effective)"
step_check "session_read: ... logged" said "the session chose phone; this phone's gate allows off, so the module carries out off"
for c in Phone '' calls; do
	sr_reset
	FAKE_ROW_OUT=$(row_of 1 direct "$c")
	expect "session_read: cell [$c]: still waiting" waiting "$(sr)"
	session_read >/dev/null 2>&1
	step_check "session_read: cell [$c]: logged" said "the row has an invalid cell; still waiting"
done
sr_reset
FAKE_ROW_OUT=$(row_of 1 offline data)
expect "session_read: data in an offline session: still waiting" waiting "$(sr)"
# An older Welcome: read without the cell column; the radio stays off.
sr_reset
printf 'phone\n' >"$CELL_GATE_FILE"
FAKE_ROW_OUT=$UNKNOWN_CELL
FAKE_OLD_ROW="Row: 0 started=1, tor_mode=direct, mac=new, session_id=$SID"
session_read >/dev/null 2>&1
expect "session_read: an older Welcome: started, cell off" "1 off 1" "$S_STARTED $SES_CELL $WELCOME_OLD"
step_check "session_read: an older Welcome: logged" said "this Welcome has no cell column (an older one)"
step_check "session_read: an older Welcome: the old columns asked" did "query started:tor_mode:mac:session_id"
S_STARTED=0
session_read >/dev/null 2>&1
expect "session_read: an older Welcome: logged once" 1 "$(grep -c 'has no cell column' "$LOGDIR/module.log")"
# Before Start, the same Welcome process is read without the column; a new
# one (a new session ID: an updated Welcome perhaps) with it again.
sr_reset
FAKE_ROW_OUT=$UNKNOWN_CELL
FAKE_OLD_ROW="Row: 0 started=0, tor_mode=offline, mac=new, session_id=$SID"
session_read >/dev/null 2>&1
expect "session_read: an older Welcome before Start: latched with its session" "0 1 $SID" \
	"$S_STARTED $WELCOME_OLD $WELCOME_OLD_SID"
: >"$STEPS"
session_read >/dev/null 2>&1
step_check "session_read: the same Welcome process: still read without the column" did "query started:tor_mode:mac:session_id"
expect "session_read: the same Welcome process: still an older one, logged once" "1 1" \
	"$WELCOME_OLD $(grep -c 'has no cell column' "$LOGDIR/module.log")"
SID_OLD=$SID
SID=fedcba9876543210fedcba9876543210
FAKE_OLD_ROW="Row: 0 started=1, tor_mode=direct, mac=new, session_id=$SID"
FAKE_ROW_OUT=$(row_of 1 direct phone)
session_read >/dev/null 2>&1
expect "session_read: a new Welcome process with the column: read with it, Phone kept" "1 0 phone phone" \
	"$S_STARTED $WELCOME_OLD $SES_CELL $SES_GATE"
step_check "session_read: ... logged" said "Welcome started again (a new session); its row is read with the cell column again"
expect "session_read: ... its session ID noted" "$SID" "$WELCOME_SID"
# A new process of an older Welcome again: latched again, with its session.
sr_reset
SID=$SID_OLD
FAKE_ROW_OUT=$UNKNOWN_CELL
FAKE_OLD_ROW="Row: 0 started=0, tor_mode=offline, mac=new, session_id=$SID"
session_read >/dev/null 2>&1
SID=fedcba9876543210fedcba9876543210
FAKE_OLD_ROW="Row: 0 started=0, tor_mode=offline, mac=new, session_id=$SID"
session_read >/dev/null 2>&1
expect "session_read: a new process of an older Welcome: latched again with its session" "1 $SID" \
	"$WELCOME_OLD $WELCOME_OLD_SID"
SID=$SID_OLD
# Latched while its row without the column could not be read: the next row
# is that process's, not a new one (latched and logged once).
sr_reset
FAKE_ROW_OUT=$UNKNOWN_CELL
FAKE_OLD_ROW=''
session_read >/dev/null 2>&1
FAKE_OLD_ROW="Row: 0 started=0, tor_mode=offline, mac=new, session_id=$SID"
session_read >/dev/null 2>&1
expect "session_read: latched before its first row was read: that process's, logged once" "1 $SID 1" \
	"$WELCOME_OLD $WELCOME_OLD_SID $(grep -c 'has no cell column' "$LOGDIR/module.log")"
# The same answer from a provider while Welcome is not the device owner:
# not taken for an older Welcome.
sr_reset
FAKE_ROW_OUT=$UNKNOWN_CELL
FAKE_OLD_ROW="Row: 0 started=1, tor_mode=direct, mac=new, session_id=$SID"
FAKE_OWNER=0
expect "session_read: 'Unknown column' while Welcome is not the device owner: waiting" waiting "$(sr)"
# Not in a subshell, so that what it sets can be seen.
session_read >/dev/null 2>&1
expect "session_read: ... not taken for an older Welcome" "0 0" "$S_STARTED $WELCOME_OLD"
FAKE_OWNER=1
# A passing failure (no answer at all) is not an older Welcome.
sr_reset
FAKE_ROW_OUT=''
expect "session_read: no answer: waiting" waiting "$(sr)"
session_read >/dev/null 2>&1
expect "session_read: no answer: not an older Welcome" "0 0" "$S_STARTED $WELCOME_OLD"
step_check "session_read: no answer: the old columns not asked" did_not "query started:tor_mode:mac:session_id"
sr_reset
S_STARTED=0 SES_CELL=off SES_GATE=phone CELL_GATE=phone
printf 'phone\n' >"$CELL_GATE_FILE"

# --- MOD7: Wi-Fi calling and video calling off (ims_off, ims_off_restore) -------------
# Stand-ins on PATH: getprop and setprop over a file of NAME=VALUE lines,
# and Magisk's resetprop (in a directory of its own, left off PATH for the
# emulator, which has none), which logs its arguments. The real prop_set
# and prop_clear are used.
unset -f getprop 2>/dev/null
PB=$LOGDIR/propbin
MB=$LOGDIR/magiskbin
mkdir -p "$PB" "$MB"
PROPS_FILE=$LOGDIR/props
RESETPROP_LOG=$LOGDIR/resetprop.log
export PROPS_FILE RESETPROP_LOG
# shellcheck disable=SC2016 # the stand-in's lines, expanded when it runs
printf '%s\n' '#!/bin/sh' \
	'awk -v n="$1" '\''index($0, n "=") == 1 { v = substr($0, length(n) + 2) } END { print v }'\'' "$PROPS_FILE"' \
	>"$PB/getprop"
# shellcheck disable=SC2016 # the stand-in's lines, expanded when it runs
printf '%s\n' '#!/bin/sh' \
	'[ "${FAKE_SET_FAILS-}" = 1 ] && exit 1' \
	'awk -v n="$1" '\''index($0, n "=") != 1'\'' "$PROPS_FILE" >"$PROPS_FILE.new"' \
	'[ -n "$2" ] && printf '\''%s=%s\n'\'' "$1" "$2" >>"$PROPS_FILE.new"' \
	'mv -f "$PROPS_FILE.new" "$PROPS_FILE"' \
	>"$PB/setprop"
# shellcheck disable=SC2016 # the stand-in's lines, expanded when it runs
printf '%s\n' '#!/bin/sh' \
	'echo "$*" >>"$RESETPROP_LOG"' \
	'del=' \
	'while :; do' \
	'	case ${1-} in' \
	'	-n | -p) shift ;;' \
	'	-d | --delete) del=1; shift ;;' \
	'	*) break ;;' \
	'	esac' \
	'done' \
	'[ -n "$del" ] && exec setprop "$1" '\'\''' \
	'exec setprop "$1" "$2"' \
	>"$MB/resetprop"
chmod 0755 "$PB/getprop" "$PB/setprop" "$MB/resetprop"
OLD_PATH=$PATH
REC=$LOGDIR/ims-off.orig
props() {
	printf '%s\n' "$@" >"$PROPS_FILE"
	: >"$RESETPROP_LOG"
	rm -f "$REC"
}
pv() { "$PB/getprop" "$1"; }
oneline() { tr '\n' ' ' | sed 's/ $//'; }
rlog() { tr '\n' '|' <"$RESETPROP_LOG" | sed 's/|$//'; }
W=persist.dbg.wfc_avail_ovr
V=persist.dbg.vt_avail_ovr
L=persist.dbg.volte_avail_ovr

# On the phone, under Magisk: LineageOS's three 1s from its build.prop.
PATH=$MB:$PB:$OLD_PATH
props "$L=1" "$V=1" "$W=1" 'ro.lineage.version=23.2'
out=$(ims_off "$REC")
rc=$?
expect "ims_off (phone): sets wfc and vt" "$W $V" "$(printf '%s\n' "$out" | oneline)"
expect "ims_off (phone): succeeds" 0 "$rc"
expect "ims_off (phone): wfc 0, vt 0, volte still 1" "0 0 1" "$(pv $W) $(pv $V) $(pv $L)"
expect "ims_off (phone): with resetprop -n, in memory only" "-n $W 0|-n $V 0" "$(rlog)"
expect "ims_off (phone): the values found recorded" "$W=1 $V=1" "$(oneline <"$REC")"
if grep -q -e ' -p' -e ' -P' -e '^-p' -e '^-P' "$RESETPROP_LOG"; then
	bad "ims_off: resetprop -p or -P used (stored)"
else
	ok "ims_off: nothing stored (no resetprop -p)"
fi
if grep -q volte "$RESETPROP_LOG"; then bad "ims_off: volte_avail_ovr touched"; else ok "ims_off: volte_avail_ovr never touched"; fi
# Again in the same boot: nothing to do, the record kept.
: >"$RESETPROP_LOG"
out=$(ims_off "$REC")
expect "ims_off again: nothing set" "" "$out"
expect "ims_off again: no resetprop call" 0 "$(wc -l <"$RESETPROP_LOG" | tr -d ' ')"
# A 1 written after post-fs-data (stored values are loaded before it runs,
# so only a later write): set again, the first record kept.
"$PB/setprop" "$W" 1
out=$(ims_off "$REC")
expect "ims_off after a stored 1 came back: wfc set again" "$W" "$out"
expect "ims_off after a stored 1 came back: wfc 0" 0 "$(pv $W)"
expect "ims_off after a stored 1 came back: the first record kept" "$W=1 $V=1" "$(oneline <"$REC")"
# The per-slot forms Android reads first (NAME<slot>), where present; never
# volte's.
props "$L=1" "$V=1" "$W=1" "${W}0=1" "${V}1=1" "${L}0=1" "${L}1=1"
out=$(ims_off "$REC")
expect "ims_off: per-slot forms set too" "$W ${W}0 $V ${V}1" "$(printf '%s\n' "$out" | oneline)"
expect "ims_off: per-slot wfc0 and vt1 now 0" "0 0" "$(pv ${W}0) $(pv ${V}1)"
expect "ims_off: per-slot volte forms untouched" "1 1 1" "$(pv $L) $(pv ${L}0) $(pv ${L}1)"
expect "ims_off: per-slot forms recorded" "$W=1 ${W}0=1 $V=1 ${V}1=1" "$(oneline <"$REC")"
# A set that does not take: a failure.
props "$L=1" "$V=1" "$W=1"
FAKE_SET_FAILS=1
export FAKE_SET_FAILS
ims_off "$REC" >/dev/null
rc=$?
FAKE_SET_FAILS=
expect "ims_off: a set that does not take fails" 1 "$rc"
# Put back (uninstall.sh while Android runs).
props "$L=1" "$V=0" "$W=0"
printf '%s\n' "$W=1" "$V=1" >"$REC"
ims_off_restore "$REC"
expect "ims_off_restore: wfc and vt back to 1, volte 1" "1 1 1" "$(pv $W) $(pv $V) $(pv $L)"
expect "ims_off_restore: with resetprop -n" "-n $W 1|-n $V 1" "$(rlog)"
# None before: removed.
props "$L=1" "$V=0" "$W=0"
printf '%s\n' "$W=" "$V=" >"$REC"
ims_off_restore "$REC"
expect "ims_off_restore: a property that had no value removed" "||1" "$(pv $W)|$(pv $V)|$(pv $L)"
# Only the wfc and vt names, digits or nothing: a record line naming volte
# or another property, or with another value, is skipped.
props "$L=1" "$V=0" "$W=0" 'persist.sys.x=5'
printf '%s\n' "$L=0" "${L}0=0" 'persist.sys.x=1' "$W=1;reboot" "${W}2=1" "x$V=1" "$V" >"$REC"
ims_off_restore "$REC"
expect "ims_off_restore: forged lines skipped" "0 0 1 5" "$(pv $W) $(pv $V) $(pv $L) $(pv persist.sys.x)"
expect "ims_off_restore: no property written for them" 0 "$(wc -l <"$RESETPROP_LOG" | tr -d ' ')"
rm -f "$REC"
ims_off_restore "$REC"
expect "ims_off_restore: no record, nothing done" "0 0" "$? $(wc -l <"$RESETPROP_LOG" | tr -d ' ')"
# On the CI emulator: no resetprop (setprop from adb's root shell), and
# the image sets none of them.
PATH=$PB:$OLD_PATH
props 'ro.boot.qemu=1'
out=$(ims_off "$REC")
expect "ims_off (emulator): wfc and vt set with setprop, volte not" "$W $V|0 0|" \
	"$(printf '%s\n' "$out" | oneline)|$(pv $W) $(pv $V)|$(pv $L)"
expect "ims_off (emulator): recorded as none" "$W= $V=" "$(oneline <"$REC")"
ims_off_restore "$REC"
expect "ims_off_restore (emulator): none again" "|" "$(pv $W)|$(pv $V)"
PATH=$OLD_PATH
# service.sh's ims_guard (cut out of it): no record; nothing due, nothing
# done; a due write waits while the cell radio's watch holds (a call,
# callback mode, the 5 minutes after a call, a state not read), the hold
# logged once, and is made at the first turn after the hold ends.
eval "$(sed -n '/^ims_guard() {$/,/^}$/p' "$MODULE/service.sh")"
PATH=$MB:$PB:$OLD_PATH
# The record's place, here: ims_guard must never write it.
# shellcheck disable=SC2034 # read by ims_guard, cut out of service.sh
IMS_OFF_RECORD=$REC
guard_reset() {
	# shellcheck disable=SC2034 # read by ims_guard, cut out of service.sh
	IMS_NEXT=0 IMS_LOGGED=0 IMS_HOLD_LOGGED=0
	CL_CALL=0 CL_CBM=0 CELL_LAST=
	: >"$LOGDIR/module.log"
}
held_n() { grep -c 'Wi-Fi calling: setting 0 again waits' "$LOGDIR/module.log"; }
props "$L=1" "$V=0" "$W=0"
guard_reset
ims_guard 100
expect "ims_guard: nothing due, nothing written or logged" "0|0" "$(wc -l <"$RESETPROP_LOG" | tr -d ' ')|$(wc -l <"$LOGDIR/module.log" | tr -d ' ')"
expect "ims_guard: next look in 30 s" 130 "$IMS_NEXT"
# A 1 written during a call: not written back while the call lasts.
"$PB/setprop" "$W" 1
CL_CALL=1
ims_guard 130
ims_guard 132
expect "ims_guard: a 1 written during a call is left while the call lasts" 1 "$(pv $W)"
expect "ims_guard: the hold logged once" 1 "$(held_n)"
if grep -q 'held: call (a call is ringing' "$LOGDIR/module.log"; then ok "ims_guard: the hold's reason logged"; else bad "ims_guard: the hold's reason logged"; fi
# Callback mode, then the 5 minutes after the call, then a state not read.
CL_CALL=0 CL_CBM=1
ims_guard 140
expect "ims_guard: left in callback mode" 1 "$(pv $W)"
CL_CBM=0 CELL_LAST=140
ims_guard 300
ims_guard 439
expect "ims_guard: left in the 5 minutes after the call" 1 "$(pv $W)"
CL_CALL=unknown
ims_guard 500
expect "ims_guard: left while the call state cannot be read" 1 "$(pv $W)"
expect "ims_guard: no resetprop call during the hold" 0 "$(wc -l <"$RESETPROP_LOG" | tr -d ' ')"
expect "ims_guard: still logged once" 1 "$(held_n)"
# The hold ends: written back at that turn, with resetprop -n, no record.
CL_CALL=0
ims_guard 502
expect "ims_guard: written back once the hold ends" 0 "$(pv $W)"
expect "ims_guard: with resetprop -n" "-n $W 0" "$(rlog)"
expect "ims_guard: no record written (only post-fs-data.sh records)" no "$([ -e "$REC" ] && echo yes || echo no)"
if grep -q 'Wi-Fi calling and video calling off again (set to 0: persist.dbg.wfc_avail_ovr)' "$LOGDIR/module.log"; then
	ok "ims_guard: the write logged"
else
	bad "ims_guard: the write logged"
fi
# Without the time since boot (NOW 0) a due write waits too.
guard_reset
"$PB/setprop" "$V" 1
ims_guard 0
expect "ims_guard: no time since boot: left" 1 "$(pv $V)"
PATH=$OLD_PATH
# No module script names volte_avail_ovr outside a comment, or stores a
# property (resetprop -p or -P).
v=$(grep -n -E '^[^#]*volte_avail_ovr' "$MODULE"/*.sh "$MODULE"/lib/*.sh \
	"$MODULE/META-INF/com/google/android/update-binary" 2>/dev/null)
expect "no module script touches volte_avail_ovr" "" "$v"
v=$(grep -n -E '^[^#]*resetprop[^#]*[[:space:]]-[a-zA-Z]*[pP]' "$MODULE"/*.sh "$MODULE"/lib/*.sh 2>/dev/null)
expect "no module script stores a property (resetprop -p)" "" "$v"

# --- MOD10: the live list of apps with carrier privileges (priv_state, priv_list) -----
# reg_fixture VALUE...: 'dumpsys telephony.registry' with one phone per
# VALUE, its mCarrierPrivilegeState ("-": a phone without the line), among
# the lines that are read past (a number, a service state, a cell), and a
# local log that names another package.
reg_fixture() {
	echo 'last known state:'
	_rf_i=0
	for _rf_v in "$@"; do
		echo "  Phone Id=$_rf_i"
		printf '    %s\n' mCallState=0 'mCallIncomingNumber=+0987654321' \
			'mServiceState={mVoiceRegState=0(IN_SERVICE), mOperatorAlphaLong=TestOp, mMcc=001, mMnc=01}' \
			'mCellIdentity=CellIdentityLte:{ mCi=123456789 mPci=301 mTac=12345 mEarfcn=6300 mMcc=001 mMnc=01}'
		[ "$_rf_v" = - ] || echo "    mCarrierPrivilegeState=$_rf_v"
		echo '    mCarrierServiceState=<package=null, uid=-1>'
		_rf_i=$((_rf_i + 1))
	done
	echo '  mRadioPowerState=1'
	echo 'local logs:'
	echo '  notifyCarrierPrivilegesChanged: mCarrierPrivilegeState=<packages=[org.example.logged], uids=[10999]>'
}
# pl_of VALUE...: the list priv_list makes of reg_fixture's dump, or
# "unreadable" (priv_state refused it) or "unmapped" (priv_list did).
pl_of() {
	_po=$(reg_fixture "$@" | priv_state) || {
		echo unreadable
		return
	}
	printf '%s\n' "$_po" | priv_list || echo unmapped
}
PKG_LIST=$LOGDIR/packages.list
printf '%s\n' 'org.example.a 10123 0 /data/user/0/org.example.a default:targetSdkVersion=36 3003 0 1 1 @null' \
	'org.example.shared 10124 0 /data/user/0/org.example.shared default:targetSdkVersion=36 none 0 1 1 @null' \
	'org.example.shared2 10124 0 /data/user/0/org.example.shared2 default:targetSdkVersion=36 none 0 1 1 @null' \
	'org.example.other 10125 0 /data/user/0/org.example.other default:targetSdkVersion=36 none 0 1 1 @null' \
	'9bad 10123 0 /data/user/0/9bad default none 0 1 1 @null' >"$PKG_LIST"
for n in a a.b a.b_c.d9 org.example.App_2; do
	if priv_name_ok "$n"; then ok "priv_name_ok: $n"; else bad "priv_name_ok refuses $n"; fi
done
for n in '' 9a a. .a a..b a.9b a-b 'a b' 'a/b' '***'; do
	if priv_name_ok "$n"; then bad "priv_name_ok accepts [$n]"; else ok "priv_name_ok refuses [$n]"; fi
done
expect "priv_list: two packages, sorted" org.example.a,org.example.b \
	"$(pl_of '<packages=[org.example.b, org.example.a], uids=[10124, 10123]>')"
expect "priv_list: none" "" "$(pl_of '<packages=[], uids=[]>')"
expect "priv_list: two phones, each package once" org.example.a,org.example.b,org.example.c \
	"$(pl_of '<packages=[org.example.a, org.example.b], uids=[10123, 10124]>' '<packages=[org.example.c, org.example.b], uids=[10126, 10124]>')"
expect "priv_list: names hidden (a build that is not debuggable): each uid's packages from packages.list, another user's by its app id" \
	org.example.a,org.example.shared,org.example.shared2 "$(pl_of '<packages=[***, size=3], uids=[10123, 1010124]>')"
expect "priv_list: one phone hidden, one in clear" org.example.a,org.example.z \
	"$(pl_of '<packages=[***, size=1], uids=[10123]>' '<packages=[org.example.z], uids=[10130]>')"
mv "$PKG_LIST" "$PKG_LIST.away"
expect "priv_list: names hidden and packages.list unreadable: unmapped" unmapped \
	"$(pl_of '<packages=[***, size=1], uids=[10123]>')"
expect "priv_list: names in clear need no packages.list" org.example.a "$(pl_of '<packages=[org.example.a], uids=[10123]>')"
mv "$PKG_LIST.away" "$PKG_LIST"
for v in - '<packages=[org.example.a], uids=[10123]' '<packages=[1bad], uids=[10123]>' '<packages=[org..x], uids=[1]>' \
	'<packages=[org.example/a], uids=[10123]>' '<packages=[org.example.a], uids=[010123]>' '<packages=[org.example.a], uids=[1a]>' \
	'<packages=[***, size=x], uids=[10123]>' '<packages=[org.example.a, ], uids=[10123]>' '[org.example.a]' \
	'<packages=[org.example.a], uids=[10123, ]>'; do
	expect "priv_state: refuses $v" unreadable "$(pl_of "$v")"
done
expect "priv_state: a second phone without the line: unreadable" unreadable \
	"$(pl_of '<packages=[org.example.a], uids=[10123]>' -)"
expect "priv_state: no phone at all: unreadable" unreadable "$(printf 'last known state:\n  mRadioPowerState=1\n' | priv_state || echo unreadable)"
expect "priv_state: not the registry's dump: unreadable" unreadable "$(printf "Can't find service: telephony.registry\n" | priv_state || echo unreadable)"
expect "priv_state: two lines in one phone: unreadable" unreadable "$(reg_fixture '<packages=[], uids=[]>' |
	sed 's/^\(    mCarrierPrivilegeState=.*\)$/\1\n\1/' | priv_state || echo unreadable)"
expect "priv_state: only its own lines, nothing of the number, the cell or the local logs" \
	"p org.example.a u" "$(reg_fixture '<packages=[org.example.a], uids=[10123]>' '<packages=[***, size=1], uids=[10125]>' |
		priv_state | cut -c1-15 | sed 's/ 10125$//' | tr '\n' ' ' | sed 's/ $//; s/ u$/ u/')"
v=$(reg_fixture '<packages=[org.example.a], uids=[10123]>' | priv_state)
expect "priv_state: a package in clear" "p org.example.a" "$v"
many=$(i=0; while [ "$i" -le "$PRIV_MAX" ]; do printf 'org.example.p%s, ' "$i"; i=$((i + 1)); done)
expect "priv_list: more than PRIV_MAX packages: unmapped (unreadable)" unmapped "$(pl_of "<packages=[${many%, }], uids=[]>")"

# --- MOD10: the live list, turn by turn (priv_step, priv_tell) ---------------------------
PRIVS=$LOGDIR/privs
PRIV_DUMPS=$LOGDIR/priv-dumps
PRIV_REG=$LOGDIR/priv-reg
FAKE_REG_BROKEN=0
cell_dump() {
	echo "$1" >>"$PRIV_DUMPS"
	[ "$FAKE_REG_BROKEN" = 1 ] || cat "$PRIV_REG"
}
FAKE_PRIV_ANSWER=$OK_ANSWER
priv_send() {
	echo "$*" >>"$PRIVS"
	[ -z "$FAKE_PRIV_ANSWER" ] || printf '%s\n' "$FAKE_PRIV_ANSWER"
	return 0
}
FAKE_WELCOME_PROC=4321:100
proc_of() {
	[ "$1" = org.antumbra.welcome ] && [ "$FAKE_WELCOME_PROC" != - ] || return 1
	echo "$FAKE_WELCOME_PROC"
}
privs_n() { if [ -s "$PRIVS" ]; then grep -c . "$PRIVS"; else echo 0; fi; }
dumps_n() { if [ -s "$PRIV_DUMPS" ]; then grep -c . "$PRIV_DUMPS"; else echo 0; fi; }
last_priv() { tail -n 1 "$PRIVS"; }
priv_args() { echo "--extra v:i:1 --extra packages:s:$1 --extra at:l:$2"; }
reg_set() { reg_fixture "$@" >"$PRIV_REG"; }
priv_reset() {
	PRIV_NEXT=0 PRIV_LIST='' PRIV_READ='' PRIV_TOLD='' PRIV_WELCOME='' PRIV_BAD=0 PRIV_BAD_AT=0 PRIV_BAD_LIST=''
	PRIV_SIM='' PRIV_PKGS='' PRIV_STAT_NEXT=0 PRIV_TURN=''
	CL_CALL=0 CL_CBM=0 CELL_LAST='' CELL_SIM=LOADED
	FAKE_OWNER=1 FAKE_PRIV_ANSWER=$OK_ANSWER FAKE_WELCOME_PROC=4321:100 FAKE_REG_BROKEN=0
	: >"$PRIVS"
	: >"$PRIV_DUMPS"
	: >"$LOGDIR/module.log"
	reg_set '<packages=[], uids=[]>'
	NOW=1000
}
# pturn [SECONDS]: the clock moves on, and the step takes its turn;
# prun SECONDS: turns 5 s apart for SECONDS.
pturn() {
	NOW=$((NOW + ${1:-5}))
	priv_step "$NOW"
}
prun() {
	_pn_end=$((NOW + $1))
	while [ "$NOW" -lt "$_pn_end" ]; do pturn 5; done
}
# The host's stat in place of Android's toybox, for packages.list's time.
TB=
priv_reset
pturn 0
expect "live list: the first turn reads it" 1 "$(dumps_n)"
expect "live list: ... the registry's dump" telephony.registry "$(cat "$PRIV_DUMPS")"
expect "live list: ... the turn noted for the port check" "$NOW" "$PRIV_TURN"
expect "live list: none: nothing told (Welcome holds none at its start)" 0 "$(privs_n)"
reg_set '<packages=[org.example.a], uids=[10123]>'
prun 295
expect "live list: not read again within 300 s" 1 "$(dumps_n)"
expect "live list: ... nor told" 0 "$(privs_n)"
pturn 5
expect "live list: read again after 300 s, and told" "2 1 $(priv_args org.example.a "$NOW")" "$(dumps_n) $(privs_n) $(last_priv)"
prun 600
expect "live list: unchanged: read every 300 s, not told again" "4 1" "$(dumps_n) $(privs_n)"
FAKE_WELCOME_PROC=9999:200
prun 300
expect "live list: Welcome's process started again: told again" "2 $(priv_args org.example.a "$NOW")" "$(privs_n) $(last_priv)"
prun 300
expect "live list: ... once" 2 "$(privs_n)"
# A SIM's state changed: read 15 s later, not at once and not 300 s later.
n=$(dumps_n)
reg_set '<packages=[], uids=[]>'
CELL_SIM=ABSENT
pturn 5
pturn 5
pturn 5
expect "live list: the SIM's state changed: not read at once, nor 10 s later" "$n" "$(dumps_n)"
pturn 5
expect "live list: ... read 15 s after the change" $((n + 1)) "$(dumps_n)"
expect "live list: ... the empty list told (the apps' privileges went with the SIM)" "3 $(priv_args '' "$NOW")" \
	"$(privs_n) $(last_priv)"
FAKE_WELCOME_PROC=1111:300
prun 300
expect "live list: empty, Welcome's process new: nothing told (it holds none)" 3 "$(privs_n)"
# packages.list's time changed (an install): read within 30 + 15 s.
touch -t 202601010000 "$PKG_LIST"
priv_reset
pturn 0
prun 30
n=$(dumps_n)
reg_set '<packages=[org.example.new], uids=[10140]>'
touch -t 202602020000 "$PKG_LIST"
prun 45
expect "live list: packages.list changed (an install): read within 45 s" $((n + 1)) "$(dumps_n)"
expect "live list: ... and told" "$(priv_args org.example.new "$PRIV_TURN")" "$(last_priv)"
# During a call, emergency callback mode and the 5 minutes after: no dump,
# no Java start.
priv_reset
pturn 0
reg_set '<packages=[org.example.a], uids=[10123]>'
CL_CALL=1
prun 600
expect "live list: during a call: no dump, nothing told" "1 0" "$(dumps_n) $(privs_n)"
CL_CALL=0
CL_CBM=1
prun 300
expect "live list: in callback mode: no dump" 1 "$(dumps_n)"
CL_CBM=0
CELL_LAST=$NOW
prun 295
expect "live list: in the 5 minutes after: no dump" 1 "$(dumps_n)"
pturn 5
expect "live list: the hold over: read and told at once" "2 $(priv_args org.example.a "$NOW")" "$(dumps_n) $(last_priv)"
CL_CALL=unknown
prun 600
expect "live list: the call state unreadable: no dump" 2 "$(dumps_n)"
CL_CALL=0
# Not while Welcome is not the device owner.
priv_reset
pturn 0
reg_set '<packages=[org.example.a], uids=[10123]>'
FAKE_OWNER=0
prun 300
expect "live list: read, but not told while Welcome is not the device owner" "2 0" "$(dumps_n) $(privs_n)"
FAKE_OWNER=1
prun 300
expect "live list: ... told at the next read once it is" "1 $(priv_args org.example.a "$NOW")" "$(privs_n) $(last_priv)"
# Welcome refuses it (a Welcome from before MOD10).
priv_reset
pturn 0
reg_set '<packages=[org.example.a], uids=[10123]>'
FAKE_PRIV_ANSWER=''
prun 300
expect "live list: Welcome refuses it: tried once" 1 "$(privs_n)"
expect "live list: ... logged" 1 "$(grep -c 'did not take the module.s list of apps with carrier privileges' "$LOGDIR/module.log")"
CELL_SIM=ABSENT
prun 20
expect "live list: refused: read again (the SIM), the same list: not tried again before 300 s" 1 "$(privs_n)"
reg_set '<packages=[org.example.a, org.example.b], uids=[10123, 10124]>'
CELL_SIM=LOADED
prun 20
expect "live list: refused, then the list changed: tried at once" "2 $(priv_args org.example.a,org.example.b "$PRIV_TURN")" \
	"$(privs_n) $(last_priv)"
prun 300
expect "live list: refused: tried again after 300 s" 3 "$(privs_n)"
expect "live list: ... the refusal logged once" 1 "$(grep -c 'did not take the module.s list' "$LOGDIR/module.log")"
FAKE_PRIV_ANSWER=$OK_ANSWER
prun 300
expect "live list: taken again: logged once" "4 1" "$(privs_n) $(grep -c 'takes the module.s list of apps with carrier privileges again' "$LOGDIR/module.log")"
prun 600
expect "live list: taken: not told again" 4 "$(privs_n)"
# A dump that cannot be read changes nothing.
priv_reset
reg_set '<packages=[org.example.a], uids=[10123]>'
pturn 0
FAKE_REG_BROKEN=1
prun 600
expect "live list: the dump unreadable: the list kept, nothing more told" "org.example.a 1" "$PRIV_LIST $(privs_n)"
expect "live list: ... logged once" 1 "$(grep -c 'could not be read; Welcome keeps the one it took' "$LOGDIR/module.log")"
FAKE_REG_BROKEN=0
reg_set '<packages=[***, size=2], uids=[10123, 1010124]>'
prun 300
expect "live list: readable again: logged once" 1 "$(grep -c 'can be read again' "$LOGDIR/module.log")"
expect "live list: names hidden: the packages of its uids told" \
	"$(priv_args org.example.a,org.example.shared,org.example.shared2 "$NOW")" "$(last_priv)"
step_check "live list: the log names no package" test -z "$(grep -F 'org.example' "$LOGDIR/module.log")"
step_check "live list: status.json holds nothing of it" test -z "$(sed -n '/^status_write() {$/,/^}$/p' \
	"$MODULE/lib/antumbra.sh" | grep -E 'PRIV|packages')"
expect "live list: the method and the provider" "module_carrier content://org.antumbra.welcome.state" "$PRIV_METHOD $WORD_URI"
TB=$REAL_TB

# --- MOD9: PH3's IMS switch (ims_ipv6_switch, ims_ifaces, ims_ipv6_refresh) ----------------
IMS_IPV6_FILE=$LOGDIR/antumbra-ims-ipv6
expect "ims_ipv6_switch: no file: off" 0 "$(ims_ipv6_switch)"
printf 'on\n' >"$IMS_IPV6_FILE"
expect "ims_ipv6_switch: on" 1 "$(ims_ipv6_switch)"
printf 'on' >"$IMS_IPV6_FILE"
expect "ims_ipv6_switch: on, no newline" 1 "$(ims_ipv6_switch)"
for v in off ON 1 yes ' on' 'on ' 'on on' '' 'onn'; do
	printf '%s\n' "$v" >"$IMS_IPV6_FILE"
	expect "ims_ipv6_switch: [$v]: off" 0 "$(ims_ipv6_switch)"
done
printf 'junk\non\n' >"$IMS_IPV6_FILE"
expect "ims_ipv6_switch: 'on' on the second line only: off" 0 "$(ims_ipv6_switch)"
printf 'on\n' >"$IMS_IPV6_FILE"
FAKE_GATE_OWNER=bad
expect "ims_ipv6_switch: not root's alone: off" 0 "$(ims_ipv6_switch)"
FAKE_GATE_OWNER=ok
ln -s "$IMS_IPV6_FILE" "$LOGDIR/ims-ipv6-link"
IMS_IPV6_FILE=$LOGDIR/ims-ipv6-link
expect "ims_ipv6_switch: a link to 'on': off" 0 "$(ims_ipv6_switch)"
IMS_IPV6_FILE=$LOGDIR/ims-ipv6-dir
mkdir "$IMS_IPV6_FILE"
expect "ims_ipv6_switch: a directory: off" 0 "$(ims_ipv6_switch)"
IMS_IPV6_FILE=$LOGDIR/antumbra-ims-ipv6
step_check "uninstall.sh deletes the IMS switch" grep -q -F '/data/adb/antumbra-ims-ipv6' "$MODULE/uninstall.sh"
step_check "no module script writes the IMS switch" \
	test -z "$(grep -n -E '^[^#]*>[^#]*antumbra-ims-ipv6' "$MODULE"/*.sh "$MODULE"/lib/*.sh)"
step_check "service.sh reads the IMS switch once, at its start" \
	test "$(grep -c 'ims_ipv6_switch' "$MODULE/service.sh")" = 1
step_check "post-fs-data.sh never turns the IMS switch on" test -z "$(grep -n 'IMS_IPV6' "$MODULE/post-fs-data.sh")"

# The dump as Android 16 prints 'dumpsys connectivity networks' (one line a
# network): Wi-Fi with INTERNET; IMS without INTERNET, with a stacked link;
# EIMS; IMS with INTERNET (some carriers' Internet APN); MMS.
nai() { # ID IFACE CAPABILITIES [STACKED]
	printf '  NetworkAgentInfo{network{%s}  handle{4329%s}  ni{MOBILE[LTE] CONNECTED extra: x}  lp{{InterfaceName: %s LinkAddresses: [ ] DnsAddresses: [ ] Domains: null MTU: 1280 Routes: [ ]%s}}  nc{[ Transports: CELLULAR Capabilities: %s Specifier: <TelephonyNetworkSpecifier [mSubId = 1]> ]}  factorySerialNumber=%s}\n' \
		"$1" "$1" "$2" "${4:+ Stacked: [[ {InterfaceName: $4 LinkAddresses: [ ] MTU: 0 Routes: [ ]} ]]}" "$3" "$1"
}
IMSD=$LOGDIR/connectivity
{
	echo 'NetworkAgentInfo{network{100}  handle{432902426637}  ni{WIFI CONNECTED extra: "TestNet"}  lp{{InterfaceName: wlan0 LinkAddresses: [ ] Domains: null MTU: 0 Routes: [ ]}}  nc{[ Transports: WIFI Capabilities: NOT_METERED&INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VPN&VALIDATED SSID: "TestNet" ]}  factorySerialNumber=1}'
	echo '  Nat464Xlat:'
	echo '    mBaseIface: wlan0, mIface: null, mState: IDLE'
	nai 102 rmnet_data2 'IMS&NOT_METERED&NOT_RESTRICTED&TRUSTED&NOT_VPN&NOT_ROAMING' v4-rmnet_data2
	nai 103 rmnet_data3 'EIMS&NOT_METERED&TRUSTED'
	nai 104 rmnet_data4 'IMS&INTERNET&NOT_METERED&TRUSTED'
	nai 105 rmnet_data5 'MMS&NOT_METERED&TRUSTED'
} >"$IMSD"
expect "ims_ifaces: IMS without INTERNET (its stacked link too) and EIMS; not IMS with INTERNET, not MMS, not Wi-Fi" \
	"rmnet_data2 v4-rmnet_data2 rmnet_data3" "$(ims_ifaces <"$IMSD")"
ims_ifaces <"$IMSD" >/dev/null
expect "ims_ifaces: a dump with networks: status 0" 0 "$?"
v=$({
	nai 106 'rmnet/../x' 'IMS&TRUSTED'
	nai 107 'rmnet_data7;x' 'IMS&TRUSTED'
	nai 108 .. 'IMS&TRUSTED'
	nai 109 rmnet_data9 'IMS&TRUSTED'
} | ims_ifaces)
expect "ims_ifaces: a bad interface name dropped" rmnet_data9 "$v"
v=$({
	nai 110 lo 'IMS&TRUSTED'
	nai 111 wlan1 'IMS&TRUSTED'
	nai 112 all 'IMS&TRUSTED' default
	nai 113 rmnet_data1 'IMS&TRUSTED'
	nai 114 rmnet_data1 'EIMS&TRUSTED'
	nai 115 rmnet_data6 'IMS&TRUSTED'
	nai 116 rmnet_data6 'INTERNET&TRUSTED'
} | ims_ifaces)
expect "ims_ifaces: never lo, wlan*, all, default or an interface of a network with INTERNET; each once" rmnet_data1 "$v"
v=$({
	nai 117 rmnet_data2 'IMSX&TRUSTED'
	nai 118 rmnet_data3 'XEIMS&TRUSTED'
	printf '  NetworkAgentInfo{network{120}  lp{{InterfaceName: rmnet_data5 }}  nc{[ Transports: CELLULAR Capabilities: IMS&TRUST'
} | ims_ifaces)
expect "ims_ifaces: whole capability names only; a line cut short skipped" "" "$v"
v=$(nai 121 rmnet_data8 'IMS&TRUSTED' | sed 's/Capabilities: IMS&TRUSTED /Capabilities: IMS&TRUSTED/' | ims_ifaces)
expect "ims_ifaces: a capability list not ended by a space: skipped" "" "$v"
v=$(nai 122 rmnet_data8 'IMS&TRUSTED' | sed 's/^  NetworkAgentInfo/  x NetworkAgentInfo/' | ims_ifaces; echo "rc=$?")
expect "ims_ifaces: NetworkAgentInfo{ not at the start of the line: not a network" "rc=1" "$v"
v=$(printf '' | ims_ifaces; echo "rc=$?")
expect "ims_ifaces: an empty dump: nothing, status 1" "rc=1" "$v"
v=$(printf '%s\n' "Can't find service: connectivity" | ims_ifaces; echo "rc=$?")
expect "ims_ifaces: a failed dump: nothing, status 1" "rc=1" "$v"
v=$(nai 123 rmnet_data2 'IMS&TRUSTED' | cut -c1-200 | ims_ifaces; echo "rc=$?")
expect "ims_ifaces: the only line cut short: nothing, status 1" "rc=1" "$v"
v=$(nai 124 wlan0 'INTERNET&TRUSTED' | ims_ifaces; echo "rc=$?")
expect "ims_ifaces: no IMS network: nothing left alone, status 0" "
rc=0" "$v"

# ims_ipv6_refresh, with the dump from IMSD (status 1 while IMSD_BAD=1).
OLD_LOGDIR=$LOGDIR
LOGDIR=$LOGDIR/imslog
mkdir -p "$LOGDIR"
# conn_dump runs in a command substitution: it counts its calls in a file.
conn_dump() {
	echo x >>"$LOGDIR/conn_dump.calls"
	[ "${IMSD_BAD:-0}" = 0 ] || {
		echo "Can't find service: connectivity"
		return 1
	}
	cat "$IMSD"
}
imsd_n() { if [ -f "$LOGDIR/conn_dump.calls" ]; then grep -c . "$LOGDIR/conn_dump.calls"; else echo 0; fi; }
IMS_IPV6=0 IMS_IF='' IMS_IF_OK='' IMS_IF_AT=''
ims_ipv6_refresh 100 0 log
expect "ims_ipv6_refresh: switch off: no dump, nothing left alone" "0 - " "$(imsd_n) ${IMS_IF_OK:--} $IMS_IF"
IMS_IPV6=1
ims_ipv6_refresh 100 0 log
expect "ims_ipv6_refresh: switch on: read" "1 1 rmnet_data2 v4-rmnet_data2 rmnet_data3" "$(imsd_n) $IMS_IF_OK $IMS_IF"
ims_ipv6_refresh 101 2
rc=$?
expect "ims_ipv6_refresh: within AGE: not read again, status 1" "1 1" "$(imsd_n) $rc"
ims_ipv6_refresh 102 2
rc=$?
expect "ims_ipv6_refresh: after AGE: read again, status 0" "2 0" "$(imsd_n) $rc"
ims_ipv6_refresh 50 2
expect "ims_ipv6_refresh: a clock gone back: read again" 3 "$(imsd_n)"
ims_ipv6_refresh 60 0 log
expect "ims_ipv6_refresh: the same set: logged once" 1 "$(grep -c 'left as Android sets it on: rmnet_data2 v4-rmnet_data2 rmnet_data3$' "$LOGDIR/module.log")"
IMSD_BAD=1
ims_ipv6_refresh 70 0 log
expect "ims_ipv6_refresh: an unreadable dump: fails closed" "0 -" "$IMS_IF_OK ${IMS_IF:--}"
ims_ipv6_refresh 80 0 log
expect "ims_ipv6_refresh: unreadable: logged once" 1 "$(grep -c 'could not be read; IPv6 off on every interface' "$LOGDIR/module.log")"
IMSD_BAD=0
nai 124 wlan0 'INTERNET&TRUSTED' >"$IMSD"
ims_ipv6_refresh 90 0 log
expect "ims_ipv6_refresh: no IMS network" "1 -" "$IMS_IF_OK ${IMS_IF:--}"
expect "ims_ipv6_refresh: three changes, three lines" 3 "$(grep -c 'IMS switch (MOD9)' "$LOGDIR/module.log")"
: >"$IMSD"
ims_ipv6_refresh 95 0
expect "ims_ipv6_refresh: an empty dump: fails closed (not logged without 'log')" "0 3" \
	"$IMS_IF_OK $(grep -c 'IMS switch (MOD9)' "$LOGDIR/module.log")"

# ipv6_sweep and ipv6_pending on a stand-in for /proc/sys/net/ipv6/conf:
# every interface with IPv6 and router advertisements on (as NetworkStack
# leaves them), loopback included.
v6_reset() {
	rm -rf "$IPV6_CONF"
	for i in all default lo d0 wlan0 rmnet_data2 rmnet_data9; do
		mkdir -p "$IPV6_CONF/$i"
		echo 0 >"$IPV6_CONF/$i/disable_ipv6"
		echo 1 >"$IPV6_CONF/$i/accept_ra"
		echo 1 >"$IPV6_CONF/$i/autoconf"
	done
}
v6() { # the three values of each interface, "IFACE:DAU"
	for i in all default lo d0 wlan0 rmnet_data2 rmnet_data9; do
		printf '%s:%s%s%s ' "$i" "$(cat "$IPV6_CONF/$i/disable_ipv6")" "$(cat "$IPV6_CONF/$i/accept_ra")" \
			"$(cat "$IPV6_CONF/$i/autoconf")"
	done
}
OLD_IPV6_CONF=$IPV6_CONF
IPV6_CONF=$LOGDIR/v6conf
v6_reset
IMS_IPV6=0 IMS_IF=rmnet_data2 IMS_IF_OK=1
ipv6_sweep
expect "ipv6_sweep: switch off: every interface and all off, loopback on" \
	"all:100 default:100 lo:011 d0:100 wlan0:100 rmnet_data2:100 rmnet_data9:100 " "$(v6)"
expect "ipv6_sweep: switched-off interfaces logged (not all, not default)" 4 "$(grep -c 'ipv6: switched off again on' "$LOGDIR/module.log")"
v6_reset
IMS_IPV6=1 IMS_IF=rmnet_data2 IMS_IF_OK=1
ipv6_sweep
expect "ipv6_sweep: switch on: the IMS interface and all left alone, the others off" \
	"all:011 default:100 lo:011 d0:100 wlan0:100 rmnet_data2:011 rmnet_data9:100 " "$(v6)"
ipv6_pending
expect "ipv6_pending: nothing to switch off" 1 "$?"
echo 0 >"$IPV6_CONF/rmnet_data2/disable_ipv6"
ipv6_pending
expect "ipv6_pending: the IMS interface on: nothing" 1 "$?"
echo 0 >"$IPV6_CONF/d0/disable_ipv6"
ipv6_pending
expect "ipv6_pending: d0 switched on again: pending" 0 "$?"
v6_reset
IMS_IPV6=1 IMS_IF='' IMS_IF_OK=1
ipv6_sweep
expect "ipv6_sweep: switch on, no IMS network: all left alone, every interface off" \
	"all:011 default:100 lo:011 d0:100 wlan0:100 rmnet_data2:100 rmnet_data9:100 " "$(v6)"
v6_reset
IMS_IPV6=1 IMS_IF=rmnet_data2 IMS_IF_OK=0
ipv6_sweep
expect "ipv6_sweep: switch on, the dump unreadable: fails closed, all too" \
	"all:100 default:100 lo:011 d0:100 wlan0:100 rmnet_data2:100 rmnet_data9:100 " "$(v6)"
v6_reset
IMS_IPV6=1 IMS_IF=rmnet_data2 IMS_IF_OK=''
ipv6_sweep
expect "ipv6_sweep: switch on, not read yet: fails closed" \
	"all:100 default:100 lo:011 d0:100 wlan0:100 rmnet_data2:100 rmnet_data9:100 " "$(v6)"
IPV6_CONF=$OLD_IPV6_CONF
expect "ipv6_sweep: /proc's tree on the phone" /proc/sys/net/ipv6/conf "$IPV6_CONF"
LOGDIR=$OLD_LOGDIR
IMS_IPV6=0 IMS_IF='' IMS_IF_OK='' IMS_IF_AT=''
unset -f conn_dump nai v6_reset v6

# --- MOD10: PH3's NFLOG opt-in (nflog_group, fw) -------------------------------------------
NFLOG_FILE=$LOGDIR/antumbra-nflog
expect "nflog_group: no file: none" "" "$(nflog_group)"
for v in 29 1 65535; do
	printf '%s\n' "$v" >"$NFLOG_FILE"
	expect "nflog_group: $v" "$v" "$(nflog_group)"
done
for v in 0 65536 029 abc '' '29 30' -1 999999 '2 9'; do
	printf '%s\n' "$v" >"$NFLOG_FILE"
	expect "nflog_group: [$v]: none" "" "$(nflog_group)"
done
printf '29\n' >"$NFLOG_FILE"
FAKE_GATE_OWNER=bad
expect "nflog_group: not root's alone: none" "" "$(nflog_group)"
FAKE_GATE_OWNER=ok
ln -s "$NFLOG_FILE" "$LOGDIR/nflog-link"
NFLOG_FILE=$LOGDIR/nflog-link
expect "nflog_group: a link: none" "" "$(nflog_group)"
NFLOG_FILE=$LOGDIR/antumbra-nflog
OLD_BIN=$BIN
BIN=$LOGDIR/fwbin
mkdir -p "$BIN"
# shellcheck disable=SC2016 # the stand-in's line, expanded when it runs
printf '%s\n' '#!/bin/sh' 'echo "$1 group=${ANTUMBRA_FW_NFLOG_GROUP-unset}"' >"$BIN/antumbra-fw"
chmod +x "$BIN/antumbra-fw"
expect "fw apply: the opt-in's group" "apply group=29" "$(fw apply)"
expect "fw status: no group (only apply takes it)" "status group=" "$(fw status)"
rm -f "$NFLOG_FILE"
expect "fw apply: no opt-in: no group" "apply group=" "$(fw apply)"
BIN=$OLD_BIN
step_check "uninstall.sh deletes the opt-in" grep -q -F '/data/adb/antumbra-nflog' "$MODULE/uninstall.sh"
step_check "no module script writes the opt-in" test -z "$(grep -n -E '^[^#]*>[^#]*antumbra-nflog' "$MODULE"/*.sh "$MODULE"/lib/*.sh)"

# --- MOD10: PH3's measuring kit (tests/ph3-snapshot.sh) -------------------------------------
KIT=$HERE/ph3-snapshot.sh
KSH=${UNIT_SHELL:-sh}
# red TEXT: TEXT through the kit's redaction pass (--redact, the host's awk).
red() {
	# shellcheck disable=SC2086 # the shell, maybe "busybox sh"
	printf '%s\n' "$1" | $KSH "$KIT" --redact
}
rd() { expect "redact: $1" "$2" "$(red "$1")"; }
rd 'inet6 2001:db8:1:2::abcd/64 scope global' 'inet6 [IPv6 global /64] scope global'
rd '2A01:E0A:1::1 and 3fff::1' '[IPv6 global] and [IPv6 global]'
rd 'fe80::1%rmnet_data0/64' '[IPv6 link-local /64]'
rd 'fd00::1/8 ff02::1 ::1/128 ::/0 64:ff9b::/96 :: ::ffff:7' \
	'[IPv6 unique-local /8] [IPv6 multicast] [IPv6 loopback /128] [IPv6 any /0] [IPv6 nat64 /96] [IPv6 unspecified] [IPv6 v4-mapped]'
rd '10.1.2.3/30 100.64.1.2 198.51.100.7:443 192.0.0.4/29' \
	'[IPv4 private 10/8 /30] [IPv4 shared 100.64/10] [IPv4 global]:443 [IPv4 special 192.0.0/24 /29]'
rd '0.0.0.0/0 127.0.0.1/32 172.20.1.1 192.168.1.20/24 169.254.3.4 224.0.0.1' \
	'[IPv4 any /0] [IPv4 loopback 127/8 /32] [IPv4 private 172.16/12] [IPv4 private 192.168/16 /24] [IPv4 link-local 169.254/16] [IPv4 multicast]'
rd '::ffff:198.51.100.7' '[IPv6 v4-mapped][IPv4 global]'
rd '490154203237518' '[number]'
rd '001010123456789' '[number]'
rd 'imei=490154203237518 IMSI: 001010123456789 iccid=8900100000000000001F mImsi=001010123456789' \
	'imei=[redacted] IMSI: [redacted] iccid=[redacted] mImsi=[redacted]'
rd 'ICCID 8900100000000000001F' 'ICCID [redacted]'
# Shapes a dump may hold: numbers in groups, keys with a suffix, a value
# after a space, MCC and MNC labels, dotted MAC addresses.
rd 'mLine1Number=+1 555-123-4567 phone (555) 123-4567 imei 35-209900-176148-1' \
	'mLine1Number=[redacted] [number] phone [number] imei [redacted]'
rd 'tel 35-209900-176148-1, +44 20 7946 0958' 'tel [number], [number]'
rd 'mMccStr=310 mMncStr=260 mOperatorAlphaLongRaw=T-Op mOperatorAlphaShortRaw=TO' \
	'mMccStr=[redacted] mMncStr=[redacted] mOperatorAlphaLongRaw=[redacted] mOperatorAlphaShortRaw=[redacted]'
rd 'cid 0x1a2b3c lac 4660 gci=00101-12345-ab ecgi: 001010123456' 'cid [redacted] lac [redacted] gci=[redacted] ecgi: [redacted]'
rd 'pcscf ims.mnc260.mcc310.3gppnetwork.org' 'pcscf ims.mnc[redacted].mcc[redacted].3gppnetwork.org'
rd 'hwaddr aabb.ccdd.eeff mEid=89049032000001000000123456789012 imeisv:3569380356438091' \
	'hwaddr [mac] mEid=[redacted] imeisv:[redacted]'
rd 'mCellIdentity=CellIdentityNr:{ mNci=123456789012 mPci=1 mTac=12 }' 'mCellIdentity=[redacted]'
rd '::FFFF:CB00:7105 2001:0db8:85a3:0000:0000:8a2e:0370:7334/64 [2001:db8::1]:443' \
	'[IPv6 v4-mapped] [IPv6 global /64] [[IPv6 global]]:443'
rd ' 1234K  5678K ACCEPT 10 -1 id: -1, netId: 0 up 0 d 3 h 25 min' ' 1234K  5678K ACCEPT 10 -1 id: -1, netId: 0 up 0 d 3 h 25 min'
rd '+0987654321 0987654321 tel:+0987654321 sip:+0987654321@ims.example.org;user=phone' \
	'[number] [uri] [uri];user=phone'
rd 'mCallIncomingNumber=0987654321, line1Number: 0987654321' 'mCallIncomingNumber=[redacted], line1Number: [redacted]'
rd 'SSID: "TestNet", BSSID: 02:00:00:00:01:00' 'SSID: [redacted], BSSID: [redacted]'
rd 'ni{WIFI CONNECTED extra: "TestNet"} "Test Net"' 'ni{WIFI CONNECTED extra: [redacted]} [quoted]'
rd 'MAC 02:11:22:33:44:55 hw 02-11-22-33-44-AA addr 0A:1B:2C:3D:4E:5F' 'MAC [mac] hw [mac] addr [mac]'
rd 'CellIdentityLte:{ mCi=123456789 mPci=301 mTac=12345 } mCi=123456789 mTac=12345 mMcc=001 mMnc=01 mEarfcn=6300' \
	'[cell] mCi=[redacted] mTac=[redacted] mMcc=[redacted] mMnc=[redacted] mEarfcn=[redacted]'
rd 'mLatitude=12.345678 mLongitude=-98.765432 at 12.345678, -98.765432' \
	'mLatitude=[redacted] mLongitude=[redacted] at [decimal], -[decimal]'
rd 'mOperatorAlphaLong=TestOp, mOperatorNumeric=00101 subscriberId=001010123456789 eid=89049032' \
	'mOperatorAlphaLong=[redacted], mOperatorNumeric=[redacted] subscriberId=[redacted] eid=[redacted]'
rd '   12  1008 RETURN     all  --  lo     *       uid 10123 user 10 app 10150 netId 101 mtu 1500' \
	'   12  1008 RETURN     all  --  lo     *       uid 10123 user 10 app 10150 netId 101 mtu 1500'
rd '12345 1234K -j MARK --set-xmark 0x1000000/0x1000000 udp dpt:5060 limit: avg 20/sec burst 5' \
	'12345 1234K -j MARK --set-xmark 0x1000000/0x1000000 udp dpt:5060 limit: avg 20/sec burst 5'
rd 'network 102: IMS without INTERNET; transports CELLULAR; capabilities IMS&NOT_METERED' \
	'network 102: IMS without INTERNET; transports CELLULAR; capabilities IMS&NOT_METERED'
rd 'tcp dpts:32768:60999 multiport dports 59050:59060 phone 0: ims, IMS: cell' \
	'tcp dpts:32768:60999 multiport dports 59050:59060 phone 0: ims, IMS: cell'
# shellcheck disable=SC2086 # the shell, maybe "busybox sh"
v=$(printf 'x\n' | $KSH "$KIT" --redact --sys "$LOGDIR/no-such-dir" 2>&1; echo "rc=$?")
expect "kit: --redact with the host's awk when Android's is missing" "x rc=0" "$(printf '%s' "$v" | tr '\n' ' ')"
# Without awk there is no report: an awk that changes nothing is refused.
mkdir -p "$LOGDIR/badawk"
printf '%s\n' '#!/bin/sh' 'cat' >"$LOGDIR/badawk/awk"
chmod +x "$LOGDIR/badawk/awk"
# shellcheck disable=SC2086 # the shell, maybe "busybox sh"
v=$(printf '10.1.2.3\n' | $KSH "$KIT" --redact --sys "$LOGDIR/badawk" 2>/dev/null; echo "rc=$?")
expect "kit: an awk that does not redact: nothing printed, status 1" "rc=1" "$(printf '%s' "$v" | tr '\n' ' ')"

# The NFLOG summary from a capture as tcpdump writes it: a refusal going
# out (IPv4, uid 10100, rmnet_data1, UDP 5060 to a global address) twice,
# and an inbound IPv6 drop (no uid, from a global address).
# shellcheck disable=SC2059 # an octal escape, built on purpose
hexbin() { for _hb in "$@"; do printf "\\$(printf '%03o' "0x$_hb")"; done; }
rechdr() { hexbin 00 00 00 00 00 00 00 00 "$(printf '%02x' $(($1 % 256)))" "$(printf '%02x' $(($1 / 256)))" 00 00 \
	"$(printf '%02x' $(($1 % 256)))" "$(printf '%02x' $(($1 / 256)))" 00 00; }
NF_R1='02 00 00 1d 08 00 01 00 08 00 03 00 14 00 0a 00 61 6e 74 75 6d 62 72 61 2d 72 65 6a 65 63 74 00
08 00 05 00 00 00 00 05 08 00 0b 00 00 00 27 74 20 00 09 00 45 00 00 1c 00 00 40 00 40 11 00 00 0a 00 00 02
c6 33 64 07 13 c4 13 c4 00 08 00 00'
NF_R2='0a 00 00 1d 16 00 0a 00 61 6e 74 75 6d 62 72 61 2d 69 6e 36 2d 64 72 6f 70 00 00 00 08 00 04 00 00 00 00 05
34 00 09 00 60 00 00 00 00 08 11 40 20 01 0d b8 00 00 00 00 00 00 00 00 00 00 00 01 20 01 0d b8 00 00 00 00 00 00
00 00 00 00 00 02 13 c4 13 c4 00 08 00 00'
NFCAP=$LOGDIR/nflog.pcap
{
	# shellcheck disable=SC2086 # one byte per word
	hexbin d4 c3 b2 a1 02 00 04 00 00 00 00 00 00 00 00 00 00 01 00 00 ef 00 00 00
	rechdr 80
	# shellcheck disable=SC2086 # one byte per word
	hexbin $NF_R1
	rechdr 80
	# shellcheck disable=SC2086 # one byte per word
	hexbin $NF_R1
	rechdr 88
	# shellcheck disable=SC2086 # one byte per word
	hexbin $NF_R2
} >"$NFCAP"
expect "nflog: the capture's size" 320 "$(wc -c <"$NFCAP" | tr -d ' ')"
nfp() {
	od -An -v -tx1 | (
		# shellcheck disable=SC2034 # read by the kit
		PH3_LIB=1
		# shellcheck source=/dev/null # the kit's functions only (PH3_LIB)
		. "$KIT"
		# shellcheck disable=SC2034 # read by the kit
		PH3_AWK=$(command -v awk)
		ph3_nflog_parse "1=lo 5=rmnet_data1"
	)
}
expect "nflog: by rule, uid, interface, protocol and port, the peer's kind; the busiest first" \
	"2  antumbra-reject uid 10100 in - out rmnet_data1 udp/5060 peer IPv4 global|1  antumbra-in6-drop uid - in rmnet_data1 out - udp/5060 peer IPv6 global" \
	"$(nfp <"$NFCAP" | sed 's/^ *//' | tr '\n' '|' | sed 's/|$//')"
step_check "nflog: no address in the summary" test -z "$(nfp <"$NFCAP" | grep -E '198\.51|2001|0a 00|10\.0\.0')"
expect "nflog: nothing captured" "nothing captured" "$(nfp </dev/null | sed 's/^ *//')"
expect "nflog: not a capture" "nothing read: not a capture" "$(printf 'not a capture at all, 24 bytes long' | nfp | sed 's/^ *//')"

# The whole kit, as root reads a phone, from stand-ins: Android's tools in
# KS (each call logged), its files under KR, the module in KM. The dumps
# hold every kind of identifier the report must never show.
K=$LOGDIR/ph3
KS=$K/sys KR=$K/root KM=$K/mod
mkdir -p "$KS" "$KM/lib" "$KM/bin" "$KR/proc/net/netfilter" "$KR/proc/sys/net/netfilter/nf_log" \
	"$KR/data/adb/antumbra/state/module" "$KR/data/system"
cp "$MODULE/lib/antumbra.sh" "$KM/lib/"
cp "$MODULE/module.prop" "$KM/"
CALLS=$K/calls
# shellcheck disable=SC2016 # the stand-ins' lines, expanded when they run
{
	printf '%s\n' '#!/bin/sh' "echo \"fw \$*\" >>$CALLS" 'echo state=live; echo ipv4=applied; echo ipv6=applied' >"$KM/bin/antumbra-fw"
	printf '%s\n' '#!/bin/sh' 'exec "$@"' >"$KS/toybox"
	printf '%s\n' '#!/bin/sh' "echo \"getprop \$*\" >>$CALLS" 'case $1 in' 'ro.build.version.release) echo 16 ;;' \
		'ro.build.version.sdk) echo 36 ;;' 'ro.build.type) echo userdebug ;;' 'ro.debuggable) echo 1 ;;' \
		'ro.hardware) echo qcom ;;' 'gsm.sim.state) echo LOADED ;;' 'ro.serialno) echo SERIAL123456789 ;;' 'esac' >"$KS/getprop"
	printf '%s\n' '#!/bin/sh' "echo \"settings \$*\" >>$CALLS" '[ "$*" = "get global airplane_mode_on" ] && echo 0' >"$KS/settings"
	printf '%s\n' '#!/bin/sh' "echo \"tcpdump \$*\" >>$CALLS" "[ \"\$2\" = nflog:29 ] && cat $NFCAP" >"$KS/tcpdump"
	printf '%s\n' '#!/bin/sh' "echo \"ip \$*\" >>$CALLS" "f=$K/ip.\$5; [ -f \"\$f\" ] && cat \"\$f\"; exit 0" >"$KS/ip"
	printf '%s\n' '#!/bin/sh' "echo \"dumpsys \$*\" >>$CALLS" '[ "$1" = -t ] && shift 2' \
		"case \$* in" "telephony.registry) cat $K/registry ;;" "'connectivity networks') cat $K/connectivity ;;" \
		"netd) cat $K/netd ;;" "'activity service com.android.phone/com.android.phone.TelephonyDebugService') cat $K/phone ;;" \
		"*) echo \"Can't find service: \$1\"; exit 1 ;;" 'esac' >"$KS/dumpsys"
	printf '%s\n' '#!/bin/sh' "echo \"cmd \$*\" >>$CALLS" 'case $* in' \
		"'package list packages -s') printf 'package:%s\\n' android com.android.phone ;;" \
		"'package list packages -3 -u') printf 'package:%s\\n' org.example.simapp org.example.hidden ;;" \
		"'package list packages -3') printf 'package:%s\\n' org.example.simapp ;;" \
		"'role get-role-holders --user 0 android.app.role.DIALER') echo com.android.dialer ;;" \
		"'role get-role-holders --user 0 android.app.role.SMS') echo com.android.messaging ;;" \
		'*) exit 255 ;;' 'esac' >"$KS/cmd"
	printf '%s\n' '#!/bin/sh' "echo \"iptables \$*\" >>$CALLS" "fam=4; case \$0 in *ip6tables) fam=6 ;; esac" \
		'[ "$1" = -w ] && shift' "case \$* in" "'-t '*' -S') f=$K/ipt\$fam.\$2.S ;;" \
		"'-t '*' -L '*' -v -n') f=$K/ipt\$fam.\$2.L.\$4 ;;" "*) exit 2 ;;" 'esac' '[ -f "$f" ] && cat "$f"; exit 0' >"$KS/iptables"
}
cp "$KS/iptables" "$KS/ip6tables"
chmod +x "$KS"/* "$KM/bin/antumbra-fw"
ln -s "$(command -v awk)" "$KS/awk"
for i in lo:unknown:65536:1 wlan0:up:1500:4 rmnet_data1:up:1500:6 rmnet_data2:up:1280:7 v4-rmnet_data2:up:1260:8 rmnet_ipa0:up:9000:5; do
	n=${i%%:*} r=${i#*:}
	mkdir -p "$KR/sys/class/net/$n" "$KR/proc/sys/net/ipv6/conf/$n"
	echo "${r%%:*}" >"$KR/sys/class/net/$n/operstate"
	r=${r#*:}
	echo "${r%%:*}" >"$KR/sys/class/net/$n/mtu"
	echo "${r#*:}" >"$KR/sys/class/net/$n/ifindex"
	echo 02:11:22:33:44:55 >"$KR/sys/class/net/$n/address"
	echo 1 >"$KR/proc/sys/net/ipv6/conf/$n/disable_ipv6"
done
echo 0 >"$KR/proc/sys/net/ipv6/conf/rmnet_data2/disable_ipv6"
echo '12345.67 23456.78' >"$KR/proc/uptime"
echo NONE >"$KR/proc/sys/net/netfilter/nf_log/2"
: >"$KR/proc/net/netfilter/nfnetlink_log"
printf 'phone\n' >"$KR/data/adb/antumbra-cell"
printf '29\n' >"$KR/data/adb/antumbra-nflog"
printf 'on\n' >"$KR/data/adb/antumbra-ims-ipv6"
chmod 600 "$KR/data/adb/antumbra-cell" "$KR/data/adb/antumbra-nflog" "$KR/data/adb/antumbra-ims-ipv6"
printf 'session_id=0123456789abcdef0123456789abcdef\ntor_mode=direct\nmac=new\ncell=phone\ngate=phone\n' \
	>"$KR/data/adb/antumbra/state/module/session"
cp "$PKG_LIST" "$KR/data/system/packages.list"
printf '%s\n' '7: rmnet_data2    inet6 2001:db8:5:6::7/64 scope global dynamic noprefixroute \       valid_lft 86400sec preferred_lft 86400sec' \
	'7: rmnet_data2    inet6 fe80::1234:5678:9abc:def0/64 scope link \       valid_lft forever preferred_lft forever' >"$K/ip.rmnet_data2"
printf '%s\n' '6: rmnet_data1    inet 10.1.2.3/30 brd 10.1.2.3 scope global rmnet_data1\       valid_lft forever preferred_lft forever' \
	'6: rmnet_data1    inet6 2001:db8:1:2::abcd/64 scope global \       valid_lft forever preferred_lft forever' >"$K/ip.rmnet_data1"
printf '%s\n' '8: v4-rmnet_data2    inet 192.0.0.4/32 scope global v4-rmnet_data2\       valid_lft forever preferred_lft forever' \
	>"$K/ip.v4-rmnet_data2"
{
	echo 'last known state:'
	echo '  Phone Id=0'
	printf '    %s\n' mCallState=0 mRingingCallState=0 mForegroundCallState=0 mBackgroundCallState=0 \
		'mCallIncomingNumber=+0987654321' \
		'mServiceState={mVoiceRegState=0(IN_SERVICE), mOperatorAlphaLong=TestOp, mMcc=001, mMnc=01}' \
		'mCellIdentity=CellIdentityLte:{ mCi=123456789 mPci=301 mTac=12345 mEarfcn=6300 mMcc=001 mMnc=01}' \
		'mCellInfo=[CellInfoLte:{mRegistered=YES mCellIdentity=CellIdentityLte:{ mCi=123456789 } mLatitude=12.345678}]' \
		mECBMReason=0 mECBMDuration=0 mSCBMReason=0 mSCBMDuration=0
	printf '    %s%s%s%s\n' 'mPreciseDataConnectionStates={Pair{2 [ApnSetting] IMS, 2, 00101, ims, , , , , , -1, ims, IPV6, IPV6, true, 0}= state: CONNECTED, transport: WWAN, id: 2, netId: 102, network type: LTE, APN Setting: [ApnSetting] IMS, 2, 00101, ims, , , , , , -1, ims, IPV6, IPV6, true, 0, false, 0, 0, 0, 0, 0, gid, 001010123, false, LTE, , 0, 1, false, false, 3, 12345, false, UNEDITED, link properties: {InterfaceName: rmnet_data2 LinkAddresses: [ 2001:db8:5:6::7/64 ] DnsAddresses: [ ] PcscfAddresses: [ 2001:db8:9::1 ] Domains: null MTU: 1280 Routes: [ ::/0 -> :: rmnet_data2 mtu 0 ]}, default QoS: null, fail cause: NONE, network validation status: unsupported, ' \
		'Pair{1 [ApnSetting] Internet, 1, 00101, internet, , , , , , -1, default | supl, IPV4V6, IPV4V6, true, 0}= state: CONNECTED, transport: WWAN, id: 1, netId: 101, network type: LTE, APN Setting: [ApnSetting] Internet, 1, 00101, internet, , , , , , -1, default | supl, IPV4V6, IPV4V6, true, 0, false, 0, 0, 0, 0, 0, , , false, LTE, , 0, 1, false, false, 3, 12345, false, UNEDITED, ' \
		'link properties: {InterfaceName: rmnet_data1 LinkAddresses: [ 10.1.2.3/30,2001:db8:1:2::abcd/64 ] DnsAddresses: [ /10.0.0.53 ] Domains: null MTU: 1500 Routes: [ 0.0.0.0/0 -> 10.1.2.1 rmnet_data1 mtu 0 ]}, default QoS: null, fail cause: NONE, network validation status: unsupported, ' \
		'Pair{3 [ApnSetting] Emergency, 3, 00101, sos, , , , , , -1, emergency, IPV4V6, IPV4V6, true, 0}= state: DISCONNECTED, transport: WWAN, id: -1, netId: 0, network type: UNKNOWN, APN Setting: [ApnSetting] Emergency, 3, 00101, sos, , , , , , -1, emergency, IPV4V6, IPV4V6, true, 0, false, link properties: {LinkAddresses: [ ] DnsAddresses: [ ] Domains: null MTU: 0 Routes: [ ]}, default QoS: null, fail cause: NONE, network validation status: unsupported}'
	echo '    mCarrierPrivilegeState=<packages=[org.example.simapp], uids=[1010150, 10150]>'
	echo '    mCarrierServiceState=<package=org.example.simapp, uid=10150>'
	echo '  mPhoneCapability=null'
	echo '  mRadioPowerState=1'
	echo 'local logs:'
	echo '  notifyCallState: mCallIncomingNumber=+0987654329 imsi=001010123456789'
} >"$K/registry"
{
	echo 'NetworkAgentInfo{network{100}  handle{432902426637}  ni{WIFI CONNECTED extra: "TestNet"}  created=2026-11-06T10:00:00Z  lp{{InterfaceName: wlan0 LinkAddresses: [ fe80::1:2:3:4/64,192.168.1.20/24 ] DnsAddresses: [ /192.168.1.1 ] Domains: null MTU: 0 Routes: [ ]}}  nc{[ Transports: WIFI Capabilities: NOT_METERED&INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VPN&VALIDATED SSID: "TestNet" TransportInfo: <SSID: "TestNet", BSSID: 02:00:00:00:01:00, MAC: 02:11:22:33:44:55, IP: /192.168.1.20> ]}  factorySerialNumber=1}'
	echo '  Nat464Xlat:'
	echo '    mBaseIface: wlan0, mIface: null, mState: IDLE'
	echo 'NetworkAgentInfo{network{102}  handle{438102426637}  ni{MOBILE[LTE] CONNECTED extra: ims}  lp{{InterfaceName: rmnet_data2 LinkAddresses: [ 2001:db8:5:6::7/64 ] DnsAddresses: [ ] PcscfAddresses: [ 2001:db8:9::1 ] Domains: null MTU: 1280 Routes: [ ] Stacked: [[ {InterfaceName: v4-rmnet_data2 LinkAddresses: [ 192.0.0.4/32 ] DnsAddresses: [ ] Domains: null MTU: 0 Routes: [ ]} ]]}}  nc{[ Transports: CELLULAR Capabilities: IMS&NOT_METERED&NOT_RESTRICTED&TRUSTED&NOT_VPN&NOT_ROAMING Specifier: <TelephonyNetworkSpecifier [mSubId = 1]> ]}  factorySerialNumber=2}'
	echo 'NetworkAgentInfo{network{103}  handle{442402426637}  ni{MOBILE[LTE] CONNECTED extra: sos}  lp{{InterfaceName: rmnet_data3 LinkAddresses: [ ] Domains: null MTU: 0 Routes: [ ]}}  nc{[ Transports: CELLULAR Capabilities: EIMS&NOT_METERED&TRUSTED ]}  factorySerialNumber=3}'
} >"$K/connectivity"
printf '%s\n' 'Netd:' '  NetworkController' '    Default network: 100' '' '    Networks:' '      99 LOCAL lo' \
	'        Required permission: NONE' '      100 PHYSICAL wlan0' '      101 PHYSICAL rmnet_data1' \
	'      102 PHYSICAL rmnet_data2,v4-rmnet_data2' '        Required permission: SYSTEM' '' \
	'    Interface <-> last network map:' '      Ifindex: 7 NetId: 102' >"$K/netd"
{
	printf '%s\n' 'GsmCdmaPhone extends:' ' mImei=490154203237518' ' mMeid=A0000012345678' ' getLine1Number()=+0987654321'
	ims_fixture 2:WWAN
	printf '%s\n' 'CarrierPrivilegesTracker:' 'CarrierPrivilegesTracker - phoneId: 0' 'CarrierPrivilegesTracker - Log Begin ----' \
		'  2026-11-06T10:00:00 - Updating SIM-loaded rules: [cert: 0123456789ABCDEF0123456789ABCDEF01234567 pkg: org.example.simapp access: 0]' \
		'CarrierPrivilegesTracker - Log End ----' \
		'CarrierPrivilegesTracker - Privileged package info: {packageNames=[[hash]], uids=[10150], carrierServicePackageName=[hash], carrierServiceUid=10150}' \
		'mSimIsReadyButNotLoaded: false' 'CarrierPrivilegesTracker - Test-override rules: null' \
		'CarrierPrivilegesTracker - SIM-loaded rules: [cert: 0123456789ABCDEF0123456789ABCDEF01234567 pkg: org.example.simapp access: 0]' \
		'CarrierPrivilegesTracker - Carrier config rules: []' 'mClearUiccRulesUptimeMillis: 0'
} >"$K/phone"
printf '%s\n' '-P PREROUTING ACCEPT' '-P INPUT ACCEPT' '-P FORWARD ACCEPT' '-P OUTPUT ACCEPT' '-P POSTROUTING ACCEPT' \
	'-N ANTUMBRA_IN' '-N ANTUMBRA_POST' '-N nm_mdmprxy_mngl_pre_ex' '-A PREROUTING -j ANTUMBRA_IN' \
	'-A PREROUTING -j nm_mdmprxy_mngl_pre_ex' '-A POSTROUTING -j ANTUMBRA_POST' '-A ANTUMBRA_IN -i lo -j RETURN' \
	'-A ANTUMBRA_IN -m limit --limit 20/sec -j NFLOG --nflog-prefix antumbra-in-drop --nflog-group 29' '-A ANTUMBRA_IN -j DROP' \
	'-A ANTUMBRA_POST -o lo -j RETURN' '-A ANTUMBRA_POST -j DROP' \
	'-A nm_mdmprxy_mngl_pre_ex -d 198.51.100.7/32 -p udp -m udp --dport 4500 -j MARK --set-xmark 0x1000000/0x1000000' >"$K/ipt4.mangle.S"
printf '%s\n' 'Chain ANTUMBRA_IN (1 references)' ' pkts bytes target     prot opt in     out     source               destination' \
	'   12  1008 RETURN     all  --  lo     *       0.0.0.0/0            0.0.0.0/0' \
	'    3   180 NFLOG      all  --  *      *       0.0.0.0/0            0.0.0.0/0            limit: avg 20/sec burst 5 nflog-prefix  antumbra-in-drop nflog-group 29' \
	'    3   180 DROP       all  --  *      *       0.0.0.0/0            0.0.0.0/0' >"$K/ipt4.mangle.L.ANTUMBRA_IN"
printf '%s\n' 'Chain nm_mdmprxy_mngl_pre_ex (1 references)' ' pkts bytes target     prot opt in     out     source               destination' \
	'    0     0 MARK       udp  --  *      *       0.0.0.0/0            198.51.100.7         udp dpt:4500 MARK or 0x1000000' \
	>"$K/ipt4.mangle.L.nm_mdmprxy_mngl_pre_ex"
printf '%s\n' '-P INPUT ACCEPT' '-P FORWARD DROP' '-P OUTPUT ACCEPT' '-N ANTUMBRA_OUT' '-N ANTUMBRA_DOH' '-N ANTUMBRA_REJECT' \
	'-A OUTPUT -j ANTUMBRA_OUT' '-A OUTPUT -j fw_OUTPUT' '-A ANTUMBRA_DOH -m conntrack --ctorigdst 203.0.113.9 -j ANTUMBRA_REJECT' \
	'-A ANTUMBRA_REJECT -m limit --limit 20/sec -j NFLOG --nflog-prefix antumbra-reject --nflog-group 29' \
	'-A ANTUMBRA_REJECT -j REJECT --reject-with icmp-port-unreachable' >"$K/ipt4.filter.S"
printf '%s\n' 'Chain ANTUMBRA_DOH (1 references)' ' pkts bytes target     prot opt in     out     source               destination' \
	'    1    60 ANTUMBRA_REJECT  all  --  *      *       0.0.0.0/0            0.0.0.0/0            ctorigdst 203.0.113.9' \
	>"$K/ipt4.filter.L.ANTUMBRA_DOH"
printf '%s\n' '-P INPUT ACCEPT' '-P FORWARD DROP' '-P OUTPUT ACCEPT' '-N ANTUMBRA_OUT' '-A OUTPUT -j ANTUMBRA_OUT' \
	'-A ANTUMBRA_OUT -d 2001:db8:ffff::1/128 -j REJECT' >"$K/ipt6.filter.S"
printf '%s\n' 'Chain ANTUMBRA_OUT (1 references)' ' pkts bytes target     prot opt in     out     source               destination' \
	'    7   560 REJECT     all      *      *       ::/0                 2001:db8:ffff::1     reject-with icmp6-port-unreachable' \
	>"$K/ipt6.filter.L.ANTUMBRA_OUT"
# kit [ARGS...]: the kit run over the stand-ins; the report in $K/report, the status in KIT_RC.
# The root-only files under KR belong to whoever runs the tests (CI runs
# them as an ordinary user): --owner names that uid for the kit's owner
# check (the tests' seam; on the phone the check is root's, below).
KOWN=$(id -u)
kit() {
	# shellcheck disable=SC2086 # the shell, maybe "busybox sh"
	$KSH "$KIT" --sys "$KS" --root "$KR" --moddir "$KM" --owner "$KOWN" "$@" >"$K/report" 2>"$K/kit.err"
	KIT_RC=$?
}
# kit_as_phone: the kit without --owner, as on the phone: the files must
# be root's.
kit_as_phone() {
	# shellcheck disable=SC2086 # the shell, maybe "busybox sh"
	$KSH "$KIT" --sys "$KS" --root "$KR" --moddir "$KM" >"$K/report" 2>"$K/kit.err"
	KIT_RC=$?
}
has() { grep -q -x -F -- "$1" "$K/report"; }
touch "$K/before"
sleep 1
kit
expect "kit: status 0, nothing on standard error" "0 " "$KIT_RC $(cat "$K/kit.err")"
expect "kit: every section" 9 "$(grep -c '^## ' "$K/report")"
step_check "kit: the report's end" has '# end of report'
step_check "kit: the phone" has 'android 16 (sdk 36), build type userdebug, debuggable 1, emulator no'
step_check "kit: the firewall's state" has "module $(sed -n 's/^version=//p' "$MODULE/module.prop"), firewall live"
step_check "kit: the session's choices" has 'Phone-mode gate now: phone; the session: tor_mode=direct cell=phone gate=phone '
step_check "kit: the NFLOG opt-in" has "PH3's NFLOG opt-in (/data/adb/antumbra-nflog): group 29"
step_check "kit: the IMS switch" has "PH3's IMS switch (/data/adb/antumbra-ims-ipv6): on (service.sh reads it at its start)"
step_check "kit: the interfaces the IMS switch leaves alone (the library's reading)" \
	has "the IMS switch would leave IPv6 alone on: rmnet_data2 v4-rmnet_data2 rmnet_data3"
# The owner check holds: files of another owner, or that the group or
# others may write, are refused; without --owner they must be root's.
[ "$KOWN" = 0 ] && KOTHER=1 || KOTHER=0
kit --owner "$KOTHER"
step_check "kit: a gate and an opt-in of another owner refused" eval "has 'PH3'\''s NFLOG opt-in (/data/adb/antumbra-nflog): none' &&
	grep -q -F 'IMS switch (/data/adb/antumbra-ims-ipv6): off ' \"\$K/report\" &&
	grep -q '^Phone-mode gate now: off; ' \"\$K/report\""
chmod 620 "$KR/data/adb/antumbra-nflog" "$KR/data/adb/antumbra-ims-ipv6"
chmod 602 "$KR/data/adb/antumbra-cell"
kit
step_check "kit: a gate and an opt-in the group or others may write refused" eval "has 'PH3'\''s NFLOG opt-in (/data/adb/antumbra-nflog): none' &&
	grep -q -F 'IMS switch (/data/adb/antumbra-ims-ipv6): off ' \"\$K/report\" &&
	grep -q '^Phone-mode gate now: off; ' \"\$K/report\""
chmod 600 "$KR/data/adb/antumbra-cell" "$KR/data/adb/antumbra-nflog" "$KR/data/adb/antumbra-ims-ipv6"
kit_as_phone
if [ "$KOWN" = 0 ]; then
	step_check "kit as on the phone (run as root): root's files taken" has "PH3's NFLOG opt-in (/data/adb/antumbra-nflog): group 29"
else
	step_check "kit as on the phone (run as uid $KOWN, not root): the files refused, not being root's" \
		has "PH3's NFLOG opt-in (/data/adb/antumbra-nflog): none"
fi
kit
step_check "kit: the time since boot, in large units" has 'up 0 d 3 h 25 min'
step_check "kit: the registry's reading" has 'telephony registry: radio on, a call none, callback mode off'
step_check "kit: a counter line" has '    3   180 NFLOG      all  --  *      *       [IPv4 any /0]            [IPv4 any /0]            limit: avg 20/sec burst 5 nflog-prefix  antumbra-in-drop nflog-group 29'
step_check "kit: IPv6 counters" has '### IPv6 filter ANTUMBRA_OUT'
step_check "kit: ... a global IPv6 address by its kind" has '    7   560 REJECT     all      *      *       [IPv6 any /0]                 [IPv6 global]     reject-with icmp6-port-unreachable'
step_check "kit: NFLOG's group from the rules" has 'NFLOG rules loaded, group 29'
step_check "kit: not listened without --listen" has 'not listened (--listen SECONDS listens)'
step_check "kit: every rmnet interface" eval "has 'rmnet_data1: up, mtu 1500, IPv6 disabled 1, netd network 101 (PHYSICAL) ' &&
	has 'rmnet_data2: up, mtu 1280, IPv6 disabled 0, netd network 102 (PHYSICAL) ' &&
	has 'v4-rmnet_data2: up, mtu 1260, IPv6 disabled 1, netd network 102 (PHYSICAL) ' &&
	has 'rmnet_ipa0: up, mtu 9000, IPv6 disabled 1, netd network none'"
step_check "kit: their addresses by kind and prefix length" eval "has '  inet6 [IPv6 global /64] scope global' &&
	has '  inet6 [IPv6 link-local /64] scope link' && has '  inet [IPv4 private 10/8 /30] scope global' &&
	has '  inet [IPv4 special 192.0.0/24 /32] scope global'"
step_check "kit: netd's networks" has "netd's networks: 99 LOCAL lo; 100 PHYSICAL wlan0; 101 PHYSICAL rmnet_data1; 102 PHYSICAL rmnet_data2,v4-rmnet_data2"
step_check "kit: the IMS network and its interfaces" has 'network 102: IMS without INTERNET; transports CELLULAR; interfaces rmnet_data2,v4-rmnet_data2; capabilities IMS&NOT_METERED&NOT_RESTRICTED&TRUSTED&NOT_VPN&NOT_ROAMING'
step_check "kit: the EIMS network" has 'network 103: EIMS without INTERNET; transports CELLULAR; interfaces rmnet_data3; capabilities EIMS&NOT_METERED&TRUSTED'
step_check "kit: Wi-Fi, with nothing of its name or addresses" has 'network 100: with INTERNET; transports WIFI; interfaces wlan0; capabilities NOT_METERED&INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VPN&VALIDATED'
step_check "kit: the IMS registration (MOD11's parser)" grep -q '^IMS: cell ' "$K/report"
step_check "kit: the IMS APN: asked IPv6, given IPv6 only" has 'phone 0: ims, CONNECTED, WWAN, LTE, netId 102: asked IPV6 (roaming IPV6), given IPv6 only; interface rmnet_data2; addresses [IPv6 global /64]'
step_check "kit: the Internet APN: asked IPv4v6, given both" has 'phone 0: default+supl, CONNECTED, WWAN, LTE, netId 101: asked IPV4V6 (roaming IPV4V6), given IPv4 and IPv6; interface rmnet_data1; addresses [IPv4 private 10/8 /30],[IPv6 global /64]'
step_check "kit: the emergency APN, not connected" has 'phone 0: emergency, DISCONNECTED, WWAN, UNKNOWN, netId 0: asked IPV4V6 (roaming IPV4V6), given no address; interface none; addresses none'
KINDS='1 package (system 0; Welcome or the default phone or SMS app 0; installed by the person and hidden 0; installed, not hidden 1; unknown 0)'
step_check "kit: the apps with carrier privileges by kind, uids by user and app id" has "phone 0: $KINDS, uids [user 10 app 10150, 10150]"
step_check "kit: the carrier service by kind" has 'phone 0, carrier service: installed, not hidden, uid 10150'
step_check "kit: the module's live list by kind" has "the module's live list for Welcome: $KINDS"
step_check "kit: the package and role lists read, nothing else asked of cmd" test -z "$(grep '^cmd' "$CALLS" | grep -v -x -E \
	'cmd (package list packages (-s|-3|-3 -u)|role get-role-holders --user 0 android\.app\.role\.(DIALER|SMS))')"
step_check "kit: the rules by source" has 'phone 0, rules by source: the SIM (and an eSIM profile) 1, the carrier configuration 0, test overrides none; SIM ready but not loaded: false'
step_check "kit: nm_mdmprxy's rules" has '-A nm_mdmprxy_mngl_pre_ex -d [IPv4 global /32] -p udp -m udp --dport 4500 -j MARK --set-xmark 0x1000000/0x1000000'
step_check "kit: ... their counters" has '### IPv4 mangle nm_mdmprxy_mngl_pre_ex (counters)'
step_check "kit: the order of the jumps (FW7)" eval "has 'IPv4 mangle PREROUTING (policy ACCEPT): ANTUMBRA_IN nm_mdmprxy_mngl_pre_ex ' &&
	has 'IPv4 filter FORWARD (policy DROP): no rule' && has 'IPv4 filter OUTPUT (policy ACCEPT): ANTUMBRA_OUT fw_OUTPUT '"
# Nothing that identifies the phone, the SIM, the line, a network or a place.
leaks=
for v in 490154203237518 A0000012345678 001010123 8900100000000 0987654321 0987654329 TestNet TestOp 02:00:00 02:11:22 \
	2001:db8 fe80: fd00 10.1.2.3 10.0.0.53 192.168.1 198.51.100 203.0.113 192.0.0.4 123456789 12.345678 98.765 \
	SERIAL123456789 0123456789ABCDEF 0123456789abcdef org.example 432902426637 mSubId; do
	grep -q -i -F -- "$v" "$K/report" && leaks="$leaks $v"
done
expect "kit: no identifier, address, name or place in the report, and no package name" "" "$leaks"
step_check "kit: no package name by default, not even the probe's" test -z "$(grep -E 'org\.example|com\.android|PRIVATE|NOT FOR SHARING' "$K/report")"
step_check "kit: read only: iptables only -S and -L" test -z "$(grep '^iptables' "$CALLS" | grep -v -E '^iptables -w -t (raw|mangle|nat|filter) (-S|-L [A-Za-z0-9_]+ -v -n)$')"
step_check "kit: read only: settings only read" test -z "$(grep '^settings' "$CALLS" | grep -v '^settings get global ')"
step_check "kit: read only: the firewall only asked its state" test "$(grep '^fw' "$CALLS" | sort -u)" = 'fw status'
step_check "kit: read only: dumpsys asked for the four dumps only" test -z "$(grep '^dumpsys' "$CALLS" | grep -v -E \
	'^dumpsys -t 10 (telephony.registry|connectivity networks|netd|activity service com.android.phone/com.android.phone.TelephonyDebugService)$')"
step_check "kit: read only: no tcpdump without --listen" test -z "$(grep '^tcpdump' "$CALLS")"
step_check "kit: read only: nothing under the root written" test -z "$(find "$KR" -newer "$K/before")"
step_check "kit: no property asked that names the phone" test -z "$(grep '^getprop' "$CALLS" | grep -v -E \
	'^getprop (ro\.build\.version\.(release|sdk)|ro\.build\.type|ro\.debuggable|ro\.boot\.qemu|ro\.kernel\.qemu|ro\.hardware|gsm\.sim\.state)$')"
step_check "kit: the lines of the kit's source call no writer" test -z "$(grep -n -E \
	'^[^#]*(settings put|setprop|resetprop|cmd phone|iptables[^|]* -[ADIFZXNP] |content call|svc |am broadcast)' "$KIT")"
step_check "kit: the phone process read with no call" has "the phone process's dump: read"
# Calls first: the phone process is not dumped during a call (unless
# --during-call), in callback mode or when the call state cannot be read.
cp "$K/registry" "$K/registry.idle"
nophone() { test -z "$(grep 'TelephonyDebugService' "$CALLS")"; }
sed 's/^    mCallState=0$/    mCallState=2/' "$K/registry.idle" >"$K/registry"
: >"$CALLS"
kit
step_check "kit in a call: status 0, every section" test "$KIT_RC $(grep -c '^## ' "$K/report")" = "0 9"
step_check "kit in a call: the phone process not dumped" nophone
step_check "kit in a call: ... and why" eval "has \"the phone process's dump: skipped (a call is on; --during-call reads it during PH3's ordinary call, never an emergency call)\" &&
	grep -q -F 'IMS: skipped (a call is on' \"\$K/report\" && grep -q -F 'rules by source: skipped (a call is on' \"\$K/report\""
: >"$CALLS"
kit --during-call
step_check "kit in a call with --during-call: the phone process dumped" eval '! nophone && has "the phone process'"'"'s dump: read"'
sed 's/^    mECBMDuration=0$/    mECBMDuration=300000/' "$K/registry.idle" >"$K/registry"
for a in '' --during-call; do
	: >"$CALLS"
	kit $a
	step_check "kit in callback mode ${a:-without options}: the phone process not dumped" nophone
	step_check "kit in callback mode ${a:-without options}: ... and why" has "the phone process's dump: skipped (emergency callback mode is on)"
done
grep -v '^    mSCBMDuration=' "$K/registry.idle" >"$K/registry"
for a in '' --during-call; do
	: >"$CALLS"
	kit $a
	step_check "kit, the call state unreadable ${a:-without options}: the phone process not dumped" nophone
	step_check "kit, the call state unreadable ${a:-without options}: ... and why" has "the phone process's dump: skipped (the call state could not be read)"
done
cp "$K/registry.idle" "$K/registry"
# --private-names: the names in a last section, marked as not for sharing.
kit --private-names
step_check "kit --private-names: a tenth section, last, not for sharing" eval "test \"\$(grep -c '^## ' \"\$K/report\")\" = 10 &&
	grep '^## ' \"\$K/report\" | tail -n 1 | grep -q '^## PRIVATE: .*NOT FOR SHARING' && grep -q '^# NOT FOR SHARING' \"\$K/report\""
step_check "kit --private-names: the names" eval "has 'phone 0: packages [org.example.simapp], uids [user 10 app 10150, 10150]' &&
	has 'phone 0, carrier service: org.example.simapp, uid 10150' && has \"the module's live list for Welcome: org.example.simapp\""
step_check "kit --private-names: still redacted" test -z "$(grep -E '490154203237518|0987654321|2001:db8' "$K/report")"
# --listen: only when Android's default IPv4 logger is already nfnetlink_log.
: >"$CALLS"
kit --listen 3
step_check "kit --listen: Android's default logger not nfnetlink_log: not listened, and why" \
	grep -q -F 'not listened: tcpdump would make nfnetlink_log Android' "$K/report"
step_check "kit --listen: ... no tcpdump" test -z "$(grep '^tcpdump' "$CALLS")"
echo nfnetlink_log >"$KR/proc/sys/net/netfilter/nf_log/2"
printf '   29 4294963 0 2 65535 100 1\n' >"$KR/proc/net/netfilter/nfnetlink_log"
kit --listen 3
step_check "kit --listen: the group has a listener already: not listened" has 'not listened: group 29 already has a listener'
: >"$KR/proc/net/netfilter/nfnetlink_log"
: >"$CALLS"
kit --listen 3
step_check "kit --listen: tcpdump on the group, to a pipe" test "$(grep '^tcpdump' "$CALLS")" = 'tcpdump -i nflog:29 -s 256 -U -w -'
step_check "kit --listen: the summary" eval "has '       2  antumbra-reject uid 10100 in - out rmnet_ipa0 udp/5060 peer IPv4 global' &&
	has '       1  antumbra-in6-drop uid - in rmnet_ipa0 out - udp/5060 peer IPv6 global'"
echo NONE >"$KR/proc/sys/net/netfilter/nf_log/2"
for a in 601 -1 x 07; do
	kit --listen "$a"
	expect "kit: --listen $a refused" "64 0" "$KIT_RC $(wc -c <"$K/report" | tr -d ' ')"
done
# --owner is the tests' alone: never without --root.
# shellcheck disable=SC2086 # the shell, maybe "busybox sh"
v=$($KSH "$KIT" --sys "$KS" --moddir "$KM" --owner "$KOWN" 2>&1 >/dev/null; echo "rc=$?")
expect "kit: --owner without --root refused" "ph3-snapshot: --owner only with --root (the tests) rc=64" "$(printf '%s' "$v" | tr '\n' ' ')"
for a in x -1 01; do
	kit --owner "$a"
	expect "kit: --owner $a refused" "64 0" "$KIT_RC $(wc -c <"$K/report" | tr -d ' ')"
done
# The kit as root reads it, with busybox's awk (Android's is BWK awk; the
# CI emulator runs that one).
if command -v busybox >/dev/null 2>&1; then
	kit
	cp "$K/report" "$K/report.host"
	rm -f "$KS/awk"
	ln -s "$(command -v busybox)" "$KS/awk"
	kit
	expect "kit: busybox's awk gives the same report" "" "$(diff "$K/report.host" "$K/report")"
fi

# --- customize.sh's API gate (CI16): Android 16 anywhere it installs,
# Android 17 only on the emulator ----------------------------------------------
eval "$(sed -n '/^antumbra_api_gate() {$/,/^}$/p' "$HERE/../customize.sh")"
expect "api gate: Android 16 on the phone" ok "$(antumbra_api_gate 36 0)"
expect "api gate: Android 16 on the emulator" ok "$(antumbra_api_gate 36 1)"
expect "api gate: Android 17 on the emulator" ok "$(antumbra_api_gate 37 1)"
expect "api gate: Android 17 (LineageOS 24.0) on the phone" ok "$(antumbra_api_gate 37 0)"
expect "api gate: Android 15 refused" no "$(antumbra_api_gate 35 1)"
expect "api gate: Android 18 refused, even on the emulator" no "$(antumbra_api_gate 38 1)"
expect "api gate: an empty level refused" no "$(antumbra_api_gate '' 1)"
expect "api gate: an odd emulator flag changes nothing" ok "$(antumbra_api_gate 37 yes)"
expect "api gate: Android 17 written as 37.0 refused" no "$(antumbra_api_gate 37.0 0)"

# --- UI2: the look (look_json, look_want, look_step) ---------------------------------
LJ='{"android.theme.customization.system_palette":"4D2C9E","android.theme.customization.accent_color":"4D2C9E","android.theme.customization.theme_style":"TONAL_SPOT","android.theme.customization.color_source":"preset"}'
expect "look: the JSON written" "$LJ" "$(look_json)"
expect "look: the key" theme_customization_overlay_packages "$LOOK_KEY"
# The seed is Welcome's SEED (0xFFRRGGBB in ui/Theme.kt), where the tree has it.
THEME_KT=$MODULE/../welcome/app/src/main/java/org/antumbra/welcome/ui/Theme.kt
if [ -f "$THEME_KT" ]; then
	expect "look: the seed is Welcome's SEED" "$LOOK_SEED" \
		"$(sed -n 's/^const val SEED: Long = 0xFF\([0-9A-Fa-f]\{6\}\)$/\1/p' "$THEME_KT")"
else
	ok "look: Welcome's Theme.kt is not in this tree (the seed check is skipped)"
fi
for u in 0 10 11 999999; do
	if look_user_ok "$u"; then ok "look_user_ok accepts $u"; else bad "look_user_ok refuses $u"; fi
done
for u in '' -1 1a ' 0' '0 ' 1234567 '10
11'; do
	d=$(printf '%s' "$u" | tr '\n' '|')
	if look_user_ok "$u"; then bad "look_user_ok accepts [$d]"; else ok "look_user_ok refuses [$d]"; fi
done
P=android.theme.customization
expect "look_want: no value" write "$(look_want '')"
expect "look_want: an empty object" write "$(look_want '{}')"
expect "look_want: Antumbra's already" same "$(look_want "$LJ")"
expect "look_want: from the wallpaper alone" write \
	"$(look_want "{\"$P.color_both\":\"0\",\"$P.color_source\":\"home_wallpaper\",\"_applied_timestamp\":1700000000000}")"
expect "look_want: from the wallpaper, with a style and an index" write \
	"$(look_want "{\"$P.theme_style\":\"VIBRANT\",\"$P.color_source\":\"lock_wallpaper\",\"$P.color_index\":\"2\",\"$P.system_palette\":\"112233\",\"$P.accent_color\":\"112233\",\"$P.dynamic_color\":\"x\"}")"
expect "look_want: a preset of the person's own" keep \
	"$(look_want "{\"$P.system_palette\":\"FF0000\",\"$P.color_source\":\"preset\"}")"
expect "look_want: a preset, with spaces" keep \
	"$(look_want "{ \"$P.color_source\" : \"preset\" }")"
expect "look_want: Antumbra's colour in another order (a preset)" keep \
	"$(look_want "{\"$P.color_source\":\"preset\",\"$P.system_palette\":\"4D2C9E\"}")"
expect "look_want: a font choice" keep \
	"$(look_want "{\"$P.font\":\"com.example.font\",\"$P.color_source\":\"home_wallpaper\"}")"
expect "look_want: an icon shape" keep "$(look_want "{\"$P.shape\":\"com.example.shape\"}")"
expect "look_want: not a JSON object" keep "$(look_want 'garbage')"
expect "look_want: a JSON array" keep "$(look_want '[1]')"

# The real command lines, through a stand-in for toybox (TB): each call is
# logged; FAKE_LOOK_OUT is what it prints, FAKE_LOOK_RC its status.
LOOK_CALLS=$LOGDIR/look-calls
look_tb() {
	printf '%s\n' "$*" >>"$LOOK_CALLS"
	[ -z "${FAKE_LOOK_OUT-}" ] || printf '%s\n' "$FAKE_LOOK_OUT"
	return "${FAKE_LOOK_RC:-0}"
}
: >"$LOOK_CALLS"
OLD_TB=$TB
TB=look_tb
FAKE_LOOK_OUT=10 FAKE_LOOK_RC=0
expect "look_current_user: the user" 10 "$(look_current_user)"
FAKE_LOOK_OUT=null
expect "look_get: null is no value" "" "$(look_get 10)"
FAKE_LOOK_OUT=$LJ
expect "look_get: the value" "$LJ" "$(look_get 10)"
FAKE_LOOK_OUT='' FAKE_LOOK_RC=1
if look_get 10 >/dev/null; then bad "look_get: a provider that fails is no value"; else ok "look_get: fails when the provider fails"; fi
if look_put 10 "$LJ"; then bad "look_put: a failed write succeeds"; else ok "look_put: a failed write fails"; fi
FAKE_LOOK_RC=0
if look_put 10 "$LJ"; then ok "look_put: a write"; else bad "look_put: a write fails"; fi
expect "look: the command lines" "timeout 5 /system/bin/cmd activity get-current-user|timeout 10 /system/bin/settings --user 10 get secure $LOOK_KEY|timeout 10 /system/bin/settings --user 10 get secure $LOOK_KEY|timeout 10 /system/bin/settings --user 10 get secure $LOOK_KEY|timeout 10 /system/bin/settings --user 10 put secure $LOOK_KEY $LJ|timeout 10 /system/bin/settings --user 10 put secure $LOOK_KEY $LJ" \
	"$(tr '\n' '|' <"$LOOK_CALLS" | sed 's/|$//')"
TB=$OLD_TB

# look_step, turn by turn: FAKE_USER the foreground user; FAKE_VAL_<user> a
# user's value (unset: none); FAKE_GET_FAIL / FAKE_PUT_FAIL make the provider
# fail. Calls go to LOOK_CALLS.
look_current_user() { printf '%s\n' "$FAKE_USER"; }
look_get() {
	echo "get $1" >>"$LOOK_CALLS"
	[ "${FAKE_GET_FAIL:-0}" = 0 ] || return 1
	eval "printf '%s\n' \"\${FAKE_VAL_$1-}\""
}
look_put() {
	echo "put $1 $2" >>"$LOOK_CALLS"
	[ "${FAKE_PUT_FAIL:-0}" = 0 ] || return 1
	eval "FAKE_VAL_$1=\$2"
}
calls() { tr '\n' '|' <"$LOOK_CALLS" | sed 's/|$//'; }
look_reset() {
	LOOK_USER='' LOOK_DONE='' LOOK_TRIES=0 LOOK_NEXT=0 LOOK_TURN=''
	FAKE_GET_FAIL=0 FAKE_PUT_FAIL=0
	: >"$LOOK_CALLS"
	: >"$LOGDIR/module.log"
}
look_reset
FAKE_USER=0
unset FAKE_VAL_0 FAKE_VAL_10
look_step 100
expect "look_step: user 0 without a value gets Antumbra's palette" "get 0|put 0 $LJ" "$(calls)"
expect "look_step: the turn is marked (the ports are checked again)" 100 "$LOOK_TURN"
if said "look: Antumbra's palette set for user 0"; then ok "look_step: logged"; else bad "look_step: not logged"; fi
if grep -q -e 4D2C9E -e '{' "$LOGDIR/module.log"; then bad "look_step: the log holds the value"; else ok "look_step: the log holds no value"; fi
: >"$LOOK_CALLS"
look_step 102
expect "look_step: nothing before 5 seconds" "" "$(calls)"
look_step 105
expect "look_step: the same user, nothing asked again" "" "$(calls)"
expect "look_step: no settings call, no turn marked" 100 "$LOOK_TURN"
# A session's throwaway user comes to the foreground (AM1).
FAKE_USER=10
look_step 110
expect "look_step: a new user gets it too" "get 10|put 10 $LJ" "$(calls)"
: >"$LOOK_CALLS"
FAKE_USER=0
look_step 115
expect "look_step: back to user 0: read, already Antumbra's, nothing written" "get 0" "$(calls)"
if said "user 0 has Antumbra's palette already"; then ok "look_step: 'already' logged"; else bad "look_step: 'already' not logged"; fi
# A foreground user that cannot be read: nothing asked.
look_reset
for FAKE_USER in '' 'Error: no activity service' -5; do
	look_step 200
	LOOK_NEXT=0
done
expect "look_step: an unreadable foreground user, nothing asked" "" "$(calls)"
expect "look_step: an unreadable foreground user, nothing marked" "" "$LOOK_DONE"
# A choice of the person's own is kept.
look_reset
FAKE_USER=11
# shellcheck disable=SC2034 # read through eval (look_get)
FAKE_VAL_11="{\"$P.system_palette\":\"FF0000\",\"$P.color_source\":\"preset\"}"
look_step 300
expect "look_step: a preset of the person's own, read and kept" "get 11" "$(calls)"
expect "look_step: kept, and handled" 11 "$LOOK_DONE"
if said "user 11 has a colour or style of its own; kept"; then ok "look_step: 'kept' logged"; else bad "look_step: 'kept' not logged"; fi
# Failure: the write fails; tried again 30 s later, 3 tries, then left.
look_reset
FAKE_USER=12
unset FAKE_VAL_12
FAKE_PUT_FAIL=1
look_step 400
expect "look_step: a failed write, tried again 30 s later" 430 "$LOOK_NEXT"
expect "look_step: a failed write, not handled yet" "" "$LOOK_DONE"
look_step 420
expect "look_step: nothing before the 30 s" "get 12|put 12 $LJ" "$(calls)"
look_step 430
look_step 460
expect "look_step: three tries" "get 12|put 12 $LJ|get 12|put 12 $LJ|get 12|put 12 $LJ" "$(calls)"
expect "look_step: then left for that user" 12 "$LOOK_DONE"
if said "look: the palette could not be set for user 12 (3 tries); left as it is"; then ok "look_step: the failure logged"; else bad "look_step: the failure not logged"; fi
expect "look_step: the failure logged once" 1 "$(grep -c 'could not be set' "$LOGDIR/module.log")"
: >"$LOOK_CALLS"
look_step 600
look_step 700
expect "look_step: nothing more for that user" "" "$(calls)"
# The provider does not answer: the same tries, nothing written.
look_reset
FAKE_USER=13
FAKE_GET_FAIL=1
look_step 500
look_step 530
look_step 560
look_step 590
expect "look_step: an unreadable value, three reads, no write" "get 13|get 13|get 13" "$(calls)"
expect "look_step: an unreadable value, then left" 13 "$LOOK_DONE"
# look_step always returns 0 (service.sh's loop goes on whatever happens).
look_reset
FAKE_USER=14 FAKE_PUT_FAIL=1
if look_step 800; then ok "look_step: returns 0 after a failed write"; else bad "look_step: returns non-zero"; fi
# service.sh runs it in the turn's Settings block, with the ports checked
# again after a turn that asked the provider.
# shellcheck disable=SC2016 # literal text of service.sh
if grep -q '^		look_step "\$NOW"$' "$MODULE/service.sh"; then ok "service.sh: look_step at every turn"; else bad "service.sh: look_step not called"; fi
# shellcheck disable=SC2016 # literal text of service.sh
if grep -q '\[ "\$LOOK_TURN" = "\$NOW" \] ||' "$MODULE/service.sh"; then ok "service.sh: ports checked again after the look"; else bad "service.sh: no ports check after the look"; fi

# --- UI4: the launcher (launcher_step) ----------------------------------------------
# FAKE_USER the foreground user (look_current_user, faked above);
# FAKE_PREFS what lib/lawnchair-prefs.sh says; FAKE_HOME_FAIL makes the home
# app fail. Calls go to LOOK_CALLS.
launcher_prefs() {
	echo "prefs $1" >>"$LOOK_CALLS"
	printf '%s\n' "$FAKE_PREFS"
}
launcher_home() {
	echo "home $1" >>"$LOOK_CALLS"
	[ "${FAKE_HOME_FAIL:-0}" = 0 ]
}
launcher_reset() {
	LAUNCH_DONE='' LAUNCH_NEXT=0 LAUNCH_TURN='' FAKE_HOME_FAIL=0
	: >"$LOOK_CALLS"
	: >"$LOGDIR/module.log"
}
OLD_MODDIR=$MODDIR
MODDIR=$LOGDIR/mod
# Without the launcher in the module: nothing asked.
launcher_reset
FAKE_USER=0
FAKE_PREFS='lawnchair-prefs: wrote files/datastore/preferences.preferences_pb (94 bytes);'
launcher_step 100
expect "launcher_step: no Lawnchair in the module, nothing asked" "" "$(calls)"
expect "launcher_step: no Lawnchair in the module, no turn marked" "" "$LAUNCH_TURN"
mkdir -p "$MODDIR/system/product/app/Lawnchair"
: >"$MODDIR/system/product/app/Lawnchair/Lawnchair.apk"
# Lawnchair not started yet for user 0: settings written, then the home app.
launcher_reset
launcher_step 100
expect "launcher_step: first start, settings then the home app" "prefs 0|home 0" "$(calls)"
expect "launcher_step: the turn is marked (the ports are checked again)" 100 "$LAUNCH_TURN"
if said "launcher: first settings written and Lawnchair made the home app for user 0"; then ok "launcher_step: logged"; else bad "launcher_step: not logged"; fi
: >"$LOOK_CALLS"
launcher_step 103
launcher_step 105
expect "launcher_step: the same user, nothing asked again" "" "$(calls)"
# A session's throwaway user (AM1) in which Lawnchair has started already:
# its files are left, and so is its home app.
FAKE_USER=10
FAKE_PREFS='lawnchair-prefs: files/datastore/preferences.preferences_pb already exists, left as it is; shared_prefs/com.android.launcher3.prefs.xml already exists, left as it is'
launcher_step 110
expect "launcher_step: started before, the home app left as it is" "prefs 10" "$(calls)"
if said "launcher: Lawnchair has started before for user 10; left as it is"; then ok "launcher_step: 'left' logged"; else bad "launcher_step: 'left' not logged"; fi
# Lawnchair not installed for the user; then a failed write; then a home
# app that cannot be set: each tried once, logged, and the loop goes on.
launcher_reset
FAKE_USER=11
FAKE_PREFS='lawnchair-prefs: app.lawnchair is not installed for user 11'
launcher_step 200
expect "launcher_step: not installed, no home app" "prefs 11" "$(calls)"
if said "launcher: Lawnchair is not installed for user 11"; then ok "launcher_step: 'not installed' logged"; else bad "launcher_step: 'not installed' not logged"; fi
launcher_reset
FAKE_USER=12
FAKE_PREFS='lawnchair-prefs: could not write /data/user/12/app.lawnchair/files/datastore/preferences.preferences_pb'
launcher_step 300
expect "launcher_step: a failed write, no home app" "prefs 12" "$(calls)"
if said "launcher: the first settings could not be written for user 12"; then ok "launcher_step: the failure logged"; else bad "launcher_step: the failure not logged"; fi
launcher_reset
FAKE_USER=13 FAKE_HOME_FAIL=1
FAKE_PREFS='lawnchair-prefs: wrote files/datastore/preferences.preferences_pb (94 bytes);'
if launcher_step 400; then ok "launcher_step: returns 0 when the home app fails"; else bad "launcher_step: returns non-zero"; fi
if said "launcher: first settings written for user 13; the home app could not be set"; then ok "launcher_step: the home app's failure logged"; else bad "launcher_step: the home app's failure not logged"; fi
# A foreground user that cannot be read: nothing asked.
launcher_reset
for FAKE_USER in '' 'Error: no activity service' -5; do
	launcher_step 500
	LAUNCH_NEXT=0
done
expect "launcher_step: an unreadable foreground user, nothing asked" "" "$(calls)"
MODDIR=$OLD_MODDIR
# shellcheck disable=SC2016 # literal text of service.sh
if grep -q '\[ "\$LAUNCH_TURN" = "\$NOW" \]; } && ports_check' "$MODULE/service.sh"; then ok "service.sh: ports checked again after the launcher"; else bad "service.sh: no ports check after the launcher"; fi

# --- MOD15 against a real Android 17 dump (CI16): 'dumpsys telecom' from the
# CI's Android 17 emulator (run 54, aosp_atd, no calls) --------------------------
FIX17=$HERE/fixtures/android17-emulator-telecom.txt
expect "telecom_state17: run 54's real Android 17 dump, no call" "0 0 - - 0 - -" \
	"$({ cat "$FIX17"; echo "$TS17_END"; } | telecom_state17)"
expect "telecom_state17: the same dump without the module's end line is refused" 1 \
	"$(telecom_state17 <"$FIX17" >/dev/null 2>&1; echo $?)"
expect "telecom_state (Android 16): refuses the Android 17 dump (no Analytics)" 1 \
	"$(telecom_state <"$FIX17" >/dev/null 2>&1; echo $?)"

# --- UI5: the Tor widget (launcher_home's grant, status_write's poke) ----------------
# launcher_home's commands are only read here (the real ones need the
# framework): the grant comes before the HOME role, never fails it.
# shellcheck disable=SC2016 # literal text of lib/antumbra.sh
step_check "launcher_home: grants Lawnchair the widget bind, then the HOME role" test -n "$(sed -n '/^launcher_home() {$/,/^}$/p' \
	"$MODULE/lib/antumbra.sh" | tr '\n' ' ' | grep -F 'launcher_bind "$1" >/dev/null 2>&1 || :' |
	grep -F 'cmd role add-role-holder --user "$1" android.app.role.HOME "$LAUNCH_PKG" 0 >/dev/null 2>&1 }')"
# shellcheck disable=SC2016 # literal text of lib/antumbra.sh
step_check "launcher_bind: Welcome's BindGrant as root through app_process, nothing else" test -n "$(sed -n '/^launcher_bind() {$/,/^}$/p' \
	"$MODULE/lib/antumbra.sh" | tr '\n' ' ' | grep -F '/system/bin/pm path "$WELCOME_PKG"' |
	grep -F 'CLASSPATH=$_lb_apk $TB timeout 10 /system/bin/app_process /system/bin "$BIND_GRANT" "$LAUNCH_PKG" "$1" }')"
expect "launcher_bind: the class is Welcome's BindGrant" org.antumbra.welcome.BindGrant "$BIND_GRANT"
# status_write pokes the widget once per change of Tor's part, not on a
# write for any other reason.
POKES=$LOGDIR/pokes
: >"$POKES"
tor_widget_poke() { echo poke >>"$POKES"; }
as_user() { cat >/dev/null; }
S_VERSION=test S_FW_STATE=armed S_FW_HASH='' S_TOR_SUMMARY='' S_DNS_RUNNING=1
S_TOR_RUNNING=1 S_TOR_NETWORK=enabled S_TOR_BOOTSTRAP=10 S_TOR_ERROR='' S_LAST_TOR='' S_LAST_BODY='' S_LAST_WRITE=0
status_write
status_write
expect "status_write: the widget poked once for a new Tor state" 1 "$(grep -c poke "$POKES")"
S_TOR_BOOTSTRAP=100
status_write
expect "status_write: poked again when Tor's progress moved" 2 "$(grep -c poke "$POKES")"
S_FW_STATE=live S_LAST_WRITE=0
status_write
expect "status_write: not poked for the firewall's change" 2 "$(grep -c poke "$POKES")"
S_TOR_ERROR='bridges need lyrebird'
status_write
expect "status_write: poked for Tor's complaint" 3 "$(grep -c poke "$POKES")"

# --- UI5: tor's circuits for Welcome's Tor page (circ_reduce, circ_due, circ_step) ----------
FIXC=$HERE/fixtures/tor-circuit-status.txt
# The host's awk in place of Android's (as for the call log above).
CELL_AWK='awk'
CA=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
CB=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
CC=0123456789ABCDEF0123456789ABCDEF01234567
CE=EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE
CF=FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF
CIRC_GOOD="3;1 GENERAL $CA~GuardOne,$CB~MiddleTwo,$CC~ExitThree;3 GENERAL $CA~GuardOne;14 HS_CLIENT_REND $CA~GuardOne,$CE~MiddleFour,$CF~RendFive"
CT=2026-12-24T10:00:00.000000
# creply LINE...: tor's answer as torctl prints it (CRLF), the LINEs as
# circuit-status's data.
creply() {
	printf '250 OK\r\n250+circuit-status=\r\n'
	for _cr in "$@"; do printf '%s\r\n' "$_cr"; done
	printf '.\r\n250 OK\r\n250 closing connection\r\n'
}
cred() {
	_cd=$(circ_reduce)
	_cd_rc=$?
	echo "$_cd rc=$_cd_rc"
}
expect "circ_reduce: a good reply: only BUILT circuits, IDs, purposes, fingerprints and nicknames" \
	"$CIRC_GOOD rc=0" "$(cred <"$FIXC")"
expect "circ_reduce: ... the same without CR" "$CIRC_GOOD rc=0" "$(tr -d '\r' <"$FIXC" | cred)"
expect "circ_reduce: ... no time, flag, state or onion address left" "" \
	"$(circ_reduce <"$FIXC" | grep -E 'TIME|FLAGS|HS_STATE|REND_QUERY|example|[$=:.-]')"
expect "circ_reduce: no circuits (data form)" "0 rc=0" "$(creply | cred)"
expect "circ_reduce: no circuits (one-line form)" "0 rc=0" "$(printf '250 OK\r\n250-circuit-status=\r\n250 OK\r\n' | cred)"
# shellcheck disable=SC2016 # tor's "$" before the fingerprint
expect "circ_reduce: one circuit (one-line form)" "1;7 GENERAL $CA~G rc=0" \
	"$(printf '250 OK\r\n250-circuit-status=7 BUILT $%s~G PURPOSE=GENERAL\r\n250 OK\r\n' "$CA" | cred)"
# Every malformed line is dropped; the good one among them stays.
expect "circ_reduce: malformed lines dropped, the good one kept" "1;9 GENERAL $CA~Good,$CB~Mid rc=0" "$(creply \
	"10 BUILT \$$(echo "$CA" | tr A a)~Lower PURPOSE=GENERAL" \
	"11 BUILT \$${CA}A~Long PURPOSE=GENERAL" \
	"12 BUILT \$${CA%A}~Short PURPOSE=GENERAL" \
	"13 BUILT \$$CA~NickNameOfTwentyChrs PURPOSE=GENERAL" \
	"14 BUILT \$$CA~Nick_1 PURPOSE=GENERAL" \
	"15 BUILT \$$CA~ PURPOSE=GENERAL" \
	"16 BUILT \$$CA=Named PURPOSE=GENERAL" \
	"17 BUILT \$$CA PURPOSE=GENERAL" \
	"18 BUILT $CA~NoDollar PURPOSE=GENERAL" \
	"19 BUILT \$$CA~G BUILD_FLAGS=NEED_CAPACITY" \
	"20 BUILT \$$CA~G PURPOSE=general" \
	"21 BUILT \$$CA~G PURPOSE=SOMETHING_NEW" \
	"x2 BUILT \$$CA~G PURPOSE=GENERAL" \
	"12345678901 BUILT \$$CA~G PURPOSE=GENERAL" \
	"23 BUILT \$$CA~G,\$$CA~G,\$$CA~G,\$$CA~G,\$$CA~G,\$$CA~G,\$$CA~G PURPOSE=GENERAL" \
	"24 BUILT \$$CA~G,,\$$CA~H PURPOSE=GENERAL" \
	"25 BUILT \$$CA~G:x PURPOSE=GENERAL" \
	"26 BUILT \$$CA~G;3 PURPOSE=GENERAL" \
	"9 BUILT \$$CA~Good,\$$CB~Mid PURPOSE=GENERAL TIME_CREATED=$CT" \
	"9 BUILT \$$CA~Again PURPOSE=GENERAL" \
	"27 BUILT" \
	"..28 BUILT \$$CA~G PURPOSE=GENERAL" \
	"" | cred)"
# At most 8 circuits, the first 8 built in tor's reply; others not counted.
set --
for i in 1 2 3 4 5 6 7 8 9 10; do
	set -- "$@" "$((i + 100)) EXTENDED \$$CA~G PURPOSE=GENERAL" "$i BUILT \$$CA~G$i,\$$CB~M,\$$CC~E PURPOSE=GENERAL TIME_CREATED=$CT"
done
out=$(creply "$@" | circ_reduce)
expect "circ_reduce: more than 8 built: the first 8" "8 1 8" \
	"$(echo "$out" | cut -d';' -f1) $(echo "$out" | cut -d';' -f2 | cut -d' ' -f1) $(echo "$out" | cut -d';' -f9 | cut -d' ' -f1)"
expect "circ_reduce: ... and no more" "" "$(echo "$out" | cut -d';' -f10)"
# At most CIRC_LEN characters: 8 circuits of 6 long hops do not fit.
N19=NicknameNineteen123
set --
for i in 1 2 3 4 5 6 7 8; do
	set -- "$@" "$i BUILT \$$CA~$N19,\$$CA~$N19,\$$CA~$N19,\$$CA~$N19,\$$CA~$N19,\$$CA~$N19 PURPOSE=HS_SERVICE_REND"
done
out=$(creply "$@" | circ_reduce)
expect "circ_reduce: at most 2000 characters, whole circuits only" "yes 5" \
	"$([ "${#out}" -le 2000 ] && echo yes || echo no) $(echo "$out" | cut -d';' -f1)"
expect "circ_reduce: only [A-Za-z0-9 ~,;_]" "" "$(printf '%s' "$out$CIRC_GOOD" | tr -d 'A-Za-z0-9 ~,;_')"
# Anything but tor's whole, good answer: nothing, status 1.
for r in '' "515 Authentication failed$CR" "250 OK$CR" "250 OK$CR
552 Unrecognized key \"circuit-status\"$CR" "250 OK$CR
250+circuit-status=$CR
1 BUILT \$$CA~G PURPOSE=GENERAL$CR" "250 OK$CR
250+circuit-status=$CR
.$CR" "250 OK$CR
250+circuit-status=$CR
.$CR
250 OK$CR
650 CIRC 1 BUILT$CR" "250 OK$CR
250-version=0.4.9.14$CR
250 OK$CR"; do
	d=$(printf '%s' "$r" | tr -d '\r' | tr '\n' '|' | cut -c1-60)
	expect "circ_reduce: refuses [$d]" " rc=1" "$(printf '%s\n' "$r" | cred)"
done

# circ_step and circ_due, turn by turn. Stand-ins: tor's answer (the file
# FAKE_CIRC; torctl records the commands in TORCTLS), the device owner
# (FAKE_OWNER), Welcome's process (FAKE_WELCOME_PROC, both as above) and
# 'content call' (circ_send, which records its arguments in CIRCS and
# prints FAKE_CIRC_ANSWER).
CIRCS=$LOGDIR/circs
FAKE_CIRC=$LOGDIR/circ-reply
TORCTLS=$LOGDIR/torctls
torctl() {
	cat >>"$TORCTLS"
	cat "$FAKE_CIRC"
}
FAKE_CIRC_ANSWER=$OK_ANSWER
circ_send() {
	echo "$*" >>"$CIRCS"
	[ -z "$FAKE_CIRC_ANSWER" ] || printf '%s\n' "$FAKE_CIRC_ANSWER"
	return 0
}
circs_n() { if [ -s "$CIRCS" ]; then grep -c . "$CIRCS"; else echo 0; fi; }
reads_n() { if [ -s "$TORCTLS" ]; then grep -c 'GETINFO circuit-status' "$TORCTLS"; else echo 0; fi; }
circ_args() { echo "--extra v:i:1 --extra at:l:$2 --extra list:s:$1"; }
circ_reset() {
	CIRC_NEXT=0 CIRC_TOLD='' CIRC_TOLD_AT='' CIRC_WELCOME='' CIRC_BAD=0 CIRC_BAD_AT=0 CIRC_TURN=''
	S_TOR_RUNNING=1 S_TOR_NETWORK=enabled S_TOR_BOOTSTRAP=100
	FAKE_OWNER=1 FAKE_CIRC_ANSWER=$OK_ANSWER FAKE_WELCOME_PROC=4321:100
	cp "$FIXC" "$FAKE_CIRC"
	: >"$CIRCS"
	: >"$TORCTLS"
	: >"$LOGDIR/module.log"
	NOW=5000
}
# cturn [SECONDS]: the clock moves on, and the step takes its turn;
# crun SECONDS: turns 5 s apart for SECONDS.
cturn() {
	NOW=$((NOW + ${1:-5}))
	circ_step "$NOW"
}
crun() {
	_cn_end=$((NOW + $1))
	while [ "$_cn_end" -gt "$NOW" ]; do cturn 5; done
}
circ_reset
cturn 0
expect "circuits: bootstrapped and the owner: read and told at once" "1 1 $(circ_args "$CIRC_GOOD" "$NOW")" \
	"$(reads_n) $(circs_n) $(tail -n 1 "$CIRCS")"
expect "circuits: ... the turn noted for the port check" "$NOW" "$CIRC_TURN"
crun 25
expect "circuits: not read again within 30 s" 1 "$(reads_n)"
cturn 5
expect "circuits: read again after 30 s; unchanged: not told" "2 1" "$(reads_n) $(circs_n)"
crun 85
expect "circuits: unchanged: read every 30 s, not told again within 120 s" "4 1" "$(reads_n) $(circs_n)"
cturn 5
expect "circuits: ... told again 120 s after the last" "5 2 $(circ_args "$CIRC_GOOD" "$NOW")" \
	"$(reads_n) $(circs_n) $(tail -n 1 "$CIRCS")"
creply "1 BUILT \$$CA~GuardOne,\$$CB~MiddleTwo,\$$CC~ExitThree PURPOSE=GENERAL" >"$FAKE_CIRC"
crun 30
expect "circuits: changed: told at the next reading" "3 $(circ_args "1;1 GENERAL $CA~GuardOne,$CB~MiddleTwo,$CC~ExitThree" "$NOW")" \
	"$(circs_n) $(tail -n 1 "$CIRCS")"
FAKE_WELCOME_PROC=9999:200
crun 30
expect "circuits: Welcome's process started again: told again at the next reading" 4 "$(circs_n)"
crun 30
expect "circuits: ... once" 4 "$(circs_n)"
# A reply that does not read (tor restarting) tells nothing.
printf '250 OK\r\n' >"$FAKE_CIRC"
crun 150
expect "circuits: tor's answer unreadable: nothing told, nothing logged" "4 " "$(circs_n) $(cat "$LOGDIR/module.log")"
# Not the owner: tor not asked, nothing told.
circ_reset
FAKE_OWNER=0
crun 300
expect "circuits: Welcome not the device owner: tor not asked, nothing told" "0 0" "$(reads_n) $(circs_n)"
FAKE_OWNER=1
crun 30
expect "circuits: ... the owner again: told" 1 "$(circs_n)"
# Not bootstrapped, tor's network off, tor not running: nothing read or told.
for s in "1 enabled 99" "1 enabled ''" "1 disabled 100" "0 enabled 100"; do
	circ_reset
	eval "set -- $s"
	S_TOR_RUNNING=$1 S_TOR_NETWORK=$2 S_TOR_BOOTSTRAP=$3
	crun 300
	expect "circuits: tor running=$1 network=$2 bootstrap=${3:-none}: nothing read or told" "0 0 x" "$(reads_n) $(circs_n) x$CIRC_TURN"
done
S_TOR_RUNNING=1 S_TOR_NETWORK=enabled S_TOR_BOOTSTRAP=100
cturn 5
expect "circuits: ... once connected: told" 1 "$(circs_n)"
# Welcome does not take it: logged once, tried every 120 s, then logged
# once when it does again.
circ_reset
FAKE_CIRC_ANSWER='Result: null'
cturn 0
crun 115
expect "circuits: refused: one try within 120 s" 1 "$(circs_n)"
cturn 5
expect "circuits: ... tried again after 120 s" 2 "$(circs_n)"
expect "circuits: ... the refusal logged once, without the list" "1 0" \
	"$(grep -c "did not take the module's word on tor's circuits" "$LOGDIR/module.log") $(grep -c -e GuardOne -e AAAA -e GENERAL "$LOGDIR/module.log")"
FAKE_CIRC_ANSWER=$OK_ANSWER
crun 120
expect "circuits: ... taken again: logged once, the list kept" "1 $CIRC_GOOD" \
	"$(grep -c "takes the module's word on tor's circuits again" "$LOGDIR/module.log") $CIRC_TOLD"
n=$(circs_n)
crun 60
expect "circuits: ... then as before (unchanged: not told within 120 s)" "$n" "$(circs_n)"
# circ_due alone.
CIRC_BAD=0 CIRC_TOLD=x CIRC_TOLD_AT=1000 CIRC_WELCOME=1:1
cdue() { circ_due "$@" && echo due || echo no; }
expect "circ_due: unchanged, 119 s later" no "$(cdue 1119 x 1:1)"
expect "circ_due: unchanged, 120 s later" due "$(cdue 1120 x 1:1)"
expect "circ_due: changed" due "$(cdue 1001 y 1:1)"
expect "circ_due: another Welcome process" due "$(cdue 1001 x 2:2)"
expect "circ_due: the clock went back" due "$(cdue 999 x 1:1)"
CIRC_BAD=1 CIRC_BAD_AT=1000
expect "circ_due: refused: changed, 119 s later: waits" no "$(cdue 1119 y 1:1)"
expect "circ_due: refused: 120 s later" due "$(cdue 1120 x 1:1)"
CIRC_BAD=0
# Never into status.json, a file, a property or the log.
step_check "circuits: status_write never names them" \
	test -z "$(sed -n '/^status_write() {$/,/^}$/p' "$MODULE/lib/antumbra.sh" | grep -i circ)"
step_check "circuits: circ_step writes no file, sets no property, logs no list" \
	test -z "$(sed -n '/^circ_step() {$/,/^}$/p' "$MODULE/lib/antumbra.sh" | grep -E '>[^&]|prop_set|setprop|resetprop|log .*[$]_ci_')"
# shellcheck disable=SC2016 # literal text of service.sh
step_check "service.sh: circ_step after refresh_tor, before status_write" \
	test -n "$(sed -n '/refresh_tor "$_ask"/,/^	status_write$/p' "$MODULE/service.sh" | grep -F 'circ_step "$NOW"')"

# --- UI5 part 4: LineageOS's lock-screen switches (lsw_get, lsw_set, lsw_step) --------
# A stand-in for toybox (TB) that plays LineageSettingsProvider behind
# 'content call': GET_<table>/PUT_<table>, the key as --arg, "value:s:V"
# and "_user:i:N" as extras; values in LSW_STORE/<table>.<user> (global:
# user 0, as the provider keeps it). FAKE_LSW=absent plays an Android
# without the provider (the tool's error on standard error, nothing on
# standard output, status 0); FAKE_LSW=stuck one whose writes do not hold.
# Every call is logged to LSW_CALLS as "METHOD KEY [VALUE] USER".
LSW_STORE=$LOGDIR/lsw
LSW_CALLS=$LOGDIR/lsw-calls
mkdir -p "$LSW_STORE"
lsw_tb() {
	_t_m='' _t_k='' _t_v='' _t_u=0 _t_uri=''
	while [ $# -gt 0 ]; do
		case $1 in
		--uri) _t_uri=$2 && shift ;;
		--method) _t_m=$2 && shift ;;
		--arg) _t_k=$2 && shift ;;
		--extra)
			case $2 in
			value:s:*) _t_v=${2#value:s:} ;;
			_user:i:*) _t_u=${2#_user:i:} ;;
			esac
			shift
			;;
		esac
		shift
	done
	echo "$_t_m $_t_k${_t_v:+ $_t_v} $_t_u" >>"$LSW_CALLS"
	if [ "${FAKE_LSW:-ok}" = absent ] || [ "$_t_uri" != content://lineagesettings ]; then
		echo "Error while accessing provider:lineagesettings" >&2
		echo "java.lang.IllegalStateException: Could not find provider: lineagesettings" >&2
		return 0
	fi
	_t_tab=${_t_m#*_}
	[ "$_t_tab" = global ] && _t_u=0
	_t_f=$LSW_STORE/$_t_tab.$_t_u
	case $_t_m in
	GET_*)
		_t_x=$(sed -n "s/^$_t_k=//p" "$_t_f" 2>/dev/null | tail -n 1)
		echo "Result: Bundle[{value=${_t_x:-null}}]"
		;;
	PUT_*)
		[ "${FAKE_LSW:-ok}" = stuck ] || echo "$_t_k=$_t_v" >>"$_t_f"
		echo "Result: null"
		;;
	esac
	return 0
}
lsw_calls() { tr '\n' '|' <"$LSW_CALLS" | sed 's/|$//'; }
lsw_reset() {
	LSW_LINEAGE='' LSW_OFF=0 LSW_USB=0 LSW_USER='' LSW_DONE='' LSW_TRIES=0 LSW_NEXT=0 LSW_TURN=''
	FAKE_LSW=ok
	rm -f "${LSW_STORE:?}"/*
	: >"$LSW_CALLS"
	: >"$LOGDIR/module.log"
}
OLD_TB=$TB
TB=lsw_tb
FAKE_LINEAGE=1
is_lineage() { [ "$FAKE_LINEAGE" = 1 ]; }
# lsw_get and lsw_set alone.
lsw_reset
expect "lsw_get: unset reads empty" "" "$(lsw_get system lockscreen_scramble_pin_layout 0)"
if lsw_get system lockscreen_scramble_pin_layout 0 >/dev/null; then ok "lsw_get: answered"; else bad "lsw_get: unset counts as no answer"; fi
echo "lockscreen_scramble_pin_layout=1" >"$LSW_STORE/system.10"
expect "lsw_get: user 10's value" 1 "$(lsw_get system lockscreen_scramble_pin_layout 10)"
expect "lsw_get: user 0's still unset" "" "$(lsw_get system lockscreen_scramble_pin_layout 0)"
FAKE_LSW=absent
if lsw_get global trust_restrict_usb 0 >/dev/null; then bad "lsw_get: an absent provider answers"; else ok "lsw_get: an absent provider is no answer"; fi
expect "lsw_set: an absent provider" absent "$(lsw_set global trust_restrict_usb 1 0 2)"
FAKE_LSW=ok
: >"$LSW_CALLS"
expect "lsw_set: written and read back" set "$(lsw_set global trust_restrict_usb 1 0 2)"
expect "lsw_set: the calls (read, write, read back)" "GET_global trust_restrict_usb 0|PUT_global trust_restrict_usb 1 0|GET_global trust_restrict_usb 0" "$(lsw_calls)"
expect "lsw_set: then the same" same "$(lsw_set global trust_restrict_usb 1 0 2)"
echo "trust_restrict_usb=2" >>"$LSW_STORE/global.0"
expect "lsw_set: the person's stricter 2 kept" kept "$(lsw_set global trust_restrict_usb 1 0 2)"
echo "trust_restrict_usb=0" >>"$LSW_STORE/global.0"
expect "lsw_set: 0 (never) becomes 1" set "$(lsw_set global trust_restrict_usb 1 0 2)"
FAKE_LSW=stuck
echo "lockscreen_scramble_pin_layout=0" >"$LSW_STORE/system.11"
expect "lsw_set: a write that does not hold" failed "$(lsw_set system lockscreen_scramble_pin_layout 1 11)"
FAKE_LSW=ok
# The real command lines.
TB=look_tb
: >"$LOOK_CALLS"
FAKE_LOOK_OUT='Result: Bundle[{value=1}]' FAKE_LOOK_RC=0
expect "lsw_get: the provider's answer" 1 "$(lsw_get system lockscreen_scramble_pin_layout 10)"
FAKE_LOOK_OUT='Result: Bundle[{value=null}]'
expect "lsw_get: null is no value" "" "$(lsw_get system lockscreen_scramble_pin_layout 10)"
FAKE_LOOK_OUT='Result: null'
if lsw_get system lockscreen_scramble_pin_layout 10 >/dev/null; then bad "lsw_get: 'Result: null' is an answer"; else ok "lsw_get: 'Result: null' is no answer"; fi
FAKE_LOOK_OUT=''
lsw_put system lockscreen_scramble_pin_layout 1 10
expect "lsw: the command lines" "timeout 10 /system/bin/content call --uri content://lineagesettings --method GET_system --arg lockscreen_scramble_pin_layout --extra _user:i:10|timeout 10 /system/bin/content call --uri content://lineagesettings --method GET_system --arg lockscreen_scramble_pin_layout --extra _user:i:10|timeout 10 /system/bin/content call --uri content://lineagesettings --method GET_system --arg lockscreen_scramble_pin_layout --extra _user:i:10|timeout 10 /system/bin/content call --uri content://lineagesettings --method PUT_system --arg lockscreen_scramble_pin_layout --extra value:s:1 --extra _user:i:10" \
	"$(tr '\n' '|' <"$LOOK_CALLS" | sed 's/|$//')"
TB=lsw_tb
# lsw_step, turn by turn (FAKE_USER: the foreground user, look_current_user
# as faked above).
lsw_reset
FAKE_USER=0
lsw_step 100
expect "lsw_step: LineageOS: USB restriction once, then user 0's PIN pad" \
	"GET_global trust_restrict_usb 0|PUT_global trust_restrict_usb 1 0|GET_global trust_restrict_usb 0|GET_system lockscreen_scramble_pin_layout 0|PUT_system lockscreen_scramble_pin_layout 1 0|GET_system lockscreen_scramble_pin_layout 0" "$(lsw_calls)"
expect "lsw_step: the values stored" "trust_restrict_usb=1 lockscreen_scramble_pin_layout=1" "$(cat "$LSW_STORE/global.0") $(cat "$LSW_STORE/system.0")"
expect "lsw_step: the turn is marked (the ports are checked again)" 100 "$LSW_TURN"
if said "lock screen: USB data off while locked (trust_restrict_usb 1) set" && said "lock screen: scrambled PIN pad set for user 0"; then ok "lsw_step: both logged"; else bad "lsw_step: not logged"; fi
: >"$LSW_CALLS"
lsw_step 103
lsw_step 105
expect "lsw_step: the same user, nothing asked again" "" "$(lsw_calls)"
FAKE_USER=10
lsw_step 110
expect "lsw_step: a new user: its PIN pad only" "GET_system lockscreen_scramble_pin_layout 10|PUT_system lockscreen_scramble_pin_layout 1 10|GET_system lockscreen_scramble_pin_layout 10" "$(lsw_calls)"
: >"$LSW_CALLS"
FAKE_USER=0
lsw_step 115
expect "lsw_step: back to user 0: read, on already" "GET_system lockscreen_scramble_pin_layout 0" "$(lsw_calls)"
if said "lock screen: scrambled PIN pad on for user 0 already"; then ok "lsw_step: 'already' logged"; else bad "lsw_step: 'already' not logged"; fi
# Not LineageOS (the CI's emulator): nothing asked, one line, never again.
lsw_reset
FAKE_LINEAGE=0
lsw_step 100
lsw_step 200
lsw_step 300
expect "lsw_step: not LineageOS: the provider never asked" "" "$(lsw_calls)"
expect "lsw_step: not LineageOS: one line" 1 "$(grep -c 'lock screen: not LineageOS (no ro.lineage.version); its scrambled PIN pad and USB restriction skipped' "$LOGDIR/module.log")"
expect "lsw_step: not LineageOS: no turn marked" "" "$LSW_TURN"
FAKE_LINEAGE=1
# LineageOS without an answering provider: three tries, 30 s apart, then
# one line each, and never a failure.
lsw_reset
FAKE_LSW=absent
FAKE_USER=0
if lsw_step 100; then ok "lsw_step: returns 0 without the provider"; else bad "lsw_step: returns non-zero"; fi
expect "lsw_step: no provider: tried again 30 s later" 130 "$LSW_NEXT"
lsw_step 120
lsw_step 130
lsw_step 160
lsw_step 190
lsw_step 300
expect "lsw_step: no provider: three tries of each, nothing written" \
	"GET_global trust_restrict_usb 0|GET_system lockscreen_scramble_pin_layout 0|GET_global trust_restrict_usb 0|GET_system lockscreen_scramble_pin_layout 0|GET_global trust_restrict_usb 0|GET_system lockscreen_scramble_pin_layout 0" "$(lsw_calls)"
if said "lock screen: trust_restrict_usb could not be set (LineageOS's settings provider (lineagesettings) does not answer; 3 tries); left as it is" &&
	said "lock screen: the scrambled PIN pad could not be set for user 0 (LineageOS's settings provider (lineagesettings) does not answer; 3 tries); left as it is"; then
	ok "lsw_step: no provider: logged"
else
	bad "lsw_step: no provider: not logged"
fi
expect "lsw_step: no provider: logged once each" 2 "$(grep -c 'could not be set' "$LOGDIR/module.log")"
# The person's 2 (always) kept; a write that does not hold is tried again.
lsw_reset
echo "trust_restrict_usb=2" >"$LSW_STORE/global.0"
lsw_step 100
expect "lsw_step: 2 kept" "trust_restrict_usb=2" "$(cat "$LSW_STORE/global.0")"
if said "lock screen: trust_restrict_usb is 2 (USB data always off); kept"; then ok "lsw_step: 'kept' logged"; else bad "lsw_step: 'kept' not logged"; fi
lsw_reset
FAKE_LSW=stuck
lsw_step 100
lsw_step 130
lsw_step 160
if said "lock screen: the scrambled PIN pad could not be set for user 0 (the value did not read back; 3 tries); left as it is"; then ok "lsw_step: a write that does not hold, logged after 3 tries"; else bad "lsw_step: a write that does not hold, not logged"; fi
# An unreadable foreground user: nothing asked.
lsw_reset
for FAKE_USER in '' 'Error: no activity service' -5; do
	lsw_step 500
	LSW_NEXT=0
done
expect "lsw_step: an unreadable foreground user, nothing asked" "" "$(lsw_calls)"
TB=$OLD_TB

# --- UI5 part 4: the auto reboot (ar_limit, ar_lock_state, ar_decide, ar_step) ------------
AR_FILE=$LOGDIR/antumbra-reboot
rm -f "$AR_FILE"
expect "ar_limit: no file: 18 hours" 64800 "$(ar_limit)"
for c in "0 0" "6 21600" "08 28800" "999 3596400" "000 0"; do
	# shellcheck disable=SC2086 # two words on purpose
	set -- $c
	printf '%s\n' "$1" >"$AR_FILE"
	expect "ar_limit: '$1'" "$2" "$(ar_limit)"
done
for v in abc 1000 -1 '6 h' '' 1.5; do
	printf '%s\n' "$v" >"$AR_FILE"
	expect "ar_limit: '$v' means the 18 hours" 64800 "$(ar_limit)"
done
printf '0\n' >"$AR_FILE"
FAKE_GATE_OWNER=bad
expect "ar_limit: a file root does not own alone means the 18 hours" 64800 "$(ar_limit)"
FAKE_GATE_OWNER=ok
rm -f "$AR_FILE"
# ar_lock_state on TrustManagerService's dump (dumpUser's layout).
TRUST_HEAD='Trust manager state:'
trust_user() { # ID CURRENT(1|0) LOCKED(0|1)
	_c=
	[ "$2" = 1 ] && _c=' (current)'
	printf ' User "Owner" (id=%s, flags=0xc13)%s: trustState=UNTRUSTED, trustManaged=0, deviceLocked=%s, isActiveUnlockRunning=0, strongAuthRequired=0x0\n   Enabled agents:\n   Events:\n\n' "$1" "$_c" "$3"
}
cell_dump() { [ "$1" = trust ] && printf '%s\n' "$FAKE_TRUST"; }
FAKE_TRUST="$TRUST_HEAD
$(trust_user 0 1 1)"
expect "ar_lock_state: the user in front locked" locked "$(ar_lock_state)"
FAKE_TRUST="$TRUST_HEAD
$(trust_user 0 1 0)"
expect "ar_lock_state: the user in front unlocked" unlocked "$(ar_lock_state)"
FAKE_TRUST="$TRUST_HEAD
$(trust_user 0 0 1)
$(trust_user 10 1 0)"
expect "ar_lock_state: user 0 locked behind user 10 in front, unlocked" unlocked "$(ar_lock_state)"
FAKE_TRUST="$TRUST_HEAD
$(trust_user 0 0 0)
$(trust_user 10 1 1)"
expect "ar_lock_state: user 10 in front, locked" locked "$(ar_lock_state)"
FAKE_TRUST="$TRUST_HEAD
$(trust_user 0 1 1)
$(trust_user 10 1 1)"
expect "ar_lock_state: two users 'current': unknown" unknown "$(ar_lock_state)"
for t in '' 'disabled because the system is in safe mode.' "Can't find service: trust" \
	"$TRUST_HEAD
 User \"Owner\" (id=0, flags=0xc13) (current): trustState=UNTRUSTED, deviceLocked=true, x=0"; do
	FAKE_TRUST=$t
	expect "ar_lock_state: [$(printf '%s' "$t" | tail -n 1)]: unknown" unknown "$(ar_lock_state)"
done
# ar_decide: the pure decision, over the watch's state.
ar_calm() { # NOW: no call, no callback, nothing in the last 5 minutes, a look just now
	CL_CALL=0 CL_CBM=0 CELL_LAST='' CELL_EM_AT='' CELL_UNK_AT='' CELL_ECM='' CELL_LOOKED=$1
}
ard() { ar_decide "$@" || :; }
L=64800 S=1000
ar_calm $((S + L))
expect "ar_decide: locked for less than the limit" "wait early" "$(ard $((S + L - 1)) locked $S $L)"
expect "ar_decide: locked for the limit" reboot "$(ard $((S + L)) locked $S $L)"
expect "ar_decide: locked for longer" reboot "$(ard $((S + L + 5)) locked $S $L)"
if ar_decide $((S + L - 1)) locked $S $L >/dev/null; then bad "ar_decide: a wait returns 0"; else ok "ar_decide: a wait returns 1"; fi
expect "ar_decide: unlocked" "wait unlocked" "$(ard $((S + L)) unlocked $S $L)"
expect "ar_decide: the lock state unknown" "wait unlocked" "$(ard $((S + L)) unknown $S $L)"
expect "ar_decide: locked but no start" "wait unlocked" "$(ard $((S + L)) locked '' $L)"
expect "ar_decide: limit 0, never" "wait off" "$(ard 999999 locked 1 0)"
expect "ar_decide: the clock below the start" "wait clock" "$(ard 999 locked $S 1)"
expect "ar_decide: no clock" "wait clock" "$(ard 0 locked 0 1)"
N=$((S + L))
CL_CALL=1
expect "ar_decide: in a call" "wait call" "$(ard $N locked $S $L)"
ar_calm $N
CL_CBM=1
expect "ar_decide: emergency callback mode" "wait callback" "$(ard $N locked $S $L)"
ar_calm $N
CL_CALL=unknown
expect "ar_decide: the call state unreadable" "wait unknown" "$(ard $N locked $S $L)"
ar_calm $N
CL_CBM=unknown
expect "ar_decide: callback mode unreadable" "wait unknown" "$(ard $N locked $S $L)"
ar_calm $N
CELL_LAST=$((N - 299))
expect "ar_decide: 299 s after a call" "wait recent" "$(ard $N locked $S $L)"
CELL_LAST=$((N - 300))
expect "ar_decide: 300 s after a call" reboot "$(ard $N locked $S $L)"
ar_calm $N
CELL_EM_AT=$((N - 400))
expect "ar_decide: an emergency sign still kept" "wait emergency" "$(ard $N locked $S $L)"
ar_calm $N
CELL_UNK_AT=$N
expect "ar_decide: a doubt still kept" "wait doubt" "$(ard $N locked $S $L)"
ar_calm $N
CELL_ECM=true
expect "ar_decide: ril.cdma.inecmmode true" "wait callback" "$(ard $N locked $S $L)"
CELL_ECM=false
expect "ar_decide: ril.cdma.inecmmode false" reboot "$(ard $N locked $S $L)"
ar_calm $N
CELL_LOOKED=$((N - 21))
expect "ar_decide: the last look 21 s old" "wait stale" "$(ard $N locked $S $L)"
CELL_LOOKED=$((N - 20))
expect "ar_decide: the last look 20 s old" reboot "$(ard $N locked $S $L)"
CELL_LOOKED=''
expect "ar_decide: no look yet" "wait stale" "$(ard $N locked $S $L)"
CELL_LOOKED=$((N + 5))
expect "ar_decide: a look after now (the clock went back)" "wait stale" "$(ard $N locked $S $L)"
# ar_step, turn by turn: FAKE_LOCK the lock state; ar_reboot recorded,
# with the log's last line at that moment (the reason comes first).
AR_REBOOTS=$LOGDIR/ar-reboots
ar_lock_state() { echo "$FAKE_LOCK"; }
ar_reboot() {
	tail -n 1 "$LOGDIR/module.log" >>"$AR_REBOOTS"
	[ "${FAKE_REBOOT_FAIL:-0}" = 0 ]
}
ar_reset() {
	AR_SINCE='' AR_NEXT=0 AR_LIMIT_SEEN='' AR_HELD='' AR_TURN='' FAKE_REBOOT_FAIL=0
	: >"$AR_REBOOTS"
	: >"$LOGDIR/module.log"
	rm -f "$AR_FILE"
}
reboots() { grep -c . "$AR_REBOOTS"; }
arun() { # FROM TO: ar_step every 10 s, a fresh look at every step
	_a=$1
	while [ "$_a" -le "$2" ]; do
		CELL_LOOKED=$_a
		ar_step "$_a"
		_a=$((_a + 10))
	done
}
ar_reset
ar_calm 0
FAKE_LOCK=locked
ar_step 1000
expect "ar_step: the first locked reading starts the time" 1000 "$AR_SINCE"
expect "ar_step: the limit logged" 1 "$(grep -c 'auto reboot: after 18 hours locked' "$LOGDIR/module.log")"
expect "ar_step: the turn is marked (the ports are checked again)" 1000 "$AR_TURN"
expect "ar_step: next reading 10 s later" 1010 "$AR_NEXT"
arun 1010 1100
arun $((1000 + 64700)) $((1000 + 64790))
expect "ar_step: locked for less than 18 hours: no restart" 0 "$(reboots)"
arun $((1000 + 64800)) $((1000 + 64800))
expect "ar_step: locked for 18 hours: a restart" 1 "$(reboots)"
if grep -q -F 'auto reboot: locked for 1080 minutes (limit 18 hours), no call, callback mode or recent call; restarting the phone' "$AR_REBOOTS"; then
	ok "ar_step: the reason logged before the restart"
else
	bad "ar_step: the reason not logged before the restart ($(cat "$AR_REBOOTS"))"
fi
ar_step $((1000 + 64810))
expect "ar_step: nothing more within 5 minutes" 1 "$(reboots)"
# An unlock, or an unreadable state, starts the time again.
ar_reset
FAKE_LOCK=locked
arun 1000 1100
arun 39900 40000
FAKE_LOCK=unlocked
arun 40010 40010
expect "ar_step: unlocked: the time cleared" "" "$AR_SINCE"
FAKE_LOCK=locked
arun 40020 40100
arun $((1000 + 64800)) $((1000 + 64800 + 100))
expect "ar_step: locked again after an unlock: counts from then" "0 40020" "$(reboots) $AR_SINCE"
FAKE_LOCK=unknown
arun 200000 200000
FAKE_LOCK=locked
arun 200010 200010
expect "ar_step: an unknown reading starts it again" 200010 "$AR_SINCE"
FAKE_LOCK=unknown
AR_SINCE=1
arun 300000 300100
arun 399900 400000
expect "ar_step: unknown for a long time: never a restart" 0 "$(reboots)"
# The clock below the start: the time starts again.
ar_reset
FAKE_LOCK=locked
AR_SINCE=500000
arun 1000 1000
expect "ar_step: the clock went back: the time starts again" "0 1000" "$(reboots) $AR_SINCE"
# 0 in the file: never, and logged.
ar_reset
printf '0\n' >"$AR_FILE"
FAKE_LOCK=locked
arun 1000 1100
arun 399900 400000
expect "ar_step: 0 hours: never a restart, no lock reading" "0 x" "$(reboots) x$AR_SINCE"
if said "auto reboot: off"; then ok "ar_step: 'off' logged"; else bad "ar_step: 'off' not logged"; fi
printf '1\n' >"$AR_FILE"
arun 400010 400100
arun 403500 403600
expect "ar_step: 1 hour, from the change: none a second early" 0 "$(reboots)"
arun 403610 403610
expect "ar_step: 1 hour, from the change: a restart" 1 "$(reboots)"
# A call holds it; logged once; after the call and its 5 minutes, the restart.
ar_reset
printf '1\n' >"$AR_FILE"
FAKE_LOCK=locked
arun 1000 1100
arun 4400 4500
CL_CALL=1
arun 4600 4700
expect "ar_step: due during a call: no restart" 0 "$(reboots)"
expect "ar_step: the wait logged once" 1 "$(grep -c 'auto reboot: due, waits: call' "$LOGDIR/module.log")"
CL_CALL=0 CELL_LAST=4700
arun 4710 4990
expect "ar_step: within 5 minutes after the call: no restart" 0 "$(reboots)"
if said "auto reboot: due, waits: recent"; then ok "ar_step: the post-call wait logged"; else bad "ar_step: the post-call wait not logged"; fi
arun 5000 5000
expect "ar_step: 5 minutes after the call: the restart" 1 "$(reboots)"
ar_calm 0
# Emergency callback mode, an emergency sign and a doubt hold it too.
for h in "CL_CBM=1" "CELL_ECM=true" "CELL_EM_AT=4000" "CELL_UNK_AT=4000"; do
	ar_reset
	printf '1\n' >"$AR_FILE"
	ar_calm 0
	eval "$h"
	FAKE_LOCK=locked
	arun 1000 1100
	arun 8900 9000
	expect "ar_step: $h: never a restart" 0 "$(reboots)"
done
ar_calm 0
# A stale call state: the watch is asked for a look, the decision made at
# the next turn.
ar_reset
printf '1\n' >"$AR_FILE"
FAKE_LOCK=locked
arun 1000 1100
arun 4500 4590
CELL_LOOKED=4000 CELL_LOOK_NEXT=9999
ar_step 4600
expect "ar_step: due on a stale call state: no restart" 0 "$(reboots)"
expect "ar_step: ... the watch asked for a look, decided at the next turn" "0 4600" "$CELL_LOOK_NEXT $AR_NEXT"
CELL_LOOKED=4602
ar_step 4602
expect "ar_step: ... after the look: the restart" 1 "$(reboots)"
ar_reset
printf '1\n' >"$AR_FILE"
FAKE_LOCK=locked
arun 1000 1100
arun 4500 4590
CELL_LOOKED=4000
ar_step 4600
ar_step 4602
ar_step 4612
ar_step 4622
expect "ar_step: no look comes: no restart, every 10 s, logged once" "0 4632 1" \
	"$(reboots) $AR_NEXT $(grep -c 'auto reboot: due, waits: no fresh look at the call state' "$LOGDIR/module.log")"
# A refused restart is tried again after 5 minutes; ar_step returns 0.
ar_reset
printf '1\n' >"$AR_FILE"
FAKE_LOCK=locked FAKE_REBOOT_FAIL=1
arun 1000 1100
arun 4500 4600
if said "auto reboot: the restart was refused; tried again in 5 minutes"; then ok "ar_step: a refused restart logged"; else bad "ar_step: a refused restart not logged"; fi
expect "ar_step: ... tried again 5 minutes later" 4900 "$AR_NEXT"
if ar_step 4900; then ok "ar_step: returns 0"; else bad "ar_step: returns non-zero"; fi
# The restart is Android's own, and the steps are in service.sh's loop.
step_check "ar_reboot: svc power reboot" \
	test -n "$(sed -n '/^ar_reboot() /p' "$MODULE/lib/antumbra.sh" | grep -F '/system/bin/svc power reboot')"
step_check "ar_lock_state: dumpsys trust, through cell_dump" \
	test -n "$(sed -n '/^ar_lock_state() {$/,/^}$/p' "$MODULE/lib/antumbra.sh" | grep -F 'cell_dump trust')"
# shellcheck disable=SC2016 # literal text of service.sh
step_check "service.sh: lsw_step and ar_step after circ_step, before status_write, then the port check" \
	test -n "$(sed -n '/circ_step "$NOW"/,/^	status_write$/p' "$MODULE/service.sh" | tr '\n' '|' |
		grep -F '		lsw_step "$NOW"|		ar_step "$NOW"|		{ [ "$LSW_TURN" = "$NOW" ] || [ "$AR_TURN" = "$NOW" ]; } && ports_check|')"
step_check "uninstall.sh: removes /data/adb/antumbra-reboot" grep -q 'antumbra-reboot ' "$MODULE/uninstall.sh"

# --- MOD2: time over Tor (tc_epoch, tc_parse, tc_median, tc_decide, tc_step) ----------
# tc_epoch: tor's "YYYY-MM-DD HH:MM:SS" (UTC). Years before 2038 only:
# mksh's arithmetic is 32-bit.
for c in "1970-01-01 00:00:00=0" "1999-12-31 23:59:59=946684799" "2000-02-29 00:00:00=951782400" \
	"2026-01-09 08:09:07=1767946147" "2026-12-29 12:00:00=1798545600"; do
	expect "tc_epoch: ${c%=*}" "${c#*=}" "$(tc_epoch "${c%=*}")"
done
for c in '' '2026-12-29' '2026-12-29T12:00:00' '2026-12-29 12:00:00Z' ' 2026-12-29 12:00:00' \
	'2026-13-01 00:00:00' '2026-00-10 00:00:00' '2026-02-29 00:00:00' '2100-02-29 00:00:00' \
	'2026-04-31 00:00:00' '2026-12-00 00:00:00' '2026-12-29 24:00:00' '2026-12-29 12:60:00' \
	'2026-12-29 12:00:60' '1969-12-31 23:59:59' '2026-1-29 12:00:00' 'abcd-12-29 12:00:00'; do
	if tc_epoch "$c" >/dev/null; then bad "tc_epoch: '$c' accepted"; else ok "tc_epoch: '$c' refused"; fi
done
# tc_parse: the program's lines; the first of each pool; nothing else.
expect "tc_parse: three pools" "3 0 10800 10799 10801" \
	"$(printf 'source a 10800\nsource b 10799\nsource c 10801\n' | tc_parse)"
expect "tc_parse: failures counted, negative offsets" "2 1 -10800 -3" \
	"$(printf 'source a -10800\nfail b dns\nsource c -3\n' | tc_parse)"
expect "tc_parse: one line per pool (the first)" "1 0 5" \
	"$(printf 'source a 5\nsource a 99999\nfail a tls\n' | tc_parse)"
expect "tc_parse: malformed lines ignored" "1 0 7" \
	"$(printf 'source a\nsource b 1.5\nsource c 1234567890\nsource D 1\nsource e 1 x\nhello f 1\nsource g --1\nsource h 7\n' | tc_parse)"
expect "tc_parse: leading zeros and -0" "2 0 8 0" "$(printf 'source a 008\nsource b -0\n' | tc_parse)"
expect "tc_parse: nothing" "0 0" "$(printf '' | tc_parse)"
expect "tc_parse: 9 digits at most" "1 0 -123456789" "$(printf 'source a -123456789\n' | tc_parse)"
expect "tc_median: odd" 5 "$(tc_median 9 5 1)"
expect "tc_median: even, rounded toward zero" 3 "$(tc_median 1 2 4 9)"
expect "tc_median: negative" -10800 "$(tc_median -10801 -10800 -10790)"
# tc_decide, over a calm watch: NOW 5000, the clock at 1798545600, a
# consensus valid from an hour before the true time to two hours after.
T=1798545600
tc_calm() { ar_calm "$@"; }
tdd() { tc_decide "$@" || :; }
tc_calm 5000
VA=$((T - 10800 - 3600)) VU=$((T - 10800 + 7200))
expect "tc_decide: three pools agree, 3 h ahead" "set -10800 11" "$(tdd 5000 $T $VA $VU -10800 -10795 -10806)"
expect "tc_decide: three pools agree, 3 h behind" "set 10800 2" "$(tdd 5000 $((T - 21600)) $VA $VU 10800 10799 10801)"
expect "tc_decide: four pools, the median" "set 100 20" "$(tdd 5000 $((T - 10900)) $VA $VU 90 110 95 105)"
tc_decide 5000 $T $VA $VU -10800 -10800 -10800 >/dev/null
expect "tc_decide: set returns 0" 0 $?
expect "tc_decide: two pools answered" "keep few 2" "$(tdd 5000 $T $VA $VU -10800 -10800)"
expect "tc_decide: none" "keep few 0" "$(tdd 5000 $T $VA $VU)"
tc_decide 5000 $T $VA $VU -10800 >/dev/null
expect "tc_decide: keep returns 1" 1 $?
expect "tc_decide: the pools disagree" "keep disagree 31" "$(tdd 5000 $T $VA $VU -10800 -10769 -10790)"
expect "tc_decide: one pool far off" "keep disagree 86400" "$(tdd 5000 $T $VA $VU -10800 -10800 75600)"
expect "tc_decide: 30 s apart is agreement" "set -10800 30" "$(tdd 5000 $T $VA $VU -10800 -10785 -10815)"
expect "tc_decide: 60 s off is close enough" "keep close 60 2" "$(tdd 5000 $((T - 10800)) $VA $VU 59 60 61)"
expect "tc_decide: -60 s too" "keep close -60 0" "$(tdd 5000 $((T - 10800)) $VA $VU -60 -60 -60)"
expect "tc_decide: 61 s is corrected" "set 61 0" "$(tdd 5000 $((T - 10800 - 61)) $VA $VU 61 61 61)"
expect "tc_decide: no consensus times" "keep consensus" "$(tdd 5000 $T '' $VU -10800 -10800 -10800)"
expect "tc_decide: a consensus time not a number" "keep consensus" "$(tdd 5000 $T $VA x -10800 -10800 -10800)"
expect "tc_decide: no clock" "keep consensus" "$(tdd 5000 '' $VA $VU -10800 -10800 -10800)"
# The new time against the consensus: no earlier than an hour before its
# valid-after, no later than a day after its valid-until.
expect "tc_decide: back to an hour before valid-after" "set -10800 0" "$(tdd 5000 $((VA - 3600 + 10800)) $VA $VU -10800 -10800 -10800)"
expect "tc_decide: back past it" "keep early -10800" "$(tdd 5000 $((VA - 3601 + 10800)) $VA $VU -10800 -10800 -10800)"
expect "tc_decide: forward to a day after valid-until" "set 10800 0" "$(tdd 5000 $((VU + 86400 - 10800)) $VA $VU 10800 10800 10800)"
expect "tc_decide: forward past it" "keep late 10800" "$(tdd 5000 $((VU + 86401 - 10800)) $VA $VU 10800 10800 10800)"
# The holds: never during a call, callback mode, the 5 minutes after a
# call, an emergency sign, a doubt, or on a stale call state.
W="5000 $T $VA $VU -10800 -10800 -10800"
for h in "CL_CALL=1:call" "CL_CBM=1:callback" "CL_CALL=unknown:unknown" "CELL_LAST=4800:recent" \
	"CELL_EM_AT=100:emergency" "CELL_UNK_AT=4990:doubt" "CELL_ECM=true:callback" "CELL_LOOKED=4979:stale" \
	"CELL_LOOKED=:stale" "CELL_LOOKED=5001:stale"; do
	tc_calm 5000
	eval "${h%%:*}"
	# shellcheck disable=SC2086 # the words on purpose
	expect "tc_decide: ${h%%:*}: wait" "wait ${h#*:}" "$(tdd $W)"
done
tc_calm 5000
CL_CALL=1
# shellcheck disable=SC2086
tc_decide $W >/dev/null
expect "tc_decide: wait returns 2" 2 $?
# shellcheck disable=SC2086
expect "tc_decide: nothing to do during a call: no wait" "keep few 1" "$(tdd 5000 $T $VA $VU -10800)"
tc_calm 5000
CELL_LAST=4700
# shellcheck disable=SC2086
expect "tc_decide: 300 s after a call" "set -10800 0" "$(tdd $W)"
# ar_decide's holds are call_wait's (the same function).
step_check "ar_decide and tc_decide: both through call_wait" \
	test "$(sed -n '/^ar_decide() {$/,/^}$/p;/^tc_decide() {$/,/^}$/p' "$MODULE/lib/antumbra.sh" | grep -c 'call_wait ')" = 2
# tc_consensus: tor's two answers, read through torctl.
torctl() { cat >/dev/null; printf '%s' "$FAKE_TORCTL"; }
FAKE_TORCTL=$(printf '250 OK\r\n250-consensus/valid-after=2026-12-29 11:00:00\r\n250-consensus/valid-until=2026-12-29 14:00:00\r\n250 OK\r\n')
expect "tc_consensus: both times" "$((T - 3600)) $((T + 7200))" "$(tc_consensus)"
FAKE_TORCTL=$(printf '250 OK\r\n552 Unrecognized key "consensus/valid-after"\r\n')
if tc_consensus >/dev/null; then bad "tc_consensus: an unknown key accepted"; else ok "tc_consensus: an unknown key refused"; fi
FAKE_TORCTL=$(printf '250 OK\r\n551 No consensus available\r\n')
if tc_consensus >/dev/null; then bad "tc_consensus: no consensus accepted"; else ok "tc_consensus: no consensus refused"; fi
FAKE_TORCTL=$(printf '250 OK\r\n250-consensus/valid-after=2026-12-29 11:00:00\r\n250-consensus/valid-until=soon\r\n250 OK\r\n')
if tc_consensus >/dev/null; then bad "tc_consensus: a bad time accepted"; else ok "tc_consensus: a bad time refused"; fi
# tc_step, turn by turn: the fetch, the clock and Android's set-time faked
# (FAKE_CLOCK: the clock at uptime 0; it runs with the uptime tc_step is
# given).
FAKE_CLOCK=$T
FAKE_OUT=
FAKE_SET_FAIL=0
TC_SETS=$LOGDIR/tc-sets
tc_clock() { echo $((FAKE_CLOCK + ${_ts_now:-0})); }
tc_fetch_start() { FETCHES=$((FETCHES + 1)); }
tc_fetch_done() { [ -n "$FAKE_DONE" ] || return 1; printf '%s\n' "$FAKE_OUT"; FAKE_DONE=; }
tc_set() { echo "$1" >>"$TC_SETS"; [ "$FAKE_SET_FAIL" = 0 ]; }
FAKE_TORCTL=$(printf '250 OK\r\n250-consensus/valid-after=2026-12-29 08:00:00\r\n250-consensus/valid-until=2026-12-29 11:00:00\r\n250 OK\r\n')
tc_reset() {
	TC_FOR='' TC_N=0 TC_NEXT=0 TC_RUN='' TC_OFFS='' TC_AT='' TC_BASE='' TC_VA='' TC_VU='' TC_HELD='' TC_TURN=''
	FETCHES=0 FAKE_DONE='' FAKE_SET_FAIL=0
	: >"$TC_SETS"
	: >"$LOGDIR/module.log"
}
sets() { grep -c . "$TC_SETS"; }
tc_reset
tc_calm 100
FAKE_CLOCK=$((T + 10800))
tc_step 100 0 4242
expect "tc_step: tor not ready: no fetch" 0 "$FETCHES"
tc_step 100 1 ''
expect "tc_step: no tor process: no fetch" 0 "$FETCHES"
tc_step 100 1 4242
expect "tc_step: ready: a fetch" "1 100" "$FETCHES $TC_RUN"
tc_step 102 1 4242
expect "tc_step: the fetch running: nothing more" 1 "$FETCHES"
# The answers: the clock 3 hours ahead.
FAKE_OUT=$(printf 'source freedom -10800\nsource reference -10801\nsource software -10799\n')
FAKE_DONE=1
tc_calm 104
tc_step 104 1 4242
expect "tc_step: the fetch done: the clock set back 3 hours" "1 $((T + 104))" "$(sets) $(cat "$TC_SETS")"
if said "time: clock set back by 10800 s over Tor (3 pools agree within 2 s)"; then ok "tc_step: the correction logged"; else bad "tc_step: the correction not logged ($(cat "$LOGDIR/module.log"))"; fi
if grep -q -i 'torproject\|debian\|wikipedia\|eff\.org' "$LOGDIR/module.log"; then bad "tc_step: a server named in the log"; else ok "tc_step: no server named in the log"; fi
expect "tc_step: done for this tor" "4242 x" "$TC_FOR x$TC_OFFS"
expect "tc_step: the turn is marked (the ports are checked again)" 104 "$TC_TURN"
FAKE_CLOCK=$T
tc_step 200 1 4242
tc_step 3000 1 4242
expect "tc_step: nothing more for the same tor" "1 1" "$FETCHES $(sets)"
# A new tor process: checked again; the clock right: not changed.
tc_step 3002 1 4343
FAKE_OUT=$(printf 'source freedom 1\nsource reference 0\nfail software tls\nsource x 2\n')
FAKE_DONE=1
tc_calm 3004
tc_step 3004 1 4343
expect "tc_step: a new tor: checked again, the clock right: not set" "2 1 4343" "$FETCHES $(sets) $TC_FOR"
if said "time: checked over Tor: 3 pools agree within 2 s, the clock is 1 s off; not changed"; then ok "tc_step: 'not changed' logged"; else bad "tc_step: 'not changed' not logged ($(cat "$LOGDIR/module.log"))"; fi
# Too few pools: tried again 10 minutes later, given up after 6 tries.
tc_reset
FAKE_CLOCK=$((T + 10800))
n=0 t=1000
while [ $n -lt 8 ]; do
	tc_calm $t
	tc_step $t 1 5000
	FAKE_OUT=$(printf 'source freedom -10800\nfail reference dns\nfail software connect\n')
	FAKE_DONE=1
	tc_step $((t + 2)) 1 5000
	n=$((n + 1)) t=$((t + 602))
done
expect "tc_step: too few pools: 6 tries, never a change" "6 0 5000" "$FETCHES $(sets) $TC_FOR"
if said "time: not changed: only 1 pools answered (2 failed), 3 needed; tried again in 10 minutes"; then ok "tc_step: too few logged"; else bad "tc_step: too few not logged ($(cat "$LOGDIR/module.log"))"; fi
if said "given up for this connection after 6 tries"; then ok "tc_step: giving up logged"; else bad "tc_step: giving up not logged"; fi
# Disagreement: never a change.
tc_reset
tc_calm 1000
tc_step 1000 1 5000
FAKE_OUT=$(printf 'source freedom -10800\nsource reference 0\nsource software -10800\n')
FAKE_DONE=1
tc_step 1002 1 5000
expect "tc_step: the pools disagree: no change, tried again later" "0 1602" "$(sets) $TC_NEXT"
if said "time: not changed: the pools disagree by 10800 s"; then ok "tc_step: disagreement logged"; else bad "tc_step: disagreement not logged"; fi
# A fetch that never ends.
tc_reset
tc_step 1000 1 5000
tc_step 1100 1 5000
tc_step 1181 1 5000
expect "tc_step: a fetch that never ends: given up, tried again later" "x 1 1781" "x$TC_RUN $TC_N $TC_NEXT"
# A call holds the change; after it and its 5 minutes, the clock is set.
tc_reset
tc_calm 1000
tc_step 1000 1 5000
FAKE_OUT=$(printf 'source freedom -10800\nsource reference -10800\nsource software -10800\n')
FAKE_DONE=1
CL_CALL=1
tc_step 1002 1 5000
tc_calm 1012
CL_CALL=1
tc_step 1012 1 5000
expect "tc_step: during a call: no change, the offsets kept" "0 -10800 -10800 -10800" "$(sets) $TC_OFFS"
expect "tc_step: ... the wait logged once" 1 "$(grep -c 'time: a correction of -10800 s waits: a call is ringing' "$LOGDIR/module.log")"
CL_CALL=0 CELL_LAST=1100 CELL_LOOKED=1200
tc_step 1200 1 5000
expect "tc_step: within 5 minutes after the call: no change" 0 "$(sets)"
CELL_LOOKED=1400
tc_step 1400 1 5000
expect "tc_step: 5 minutes after the call: the clock set" "1 $((T + 1400))" "$(sets) $(cat "$TC_SETS")"
# Emergency callback mode and an emergency sign hold it too.
for h in "CL_CBM=1" "CELL_ECM=true" "CELL_EM_AT=900" "CELL_UNK_AT=900"; do
	tc_reset
	tc_calm 1000
	eval "$h"
	tc_step 1000 1 5000
	FAKE_DONE=1
	tc_step 1002 1 5000
	CELL_LOOKED=1500
	tc_step 1500 1 5000
	expect "tc_step: $h: no change" 0 "$(sets)"
done
# A stale call state: the watch asked for a fresh look.
tc_reset
tc_calm 1000
tc_step 1000 1 5000
FAKE_DONE=1
CELL_LOOKED=900 CELL_LOOK_NEXT=9999
tc_step 1002 1 5000
expect "tc_step: a stale call state: no change, a look asked for" "0 0" "$(sets) $CELL_LOOK_NEXT"
CELL_LOOKED=1004
tc_step 1004 1 5000
expect "tc_step: after the look: the clock set" 1 "$(sets)"
# Offsets kept too long (a long call) or the clock moved since: measured
# again.
tc_reset
tc_calm 1000
tc_step 1000 1 5000
FAKE_DONE=1
CL_CALL=1
tc_step 1002 1 5000
CELL_LOOKED=1903
tc_step 1903 1 5000
expect "tc_step: offsets 15 minutes old: dropped" "x" "x$TC_OFFS"
tc_step 1905 1 5000
expect "tc_step: ... measured again" 2 "$FETCHES"
tc_reset
tc_calm 1000
tc_step 1000 1 5000
FAKE_DONE=1
CL_CALL=1
tc_step 1002 1 5000
FAKE_CLOCK=$((FAKE_CLOCK + 100))
CELL_LOOKED=1010
tc_step 1010 1 5000
expect "tc_step: the clock moved since the measurement: dropped" "0 x" "$(sets) x$TC_OFFS"
FAKE_CLOCK=$((T + 10800))
# Android refuses: tried again later.
tc_reset
tc_calm 1000
tc_step 1000 1 5000
FAKE_DONE=1
FAKE_SET_FAIL=1
tc_step 1002 1 5000
if said "time: not changed: Android refused to set the clock"; then ok "tc_step: a refused set logged"; else bad "tc_step: a refused set not logged"; fi
expect "tc_step: ... tried again later" "1 1602 x" "$TC_N $TC_NEXT x$TC_FOR"
# The consensus's bounds: sources that would put the clock a day back
# (before tor's consensus) are refused.
tc_reset
tc_calm 1000
tc_step 1000 1 5000
FAKE_OUT=$(printf 'source freedom -97200\nsource reference -97200\nsource software -97200\n')
FAKE_DONE=1
tc_step 1002 1 5000
if said "would put the clock before tor's consensus"; then ok "tc_step: a correction before the consensus refused"; else bad "tc_step: a correction before the consensus not refused ($(cat "$LOGDIR/module.log"))"; fi
expect "tc_step: ... no change" 0 "$(sets)"
FAKE_TORCTL=$(printf '250 OK\r\n551 No consensus available\r\n')
tc_reset
tc_calm 1000
tc_step 1000 1 5000
FAKE_OUT=$(printf 'source freedom -10800\nsource reference -10800\nsource software -10800\n')
FAKE_DONE=1
tc_step 1002 1 5000
expect "tc_step: tor's consensus unreadable: no change" 0 "$(sets)"
if tc_step 1004 1 5000; then ok "tc_step: returns 0"; else bad "tc_step: returns non-zero"; fi
# The real pieces: AlarmManager's set-time in milliseconds; the fetch as
# uid 2952 with the module's source file; the step in service.sh's loop.
# shellcheck disable=SC2016 # literal text of lib/antumbra.sh
step_check "tc_set: cmd alarm set-time, in milliseconds" \
	test -n "$(sed -n '/^tc_set() /p' "$MODULE/lib/antumbra.sh" | grep -F '/system/bin/cmd alarm set-time "${1}000"')"
# shellcheck disable=SC2016 # literal text of lib/antumbra.sh
step_check "tc_fetch_start: antumbra-dnsfilter -timecheck as TIME_UID (2952), never tor's or the filter's" \
	test "$TIME_UID:$(sed -n '/^tc_fetch_start() {$/,/^}$/p' "$MODULE/lib/antumbra.sh" | grep -c -F -e 'antumbra-run" -u "$TIME_UID" -g "$TIME_UID" -G "$INET_GID" --' -e '"$BIN/antumbra-dnsfilter" -timecheck "$TC_SOURCES"')" = 2952:2
step_check "the source file is in the module and has three pools" \
	test "$(sed -n 's/^\([a-z0-9_-]*\) [a-z0-9.-]*$/\1/p' "$MODULE/lib/time-sources.conf" | sort -u | grep -c .)" -ge 3
step_check "build-module.sh ships lib/time-sources.conf" grep -q 'time-sources.conf' "$MODULE/build-module.sh"
# shellcheck disable=SC2016 # literal text of service.sh
step_check "service.sh: tc_step after ar_step, before status_write, ready only at 100% over the live firewall" \
	test -n "$(sed -n '/		ar_step "$NOW"/,/^	status_write$/p' "$MODULE/service.sh" | tr '\n' '|' |
		grep -F '[ "$S_TOR_NETWORK" = enabled ] && [ "${S_TOR_BOOTSTRAP:-0}" = 100 ] && [ "$S_FW_STATE" = live ] && _tc_ready=1|		tc_step "$NOW" "$_tc_ready" "$(read_value "$PRIV/tor.pid")"|		[ "$TC_TURN" != "$NOW" ] || ports_check|')"
step_check "settings.conf: network time still to 127.0.0.1" grep -qx 'ntp_server=127.0.0.1' "$MODULE/lib/settings.conf"

echo "  $fails failed"
[ "$fails" -eq 0 ]
