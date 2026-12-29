# shellcheck shell=sh
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Antumbra module: definitions and functions shared by post-fs-data.sh,
# service.sh and uninstall.sh. This file is sourced, never executed; the
# caller sets MODDIR first.
#
# It must run under three shells: Magisk's and KernelSU's busybox ash in
# "standalone" mode (where every command name is a busybox applet unless it
# is called by its full path), Android's mksh (the CI emulator, where the
# scripts are started by hand), and dash, bash and busybox on Linux for the
# tests. So it is plain POSIX sh, and Android's own tools are always called
# by their full path.

# --- Paths and numbers fixed by the shared contract -------------------------

ANTUMBRA_DIR=/data/adb/antumbra
RUN=$ANTUMBRA_DIR/run          # owned by tor (uid 2950); see "Trust" below
STATE=$ANTUMBRA_DIR/state      # root
LISTS=$ANTUMBRA_DIR/lists      # root
LOGDIR=$ANTUMBRA_DIR/log       # root
TOR_UID=2950
DNS_UID=2951
# Android's AID_INET: kernels with the old "paranoid network" check let a
# process open an Internet socket only when it is in this group.
INET_GID=3003
PROVIDER_URI=content://org.antumbra.welcome.state/session
# shellcheck disable=SC2034 # used by service.sh
WELCOME_PKG=org.antumbra.welcome
FW_PROP=antumbra.fw.armed
# The loopback service ports and their owners: tor's TransPort (TCP) and
# DNSPort (UDP), the DNS filter (UDP and TCP) and its status page (TCP).
TRANS_PORT=9040
TOR_DNS_PORT=9053
FILTER_PORT=5335
STATUS_PORT=5380

# --- Paths of this module (not part of the contract) ------------------------

BIN=$MODDIR/bin
TORRC=$MODDIR/etc/torrc
# Root-only state of the module: process IDs, the session record, the
# firewall's lock and recorded hash. Inside STATE, which is root's.
PRIV=$STATE/module
# The firewall keeps its lock and its recorded hash under its ANTUMBRA_DIR
# (in a root-only state/fw since the v0 fixes; in run/ before). The module
# gives it this root-only directory as ANTUMBRA_DIR (see fw()), so neither
# is ever in the tor-owned RUN; 'antumbra-fw status' run by hand (or by CI)
# must be given the same ANTUMBRA_DIR.
FWDIR=$PRIV/fw
# The arm step runs before the runtime tmpfs exists. It gets a directory in
# /dev, which is in RAM, so that its lock never touches flash.
# shellcheck disable=SC2034 # used by post-fs-data.sh and service.sh
ARMDIR=/dev/antumbra-fw
TB=/system/bin/toybox

# Trust: tor insists on owning the directory of its control socket, so
# RUN belongs to uid 2950. A process running as root must never open, write
# or follow a path inside RUN, because tor could have replaced it with a
# symbolic link to any file. Everything the module does in RUN (reading the
# control cookie, talking to the socket, writing status.json) is done by a
# helper process running as uid 2950 itself, which gains nothing from such a
# link. LOGDIR, STATE and LISTS belong to root and nothing else can write
# them.

# --- Logging -----------------------------------------------------------------

LOG_TAG=${LOG_TAG:-antumbra}

# log MESSAGE: append one line to log/module.log (in RAM). Messages never
# contain bridge lines, session IDs or addresses.
log() {
	_lg_t=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)
	if [ -d "$LOGDIR" ] && [ ! -L "$LOGDIR/module.log" ]; then
		printf '%s %s: %s\n' "$_lg_t" "$LOG_TAG" "$*" >>"$LOGDIR/module.log" 2>/dev/null && return 0
	fi
	printf '%s %s: %s\n' "$_lg_t" "$LOG_TAG" "$*" >&2
}

# --- Small helpers ------------------------------------------------------------

# write_value FILE VALUE: write VALUE to a sysctl or sysfs file if it exists.
write_value() {
	[ -e "$1" ] || return 1
	printf '%s\n' "$2" >"$1" 2>/dev/null
}

# read_value FILE: print the first line of FILE (empty if unreadable).
read_value() {
	_rv=
	[ -r "$1" ] && IFS= read -r _rv <"$1" 2>/dev/null
	printf '%s' "$_rv"
}

# uptime_s: print whole seconds since boot. Schedules use this monotonic
# clock, never the wall clock: network time is off, so the clock is set by
# hand (or by Welcome) for tor, and a clock set back by D seconds would
# delay every check and restart by D.
uptime_s() {
	_us=
	read -r _us _ </proc/uptime 2>/dev/null
	_us=${_us%%.*}
	case $_us in '' | *[!0-9]*) _us=0 ;; esac
	printf '%s\n' "$_us"
}

# is_lineage, is_emulator: what kind of Android this is.
is_lineage() { [ -n "$(getprop ro.lineage.version 2>/dev/null)" ]; }
is_emulator() {
	[ "$(getprop ro.boot.qemu 2>/dev/null)" = 1 ] ||
		[ "$(getprop ro.kernel.qemu 2>/dev/null)" = 1 ] ||
		[ "$(getprop ro.hardware 2>/dev/null)" = ranchu ]
}

# getprop is not a busybox applet, so it is found in /system/bin through
# PATH in every shell. resetprop exists only under Magisk and KernelSU.
have_resetprop() { command -v resetprop >/dev/null 2>&1; }

# prop_set NAME VALUE and prop_clear NAME: set or remove a system property.
# Under Magisk and KernelSU this is 'resetprop -n', which skips init's
# property triggers; plain setprop would deadlock in post-fs-data. The CI
# emulator has no resetprop; there the module's scripts are started by hand
# after boot from adb's root shell, whose SELinux domain (su) is permissive
# on debug builds, so init accepts setprop for this property.
prop_set() {
	if have_resetprop; then
		resetprop -n "$1" "$2"
	else
		setprop "$1" "$2"
	fi
}
prop_clear() {
	if have_resetprop; then
		resetprop --delete "$1" >/dev/null 2>&1
		[ -z "$(getprop "$1" 2>/dev/null)" ] || resetprop -n "$1" ''
	elif [ -n "$(getprop "$1" 2>/dev/null)" ]; then
		setprop "$1" '' 2>/dev/null
	fi
	return 0
}

# --- Wi-Fi calling and video calling off (MOD7) --------------------------------------
#
# Android's ImsManager reads these properties as a force-on only: 1, in the
# per-slot form NAME<slot> or the plain NAME, makes the feature available
# whatever the device and the carrier say; 0 or no value leaves it to the
# device's config_device_wfc_ims_available and config_device_vt_available
# (both false on this phone; LineageOS's overlay sets only the unused
# config_carrier_wfc_ims_available) and the carrier. LineageOS for this
# phone sets wfc, vt and volte to 1 in /system_ext/etc/build.prop. The
# module sets the first two to 0 in memory only (prop_set: resetprop -n,
# never -p), so nothing reaches /data/property and a boot without the
# module is LineageOS's own. persist.dbg.volte_avail_ovr, which VoLTE on
# this phone depends on, is never touched, nor any per-slot form of it.
IMS_OFF_PROPS='persist.dbg.wfc_avail_ovr persist.dbg.vt_avail_ovr'
IMS_OFF_SLOTS='0 1'
# shellcheck disable=SC2034 # used by post-fs-data.sh, service.sh and uninstall.sh
IMS_OFF_RECORD=$PRIV/ims-off.orig

# ims_off_names: the properties ims_off sets, one per line: the two, and
# each per-slot form that has a value now.
ims_off_names() {
	for _io_p in $IMS_OFF_PROPS; do
		printf '%s\n' "$_io_p"
		for _io_s in $IMS_OFF_SLOTS; do
			[ -z "$(getprop "$_io_p$_io_s" 2>/dev/null)" ] || printf '%s\n' "$_io_p$_io_s"
		done
	done
}

# ims_off_due: print each of ims_off_names that does not read 0; return 1
# when there is none (ims_off would write nothing).
ims_off_due() {
	_io_due=1
	for _io_p in $(ims_off_names); do
		[ "$(getprop "$_io_p" 2>/dev/null)" = 0 ] && continue
		printf '%s\n' "$_io_p"
		_io_due=0
	done
	return "$_io_due"
}

# ims_off [RECORD]: set each of ims_off_names to 0 where it does not read 0.
# With RECORD, a file that does not exist yet, first writes NAME=VALUE for
# each (an empty VALUE: none), what uninstall.sh puts back while Android
# runs; an existing record is kept (the first of the boot). Only
# post-fs-data.sh passes RECORD, so a record never holds the module's own
# 0s. Prints each name it set; returns 1 if one still does not read 0.
ims_off() {
	_io_names=$(ims_off_names)
	if [ -n "${1-}" ] && [ ! -e "$1" ]; then
		for _io_p in $_io_names; do
			printf '%s=%s\n' "$_io_p" "$(getprop "$_io_p" 2>/dev/null)"
		done >"$1.new" && mv -f "$1.new" "$1"
	fi
	_io_rc=0
	for _io_p in $_io_names; do
		[ "$(getprop "$_io_p" 2>/dev/null)" = 0 ] && continue
		prop_set "$_io_p" 0 >/dev/null 2>&1
		printf '%s\n' "$_io_p"
		[ "$(getprop "$_io_p" 2>/dev/null)" = 0 ] || _io_rc=1
	done
	return "$_io_rc"
}

# ims_off_restore RECORD: put back the values ims_off recorded (none: the
# property removed). Only the wfc and vt names and their per-slot forms,
# with a value of digits or none, are taken; any other line is skipped.
ims_off_restore() {
	[ -f "$1" ] || return 0
	while IFS= read -r _io_l || [ -n "$_io_l" ]; do
		_io_p=${_io_l%%=*}
		_io_v=${_io_l#*=}
		case $_io_p in
		persist.dbg.wfc_avail_ovr | persist.dbg.wfc_avail_ovr[01] | persist.dbg.vt_avail_ovr | persist.dbg.vt_avail_ovr[01]) ;;
		*) continue ;;
		esac
		case $_io_v in *[!0-9]*) continue ;; esac
		if [ -n "$_io_v" ]; then
			prop_set "$_io_p" "$_io_v" >/dev/null 2>&1
		else
			prop_clear "$_io_p"
		fi
	done <"$1"
	return 0
}

# --- The firewall ---------------------------------------------------------------

# fw COMMAND: run antumbra-fw (arm, apply, status, flush) with the module's
# file locations. ANTUMBRA_DIR is the firewall's own root-only directory, so
# its lock and recorded hash are never in the tor-owned RUN; the three
# input files are named explicitly. The DoH list in LISTS (an update) wins
# over the copy shipped in the module.
fw() {
	_fw_doh=$MODDIR/lists/doh-ipv4.txt
	[ -f "$LISTS/doh-ipv4.txt" ] && _fw_doh=$LISTS/doh-ipv4.txt
	_fw_nflog=
	[ "${1-}" != apply ] || _fw_nflog=$(nflog_group)
	ANTUMBRA_DIR=$FWDIR \
		ANTUMBRA_FW_EXEMPT=$STATE/fw-exempt.conf \
		ANTUMBRA_FW_RELAYS=$STATE/fw-relays.conf \
		ANTUMBRA_FW_DOH=$_fw_doh \
		ANTUMBRA_FW_NFLOG_GROUP=$_fw_nflog \
		"$BIN/antumbra-fw" "$@"
}

# PH3's NFLOG opt-in (MOD10): the firewall copies the packets it refuses or
# drops, and the first packet of each connection it passes into Tor, to an
# NFLOG group (rate-limited to 20 a second per rule; antumbra-fw's nflog())
# only when ANTUMBRA_FW_NFLOG_GROUP names one, and the module names one
# only when the owner wrote it, by hand, into this root-only file, for the
# measurement on the phone (README, "PH3's measuring kit"). NFLOG adds no
# verdict: what passes and what is refused stay the same. Only a process
# with CAP_NET_ADMIN can listen to a group; with no listener the kernel
# drops the copies. As installed there is no file and no NFLOG rule.
NFLOG_FILE=/data/adb/antumbra-nflog

# nflog_group: the group in NFLOG_FILE (1 to 65535, decimal, the first
# line exactly) when the file is a regular file of root's that neither its
# group nor others may write (cell_gate_owner_ok); nothing otherwise. Read
# at each 'apply' (at boot, and when the module loads the rule set again).
nflog_group() {
	[ -f "$NFLOG_FILE" ] && [ ! -L "$NFLOG_FILE" ] && cell_gate_owner_ok "$NFLOG_FILE" || return 0
	_ng=$(read_value "$NFLOG_FILE")
	case $_ng in '' | 0* | *[!0-9]* | ??????*) return 0 ;; esac
	[ "$_ng" -le 65535 ] || return 0
	echo "$_ng"
}

# fw_state: print the firewall's state as 'status' reports it (live, armed,
# partial, open), or "open" if it says nothing.
fw_state() {
	_fs=$(fw status 2>/dev/null | sed -n 's/^state=//p')
	printf '%s\n' "${_fs:-open}"
}

# fw_unpublish REASON: remove the property and go back to the armed state.
fw_unpublish() {
	prop_clear "$FW_PROP"
	fw flush >/dev/null 2>>"$LOGDIR/firewall.log"
	log "firewall: back to armed: $1"
}

# fw_publish: run 'apply', check the result with 'status', and only then
# publish the first 16 hex digits of the rule-set hash as antumbra.fw.armed.
# On any failure the firewall is back in its armed state (no network at
# all) and the property is removed. Prints the hash prefix; returns 0 only
# when the full rule set is live. While another uid holds one of the
# service ports (listeners_ok), the full rule set would send traffic to it,
# so it is not loaded at all, or taken back at once.
fw_publish() {
	if ! listeners_ok; then
		fw_unpublish "$PORTS_BAD"
		return 1
	fi
	_fp_hash=$(fw apply 2>>"$LOGDIR/firewall.log") || {
		log "firewall: apply failed; the network stays closed"
		prop_clear "$FW_PROP"
		return 1
	}
	case $_fp_hash in
	*[!0-9a-f]* | '') _fp_hash=bad ;;
	esac
	case ${#_fp_hash} in
	64) ;;
	*)
		log "firewall: apply printed no hash"
		fw flush >/dev/null 2>>"$LOGDIR/firewall.log"
		prop_clear "$FW_PROP"
		return 1
		;;
	esac
	_fp_status=$(fw status 2>>"$LOGDIR/firewall.log")
	_fp_rc=$?
	_fp_live=$(printf '%s\n' "$_fp_status" | sed -n 's/^hash=//p')
	if [ "$_fp_rc" -ne 0 ] || [ "$_fp_live" != "$_fp_hash" ]; then
		log "firewall: rule set not live after apply (status $_fp_rc); back to armed"
		fw flush >/dev/null 2>>"$LOGDIR/firewall.log"
		prop_clear "$FW_PROP"
		return 1
	fi
	# A port taken while 'apply' ran.
	if ! listeners_ok; then
		fw_unpublish "$PORTS_BAD"
		return 1
	fi
	_fp_prefix=$(printf '%s' "$_fp_hash" | cut -c1-16)
	prop_set "$FW_PROP" "$_fp_prefix" || {
		log "firewall: live, but the property could not be set"
		return 1
	}
	printf '%s\n' "$_fp_prefix"
}

# --- Starting programs as their own users -------------------------------------

# as_user UID [OPTIONS] -- PROGRAM ARGS...: run PROGRAM as UID, with GID
# equal to UID, the Internet group and no capabilities. OPTIONS are
# antumbra-run's -s, -d DIR and -e NAME=VALUE (see helper/antumbra-run.c).
as_user() {
	_au_uid=$1
	shift
	"$BIN/antumbra-run" -u "$_au_uid" -g "$_au_uid" -G "$INET_GID" "$@"
}

# pid_alive PIDFILE UID: true if the process in PIDFILE runs and belongs to
# UID (so a recycled process ID is not mistaken for ours).
pid_alive() {
	_pa_pid=$(read_value "$1")
	case $_pa_pid in '' | *[!0-9]*) return 1 ;; esac
	kill -0 "$_pa_pid" 2>/dev/null || return 1
	_pa_uid=$(sed -n 's/^Uid:[[:space:]]*\([0-9]*\).*/\1/p' "/proc/$_pa_pid/status" 2>/dev/null)
	[ "$_pa_uid" = "$2" ]
}

# --- Who holds the service ports -------------------------------------------------
#
# The firewall sends every app's TCP to 127.0.0.1:9040 and every DNS query
# to 127.0.0.1:5335, and lets apps reach 5380. Only tor (2950) may listen on
# 9040 and 9053, and only the filter (2951) on 5335 and 5380. But tor holds
# no TransPort or DNSPort while its network is off (before Start, in an
# offline session, while it restarts), and the filter's ports are free while
# it restarts: then any app can bind them. The firewall drops the answers
# of a socket that is not the owner's (ANTUMBRA_SQUAT), but cannot stop it
# from receiving: a TCP squatter gets the SYNs, a UDP one every query and
# its name. So the module checks, before it loads the full rule set, at
# every turn of its loop and before tor's network goes on, that each of
# these ports is free or held by its owner. Otherwise it goes back to the
# armed state (no redirect, nothing leaves) until the port is free again.
#
# Sockets that can receive what is sent to 127.0.0.1 count: bound to
# 127.0.0.1, 0.0.0.0, :: or ::ffff:127.0.0.1. TCP in LISTEN (state 0A):
# 9040, 9053, 5335, 5380. UDP in any state: 9053, 5335. /proc/net prints
# addresses and ports in hex, IPv4 addresses in host (little-endian) order.
PROC_NET=${PROC_NET:-/proc/net}

# ports_bad: print "PORT/PROTO held by uid UID" for every such socket that
# is not its owner's, one per line. Prints nothing when all is well.
ports_bad() {
	if [ ! -r "$PROC_NET/tcp" ]; then
		echo "$PROC_NET/tcp is unreadable"
		return 0
	fi
	for _pb_f in tcp tcp6 udp udp6; do
		[ -r "$PROC_NET/$_pb_f" ] || continue
		grep -E ':(2350|235D|14D7|1504) ' "$PROC_NET/$_pb_f" 2>/dev/null |
			while read -r _ _pb_loc _ _pb_st _ _ _ _pb_uid _; do
				case ${_pb_loc%:*} in
				0100007F | 00000000 | 00000000000000000000000000000000 | 0000000000000000FFFF00000100007F) ;;
				*) continue ;;
				esac
				case ${_pb_f%6}:${_pb_loc##*:} in
				tcp:2350) _pb_p=$TRANS_PORT/tcp _pb_want=$TOR_UID ;;
				tcp:235D) _pb_p=$TOR_DNS_PORT/tcp _pb_want=$TOR_UID ;;
				tcp:14D7) _pb_p=$FILTER_PORT/tcp _pb_want=$DNS_UID ;;
				tcp:1504) _pb_p=$STATUS_PORT/tcp _pb_want=$DNS_UID ;;
				udp:235D) _pb_p=$TOR_DNS_PORT/udp _pb_want=$TOR_UID ;;
				udp:14D7) _pb_p=$FILTER_PORT/udp _pb_want=$DNS_UID ;;
				*) continue ;;
				esac
				# TCP: listeners only. Accepted connections are the
				# listener's, and a TIME_WAIT entry shows uid 0.
				case ${_pb_f%6}:$_pb_st in tcp:0A | udp:*) ;; *) continue ;; esac
				[ "$_pb_uid" = "$_pb_want" ] || echo "$_pb_p held by uid $_pb_uid"
			done
	done
}

# listeners_ok: true if no other uid holds a service port. Sets PORTS_BAD
# to what is wrong (empty when all is well).
listeners_ok() {
	PORTS_BAD=$(ports_bad | sort -u | tr '\n' ';' | sed 's/;$//; s/;/; /g')
	[ -z "$PORTS_BAD" ]
}

# start_dnsfilter: start the DNS filter as uid 2951. It takes the first
# list that loads: an updated list in LISTS, else the one in the module. It
# refuses to run as root or with capabilities, and fails closed.
start_dnsfilter() {
	[ -x "$BIN/antumbra-dnsfilter" ] || {
		log "dnsfilter: binary missing; DNS stays off"
		return 1
	}
	set -- -list "$LISTS/dnsfilter.list" -list "$MODDIR/lists/dnsfilter.list"
	# The CI's switch, honoured on the emulator only, never on a phone: log
	# every query name, and show the status page's counters live
	# (ci/README.md, "debug.antumbra.log_queries").
	if is_emulator && [ "$(getprop debug.antumbra.log_queries 2>/dev/null)" = 1 ]; then
		set -- "$@" -debug-log-queries -status-refresh 0
		log "dnsfilter: emulator test mode: query names are logged"
	fi
	# The helper itself is put in the background (not a shell function
	# around it), so that $! is the process ID of the filter: antumbra-run
	# replaces itself with the program.
	"$BIN/antumbra-run" -u "$DNS_UID" -g "$DNS_UID" -G "$INET_GID" -s -- \
		"$BIN/antumbra-dnsfilter" "$@" \
		</dev/null >>"$LOGDIR/dnsfilter.log" 2>&1 &
	echo $! >"$PRIV/dnsfilter.pid"
	log "dnsfilter: started (pid $!)"
}

# start_tor: start tor as uid 2950 with the module's torrc. The torrc keeps
# the network off (DisableNetwork 1) until the module says otherwise over
# the control socket. tor writes its own log, log/tor.log, which root
# creates here so that it is a plain file in a root-owned directory.
start_tor() {
	if [ ! -x "$BIN/tor" ] || [ ! -r "$TORRC" ]; then
		log "tor: binary or torrc missing"
		return 1
	fi
	if [ ! -f "$LOGDIR/tor.log" ] || [ -L "$LOGDIR/tor.log" ]; then
		rm -f "$LOGDIR/tor.log"
		: >"$LOGDIR/tor.log"
	fi
	chown "$TOR_UID:$TOR_UID" "$LOGDIR/tor.log"
	chmod 0600 "$LOGDIR/tor.log"
	"$BIN/antumbra-run" -u "$TOR_UID" -g "$TOR_UID" -G "$INET_GID" -s -d "$STATE/tor" \
		-e "HOME=$STATE/tor" -- "$BIN/tor" -f "$TORRC" \
		</dev/null >>"$LOGDIR/tor.stderr" 2>&1 &
	echo $! >"$PRIV/tor.pid"
	log "tor: started (pid $!)"
}

# --- tor's control socket --------------------------------------------------------

# torctl: send the control commands on standard input (one per line) to
# tor, after AUTHENTICATE and before QUIT, and print tor's replies. It runs
# lib/torctl.sh as uid 2950, which reads the cookie and connects to the
# socket; root never touches either (see "Trust" above).
torctl() {
	as_user "$TOR_UID" -- /system/bin/sh "$MODDIR/lib/torctl.sh" \
		"$RUN/tor-control.authcookie" "$RUN/tor-control.sock" 2>>"$LOGDIR/module.log"
}

# torctl_ok REPLIES COUNT: true if REPLIES holds COUNT+1 final reply lines
# (AUTHENTICATE plus COUNT commands) and every one is "250". The final
# QUIT reply may be missing if tor closed first; it is not counted.
torctl_ok() {
	_to_codes=$(printf '%s\n' "$1" | tr -d '\r' | sed -n 's/^\([0-9][0-9][0-9]\) .*/\1/p' | head -n "$(($2 + 1))")
	_to_n=0
	for _to_c in $_to_codes; do
		[ "$_to_c" = 250 ] || return 1
		_to_n=$((_to_n + 1))
	done
	[ "$_to_n" -eq $(($2 + 1)) ]
}

# tor_ready: true if tor runs and answers on its control socket now. It
# does not wait: service.sh asks again at its next turn (2 seconds later),
# so that the firewall and port checks never wait behind tor. One call is
# bounded by torctl.sh (at most 5 s after the commands are sent, 10 s in
# all).
tor_ready() {
	pid_alive "$PRIV/tor.pid" "$TOR_UID" || return 1
	_tr_out=$(printf 'GETINFO version\r\n' | torctl)
	torctl_ok "$_tr_out" 1
}

# tor_bootstrap: print "PROGRESS<TAB>SUMMARY" from tor's bootstrap phase.
# The summary is reduced to letters, digits, spaces and a little
# punctuation, so it can go into JSON as it is.
tor_bootstrap() {
	_tb_out=$(printf 'GETINFO status/bootstrap-phase\r\n' | torctl)
	torctl_ok "$_tb_out" 1 || return 1
	_tb_line=$(printf '%s\n' "$_tb_out" | tr -d '\r' | sed -n 's/^250-status\/bootstrap-phase=//p' | head -n 1)
	_tb_p=$(printf '%s\n' "$_tb_line" | sed -n 's/.* PROGRESS=\([0-9]*\).*/\1/p')
	_tb_s=$(printf '%s\n' "$_tb_line" | sed -n 's/.* SUMMARY="\([^"]*\)".*/\1/p' | tr -cd 'A-Za-z0-9 .,:;()/-' | cut -c1-120)
	case $_tb_p in '' | *[!0-9]*) return 1 ;; esac
	printf '%s\t%s\n' "$_tb_p" "$_tb_s"
}

# --- Bridge lines ---------------------------------------------------------------

# bridges_check FILE: check the bridge lines in FILE (one per line, as
# Welcome stores them) before any of them reaches tor's control protocol.
# The rules repeat Welcome's (Bridges.kt): at most 20 lines of at most 600
# printable ASCII characters without '"' or '\'; the first word is a
# transport from PT_TRANSPORTS or an IPv4 address with a port; obfs4 lines
# have an IPv4 address with a port; a fingerprint is 40 hex digits. A word
# ending in ',' is refused: it would mean that the provider sent more
# columns than were asked for. Prints "plain" or "pt"; returns 1 and prints
# the reason on any problem.
bridges_check() {
	_bc_n=0
	_bc_kind=plain
	while IFS= read -r _bc_line || [ -n "$_bc_line" ]; do
		[ -n "$_bc_line" ] || continue
		_bc_n=$((_bc_n + 1))
		[ "$_bc_n" -le 20 ] || {
			echo "more than 20 bridges"
			return 1
		}
		[ "${#_bc_line}" -le 600 ] || {
			echo "bridge $_bc_n is too long"
			return 1
		}
		case $_bc_line in
		*[!\ -~]* | *\"* | *\\* | ' '* | *' ' | *'  '*)
			echo "bridge $_bc_n has characters that are not allowed"
			return 1
			;;
		esac
		set -f
		# shellcheck disable=SC2086 # split the line into words on purpose
		set -- $_bc_line
		set +f
		for _bc_w in "$@"; do
			case $_bc_w in *,)
				echo "bridge $_bc_n is not a single bridge line"
				return 1
				;;
			esac
		done
		# What this line's type needs: an IPv4 address that tor connects
		# to (plain bridges and obfs4), and the argument without which the
		# transport cannot work. webtunnel and meek_lite connect to the
		# server in url=; their address is a placeholder.
		_bc_addr=
		_bc_arg=
		case $1 in
		[0-9]*)
			_bc_addr=$1
			shift
			;;
		obfs4)
			_bc_kind=pt
			_bc_addr=${2-none}
			_bc_arg=cert=
			shift
			[ $# -gt 0 ] && shift
			;;
		webtunnel | meek_lite)
			_bc_kind=pt
			_bc_arg=url=
			shift
			[ $# -gt 0 ] && shift
			;;
		*)
			echo "bridge $_bc_n has an unknown type"
			return 1
			;;
		esac
		if [ -n "$_bc_addr" ]; then
			ipv4_port "$_bc_addr" || {
				echo "bridge $_bc_n needs an IPv4 address with a port"
				return 1
			}
		fi
		if [ -n "$_bc_arg" ]; then
			_bc_found=0
			for _bc_w in "$@"; do
				case $_bc_w in "$_bc_arg"?*) _bc_found=1 ;; esac
			done
			[ "$_bc_found" = 1 ] || {
				echo "bridge $_bc_n lacks ${_bc_arg%=}="
				return 1
			}
		fi
		case ${1-} in
		*=* | '') ;;
		*)
			case $1 in
			*[!0-9A-Fa-f]*)
				echo "bridge $_bc_n has a bad fingerprint"
				return 1
				;;
			esac
			[ "${#1}" -eq 40 ] || {
				echo "bridge $_bc_n has a bad fingerprint"
				return 1
			}
			;;
		esac
	done <"$1"
	[ "$_bc_n" -gt 0 ] || {
		echo "no bridges"
		return 1
	}
	echo "$_bc_kind"
}

# ipv4_port TEXT: true for "a.b.c.d:port" with every part in range.
ipv4_port() {
	_ip_host=${1%:*}
	_ip_port=${1##*:}
	[ "$_ip_host" != "$1" ] || return 1
	case $_ip_port in '' | *[!0-9]* | ??????*) return 1 ;; esac
	[ "$_ip_port" -ge 1 ] && [ "$_ip_port" -le 65535 ] || return 1
	_ip_old=$IFS
	IFS=.
	set -f
	# shellcheck disable=SC2086 # split on dots on purpose
	set -- $_ip_host
	set +f
	IFS=$_ip_old
	[ $# -eq 4 ] || return 1
	for _ip_o in "$@"; do
		case $_ip_o in '' | *[!0-9]* | ????*) return 1 ;; esac
		[ "$_ip_o" -le 255 ] || return 1
	done
}

# --- Welcome's provider ------------------------------------------------------------

# welcome_query PROJECTION: print Welcome's row with the columns named in
# PROJECTION (separated by ':'). 'content' starts a Java process, so this
# takes about a second.
welcome_query() {
	/system/bin/content query --user 0 --uri "$PROVIDER_URI" --projection "$1" 2>/dev/null
}

# welcome_row: Welcome's row with the columns session_read reads
# (WELCOME_COLUMNS, the cell column last). Prints the row and returns 0;
# returns 2, printing nothing, when Welcome answered that it has no "cell"
# column (a Welcome from before WEL8: 'content' prints the provider's
# "IllegalArgumentException: Unknown column: cell" on standard error and
# exits 0); returns 1 for any other answer without a row (Welcome not
# started yet, a Java start that failed): the module then keeps waiting,
# so a passing failure never makes a Phone-mode session keep the radio off.
WELCOME_COLUMNS=started:tor_mode:mac:session_id:cell
welcome_row() {
	/system/bin/content query --user 0 --uri "$PROVIDER_URI" --projection "$WELCOME_COLUMNS" 2>&1 | welcome_row_pick
}

# welcome_row_pick: welcome_row's answer from what 'content' printed
# (standard output and error, on standard input).
welcome_row_pick() {
	_wr=$(cat)
	_wr_row=$(printf '%s\n' "$_wr" | sed -n '/^Row: 0 /{p;q;}')
	if [ -n "$_wr_row" ]; then
		printf '%s\n' "$_wr_row"
		return 0
	fi
	printf '%s\n' "$_wr" | tr -d '\r' | grep -q -x 'java.lang.IllegalArgumentException: Unknown column: cell' && return 2
	return 1
}

# welcome_is_owner: true if Welcome (org.antumbra.welcome) is the device
# owner. Any app could declare the provider's authority while Welcome is
# not installed (before it is installed, or if it were ever removed) and
# answer started=1 with bridges of its choosing. A device owner cannot be
# uninstalled, and an authority belongs to one package only, so while
# Welcome is the device owner the authority is Welcome's. The device owner
# is set by the person over adb at installation (docs/install.md); no app
# can make itself one afterwards.
welcome_is_owner() {
	/system/bin/cmd device_policy list-owners 2>/dev/null |
		grep -q '^User  *0: admin=org\.antumbra\.welcome/[^,]*,DeviceOwner'
}

# row_get ROW COLUMN: the value of COLUMN in a 'content query' row. Only
# for columns whose values never contain ", " (all but bridges).
row_get() {
	printf '%s\n' "$1" | sed -n "1{/^Row: 0 /!d;s/^Row: 0 /, /;s/.*, $2=\\([^,]*\\).*/\\1/p;}"
}

# --- Settings ------------------------------------------------------------------------

# The Settings.Global values are listed, with the reason for each, in
# lib/settings.conf.
SETTINGS_CONF=$MODDIR/lib/settings.conf

settings_put() { /system/bin/settings put global "$1" "$2" >/dev/null 2>&1; }

# settings_apply: set every value in settings.conf; "lineage:" lines only on
# LineageOS, "phone:" lines everywhere but the emulator, "cell:" lines
# never (the cell radio's code sets them when the time is right). Prints the
# keys that could not be set.
settings_apply() {
	_sa_lineage=0
	is_lineage && _sa_lineage=1
	_sa_phone=1
	is_emulator && _sa_phone=0
	while IFS= read -r _sa_line || [ -n "$_sa_line" ]; do
		case $_sa_line in '' | '#'* | cell:*) continue ;; esac
		case $_sa_line in
		lineage:*)
			[ "$_sa_lineage" = 1 ] || continue
			_sa_line=${_sa_line#lineage:}
			;;
		phone:*)
			[ "$_sa_phone" = 1 ] || continue
			_sa_line=${_sa_line#phone:}
			;;
		esac
		settings_put "${_sa_line%%=*}" "${_sa_line#*=}" || printf ' %s' "${_sa_line%%=*}"
	done <"$SETTINGS_CONF"
}

# settings_list: every Settings.Global value, "KEY=VALUE" per line.
settings_list() { /system/bin/settings list global 2>/dev/null; }

# setting_get KEY: print a Settings.Global value (empty when unset).
# Returns 1 if the settings provider does not answer.
setting_get() {
	_sg=$(/system/bin/settings get global "$1" 2>/dev/null) || return 1
	[ "$_sg" = null ] && _sg=
	printf '%s\n' "$_sg"
}

# mobile_data_off: mobile data off for every SIM Android knows, now and at
# the next start. Android stores the choice per subscription
# (Settings.Global mobile_data<subId> in dual-SIM mode; the hotdog has two
# slots; mobile_data with one; GlobalSettingsHelper in Android 16)
# and reads it when the SIM comes up, so it holds on a start without the
# module too. A SIM Android has never seen has no value yet and starts
# with mobile data on (ro.com.android.mobiledata, default true): that gap
# is in README, "Known gaps"; the cell radio's watch runs this again as
# soon as a SIM's state changes, and before the module switches the radio
# on. 'cmd phone data disable' switches it off now on the default data
# SIM. On the emulator too: CI switches its simulated mobile data off
# itself, and a start without the module must find it stored off there as
# well.
mobile_data_off() {
	_md_ids=$({
		settings_list | sed -n 's/^mobile_data\([0-9][0-9]*\)=.*/\1/p'
		/system/bin/content query --uri content://telephony/siminfo --projection _id 2>/dev/null |
			sed -n 's/^Row: [0-9]* _id=\([0-9][0-9]*\)$/\1/p'
	} | sort -u)
	for _md_id in $_md_ids; do
		settings_put "mobile_data$_md_id" 0
	done
	/system/bin/cmd phone data disable >/dev/null 2>&1
	# A session whose Internet is mobile data switches it on again
	# (cell_data_step).
	CELL_DATA_ON=0
	return 0
}

# mobile_data_on: mobile data on for the default data SIM ('cmd phone data
# enable': the person's switch in Settings, as Android stores it). Only for
# a session whose Internet is mobile data, over a live firewall
# (cell_data_step).
mobile_data_on() { /system/bin/cmd phone data enable >/dev/null 2>&1; }

# wifi_off, bluetooth_off: switch them off now (root may do so in any
# state, airplane mode included).
wifi_off() { /system/bin/cmd wifi set-wifi-enabled disabled >/dev/null 2>&1; }
bluetooth_off() { /system/bin/cmd bluetooth_manager disable >/dev/null 2>&1; }

# radios_off_now: the part of the fail-safe that never waits: Wi-Fi off and
# mobile data off. Used only when the firewall cannot be put in place and
# the network may be open. The cell radio and Bluetooth follow in
# cell_step, once no call holds them.
radios_off_now() {
	wifi_off
	mobile_data_off
}

# framework_ready: true once boot has completed and the settings provider
# answers.
framework_ready() {
	[ "$(getprop sys.boot_completed 2>/dev/null)" = 1 ] &&
		/system/bin/settings get global airplane_mode_on >/dev/null 2>&1
}

# --- The look (UI2) ------------------------------------------------------------------
#
# The system UI, the launcher and Settings take Antumbra's Material You
# palette in every session, the way Android's own "Wallpaper & style"
# picker sets a preset colour: one value per Android user,
# Settings.Secure theme_customization_overlay_packages, a JSON object whose
# keys and values are those SystemUI reads (ThemeOverlayController and
# ThemeOverlayApplier, frameworks/base packages/SystemUI, android16-release
# and android17-release alike): "system_palette" a colour as RRGGBB (parsed
# with Color.parseColor after a "#" is put in front), "accent_color" the
# same, "theme_style" TONAL_SPOT (ThemeStyle.valueOf; an unknown style
# falls back to TONAL_SPOT), and "color_source" preset, so that a new
# wallpaper does not replace the colour (SystemUI rewrites the value from
# the wallpaper only when the source is not "preset"). SystemUI watches the
# value for every user and applies it at once for the current user, once
# that user's setup is complete (else when it completes); for another user,
# when Android switches to it. Light or dark stays as the system is set
# (ui_night_mode is never written). A device owner cannot write the key
# (DevicePolicyManager.setSecureSetting allows only a short list in
# DevicePolicyManagerService, which does not include it), so the module
# does, as root, for the user in the foreground: user 0 now, each
# session's throwaway user once sessions run in one (AM1). The colour is
# Welcome's SEED (welcome/.../ui/Theme.kt), so Welcome and the system agree;
# Welcome's dynamic colour then reads this palette too.
#
# Kept as it is: a value with a preset colour already (Antumbra's, or one
# the person chose), with any key outside the colour keys SystemUI itself
# writes (a font, icon or shape choice), or one that is not a JSON object.
# Written: no value, or a value from the wallpaper's colours alone. A write
# that fails is tried twice more, 30 seconds apart, then left for that user
# until the next start; nothing else depends on it. The log names the user
# number only, never the value.
LOOK_SEED=4D2C9E
LOOK_KEY=theme_customization_overlay_packages
LOOK_USER=    # the foreground user last seen
LOOK_DONE=    # the user whose value was handled (written, kept, or given up)
LOOK_TRIES=0  # attempts for LOOK_USER
LOOK_NEXT=0   # when to look at the foreground user again (uptime)
LOOK_TURN=    # the turn (NOW) in which the settings provider was asked

# look_json: the value the module writes.
look_json() {
	printf '{"android.theme.customization.system_palette":"%s","android.theme.customization.accent_color":"%s","android.theme.customization.theme_style":"TONAL_SPOT","android.theme.customization.color_source":"preset"}\n' \
		"$LOOK_SEED" "$LOOK_SEED"
}

# look_user_ok ID: true for an Android user number (digits, 1 to 6 of them).
look_user_ok() {
	case $1 in '' | *[!0-9]*) return 1 ;; esac
	[ "${#1}" -le 6 ]
}

# look_current_user: the user in the foreground, as ActivityManager says.
look_current_user() {
	$TB timeout 5 /system/bin/cmd activity get-current-user 2>/dev/null | tr -d '\r'
}

# look_get USER: that user's value (empty when unset). Returns 1 if the
# settings provider does not answer.
look_get() {
	_lg_v=$($TB timeout 10 /system/bin/settings --user "$1" get secure "$LOOK_KEY" 2>/dev/null) || return 1
	[ "$_lg_v" = null ] && _lg_v=
	printf '%s\n' "$_lg_v"
}

# look_put USER VALUE
look_put() {
	$TB timeout 10 /system/bin/settings --user "$1" put secure "$LOOK_KEY" "$2" >/dev/null 2>&1
}

# look_want VALUE: "same" (Antumbra's palette already), "write" (no value,
# or colours from the wallpaper alone) or "keep" (a preset colour, another
# key, or no JSON object).
look_want() {
	[ "$1" = "$(look_json)" ] && {
		echo same
		return 0
	}
	case $1 in '' | '{}')
		echo write
		return 0
		;;
	esac
	case $1 in '{'*'}') ;; *)
		echo keep
		return 0
		;;
	esac
	if printf '%s\n' "$1" | grep -q '"android\.theme\.customization\.color_source"[[:space:]]*:[[:space:]]*"preset"'; then
		echo keep
		return 0
	fi
	_lw_other=$(printf '%s\n' "$1" | grep -o '"[^"]*"[[:space:]]*:' | sed 's/^"\([^"]*\)".*/\1/' |
		grep -v -x -e android.theme.customization.system_palette -e android.theme.customization.accent_color \
			-e android.theme.customization.dynamic_color -e android.theme.customization.theme_style \
			-e android.theme.customization.color_source -e android.theme.customization.color_both \
			-e android.theme.customization.color_index -e _applied_timestamp)
	if [ -n "$_lw_other" ]; then echo keep; else echo write; fi
}

# look_step NOW: every 5 seconds, the foreground user; for a user not yet
# handled, its value read and, if look_want says so, Antumbra's written.
# Sets LOOK_TURN when it asked the settings provider. Always returns 0.
look_step() {
	[ "$1" -ge "$LOOK_NEXT" ] || return 0
	LOOK_NEXT=$(($1 + 5))
	_ls_u=$(look_current_user)
	look_user_ok "$_ls_u" || return 0
	[ "$_ls_u" = "$LOOK_DONE" ] && return 0
	if [ "$_ls_u" != "$LOOK_USER" ]; then
		LOOK_USER=$_ls_u
		LOOK_TRIES=0
	fi
	LOOK_TRIES=$((LOOK_TRIES + 1))
	# shellcheck disable=SC2034 # read by service.sh
	LOOK_TURN=$1
	if _ls_v=$(look_get "$_ls_u"); then
		_ls_w=$(look_want "$_ls_v")
		case $_ls_w in
		same)
			LOOK_DONE=$_ls_u
			log "look: user $_ls_u has Antumbra's palette already"
			return 0
			;;
		keep)
			LOOK_DONE=$_ls_u
			log "look: user $_ls_u has a colour or style of its own; kept"
			return 0
			;;
		esac
		if look_put "$_ls_u" "$(look_json)"; then
			LOOK_DONE=$_ls_u
			log "look: Antumbra's palette set for user $_ls_u"
			return 0
		fi
	fi
	if [ "$LOOK_TRIES" -ge 3 ]; then
		LOOK_DONE=$_ls_u
		log "look: the palette could not be set for user $_ls_u (3 tries); left as it is"
	else
		LOOK_NEXT=$(($1 + 30))
	fi
	return 0
}

# --- The launcher (UI4) ----------------------------------------------------------------
#
# The module carries Lawnchair and Lawnicons as system apps
# (system/product/app, build-module.sh --launcher), so Android installs them
# for every user. Before Lawnchair first starts for a user, the module
# writes its first settings (lib/lawnchair-prefs.sh: no dock search bar, At
# a Glance or feed page, 5 columns, themed icons, the drawer's search on
# the device only), points Launcher3's first layout at Welcome's
# LayoutProvider (Settings.Secure launcher3.layout.provider: Phone,
# Messages, Contacts and Camera in the dock), and makes Lawnchair that
# user's home app (the HOME role). It does this once per user in the
# foreground, and only when lawnchair-prefs.sh wrote a file: a user in
# which Lawnchair has started already keeps the settings and the home app
# the person chose. Without the launcher in the module (a build without
# --launcher, or the emulator) nothing is done. The log names the user
# number only.
LAUNCH_PKG=app.lawnchair
LAUNCH_LAYOUT=org.antumbra.welcome.launcher
BIND_GRANT=org.antumbra.welcome.BindGrant
LAUNCH_DONE=  # the user handled (or found without Lawnchair)
LAUNCH_NEXT=0 # when to look again (uptime)
LAUNCH_TURN=  # the turn (NOW) in which a system service was asked

# launcher_prefs USER: lib/lawnchair-prefs.sh's one line for that user.
launcher_prefs() {
	$TB timeout 20 /system/bin/sh "$MODDIR/lib/lawnchair-prefs.sh" "$LAUNCH_PKG" "$1" 2>&1
}

# launcher_home USER: the layout provider, leave for Lawnchair to place
# Welcome's Tor widget (UI5: the layout's appwidget, which a launcher may
# bind only with this grant; without it the layout skips the widget), and
# the HOME role for that user. Says whether the HOME role took.
launcher_home() {
	$TB timeout 10 /system/bin/settings --user "$1" put secure launcher3.layout.provider "$LAUNCH_LAYOUT" >/dev/null 2>&1
	launcher_bind "$1" >/dev/null 2>&1 || :
	$TB timeout 10 /system/bin/cmd role add-role-holder --user "$1" android.app.role.HOME "$LAUNCH_PKG" 0 >/dev/null 2>&1
}

# launcher_bind USER (UI5): lets Lawnchair bind Welcome's Tor widget, the
# top row of Antumbra's first home screen, so it shows Tor's state, not a
# set-up card. `cmd appwidget` has no shell command on Android 16 (run 95),
# so the grant is asked of the app-widget service as root by a class in
# Welcome's own APK (BindGrant, through app_process). Only that grant:
# Lawnchair stays an ordinary system app. Returns non-zero when Welcome is
# not installed or the service refused; the HOME role goes on regardless.
launcher_bind() {
	_lb_apk=$($TB timeout 10 /system/bin/pm path "$WELCOME_PKG" 2>/dev/null | sed -n 's/^package://p' | head -n 1)
	[ -n "$_lb_apk" ] || return 1
	CLASSPATH=$_lb_apk $TB timeout 10 /system/bin/app_process /system/bin "$BIND_GRANT" "$LAUNCH_PKG" "$1"
}

# launcher_step NOW: every 5 seconds, the user in the foreground; for a
# user not yet handled, Lawnchair's first settings and the home app, as
# above. Sets LAUNCH_TURN when it asked a system service. Always returns 0.
launcher_step() {
	[ "$1" -ge "$LAUNCH_NEXT" ] || return 0
	LAUNCH_NEXT=$(($1 + 5))
	[ -f "$MODDIR/system/product/app/Lawnchair/Lawnchair.apk" ] || return 0
	_lc_u=$(look_current_user)
	look_user_ok "$_lc_u" || return 0
	[ "$_lc_u" = "$LAUNCH_DONE" ] && return 0
	LAUNCH_DONE=$_lc_u
	# shellcheck disable=SC2034 # read by service.sh
	LAUNCH_TURN=$1
	_lc_said=$(launcher_prefs "$_lc_u")
	case $_lc_said in
	*' wrote '*)
		if launcher_home "$_lc_u"; then
			log "launcher: first settings written and Lawnchair made the home app for user $_lc_u"
		else
			log "launcher: first settings written for user $_lc_u; the home app could not be set"
		fi
		;;
	*'not installed'*) log "launcher: Lawnchair is not installed for user $_lc_u" ;;
	*'already exists'*) log "launcher: Lawnchair has started before for user $_lc_u; left as it is" ;;
	*) log "launcher: the first settings could not be written for user $_lc_u" ;;
	esac
	return 0
}

# --- The cell radio ------------------------------------------------------------------
#
# The cell radio stays off unless the session chose Phone mode at Start and
# this phone's gate allows it (WEL8; "Phone mode and the gate", below). It
# is off from power-on because of three stored values: enable_cellular_on_boot=0 (settings.conf), airplane
# mode off and cell_on=1. The phone process reads enable_cellular_on_boot
# once, when it starts, and keeps the radio off ("off by the user"); this
# holds on a start without the module too. Airplane mode is never left on
# across a restart: Wi-Fi copies airplane mode once, when it starts, and
# while that copy says "on", a device owner (Welcome) cannot switch Wi-Fi
# on or off for the whole boot.
#
# At run time the module switches the cell radio off with Android's own
# airplane mode ('cmd connectivity airplane-mode enable'), after narrowing
# airplane_mode_radios to "cell", so that Wi-Fi and Bluetooth stay as they
# are. That is the one way used, because Android's emergency-call path
# undoes it by itself: it switches airplane mode off and the radio on, and
# clears every reason the radio was off for (RadioOnHelper and
# ServiceStateTracker in Android 16). Never used: switching a modem or a
# SIM slot off, SIM power, the multi-SIM setting, stopping the RIL or the
# phone process, modem restarts, 'service call' transaction numbers, or
# anything else the emergency dialer cannot undo.
#
# Holds. No airplane step and no radio-off step (airplane mode on or off,
# the fail-safe's cell radio and Bluetooth, the shutdown reset) while:
#   - Telecom lists a call in any state, or a phone in the telephony
#     registry is not idle (ringing, dialing, active, on hold, ...);
#   - emergency callback mode, for calls or for texts, is on;
#   - less than 5 minutes have passed since the last look that saw either,
#     since Telecom's call counter moved (a call that began and ended
#     between two looks), or since the radio came on or airplane mode went
#     off without the module doing it (an emergency text starts no call);
#   - any of this cannot be read: a hold as if in a call, and 5 more minutes
#     once it can be read again.
# Wi-Fi off and mobile data off never wait. While a hold lasts and the
# radio is not off, enable_cellular_on_boot is kept at 1, not 0: the phone
# process reads it whenever it starts, and if it restarted during a call,
# callback mode or the 5 minutes after (a crash, or a restart of
# system_server), 0 would leave the radio off and no callback could reach
# the phone. It is written 0 again once the hold ends, just before the
# switch-off, and at every boot and shutdown (settings.conf).
#
# What a root shell can read: 'dumpsys telecom' (CallsManager's mCalls, one
# line per call; Analytics, one "Call TC@<n>" entry per recent call, n
# counting up within a boot, with "endTime:" (0 until the call is
# disconnected), "isEmergency: true|false", which Telecom sets from
# Android's own emergency-number list, and the call's properties),
# 'dumpsys telephony.registry' (per phone the call states and the
# callback-mode durations, and the radio power), the property
# ril.cdma.inecmmode (emergency callback mode, set on both of Android 16's
# paths) and the phone process's pid and start time (/proc); in a
# Phone-mode session also the phone process's own dump
# (TelephonyDebugService: the IMS registration). The registry also prints
# the incoming number: the dumps go through pipes only, never to a file or
# the log. Android 17 no longer prints Telecom's Analytics.
#
# The module's word to Welcome (MOD11). Welcome cannot tell an emergency
# call from any other, so its Quick power off waits for 5 minutes after any
# call. After each look the module tells Welcome what the calls of the last
# 5 minutes were: "emergency" (Telecom's entry says so, the network said
# so, or callback mode is or was on), "ordinary" (in a Phone-mode session
# only: every call in that time, at every look, had an entry saying it was
# not an emergency call, each read again after it ended, and nothing below
# applies), "unknown" (any call outside Phone mode, where the cell radio is
# off, so a carrier call there is an emergency call, a Wi-Fi call
# (switched off by MOD7 and stopped by the firewall, both unverified on the
# phone) or follows a switch-on by something else, which the module cannot
# tell apart; anything the module cannot read or classify; the radio or
# airplane mode switched by something else; the phone process restarted or
# not running, when Telecom's own emergency check can fail; Android 17) or
# "none" (nothing in the last 5 minutes). Welcome skips its wait only for
# a fresh "ordinary" word that covers the call it saw end; everything else
# waits as before, and "emergency" can only make it wait longer. Outside
# Phone mode (cell_phone_mode: the radio on by the session's choice and
# the gate) the word is never "ordinary". The word goes to Welcome alone: root calls Welcome's
# provider (only uid 0 may), never status.json or a property, which every
# app can read. The module keeps the times of the last emergency sign and
# of the last doubt until 5 minutes after the last call that followed
# them, then forgets them, and its log never names a word.
#
# Phone mode and the gate (WEL8). Welcome's row says what the session
# chose at Start: cell = off, phone (calls and texts: the radio on, mobile
# data off) or data (the radio on and mobile data on, its traffic held to
# tor by the firewall like any other). What the module carries out is the
# lowest of that choice, the gate in force at Start and the gate now
# (cell_effective). After Start a gate can only go down: a gate lowered
# during a session takes effect at once (the radio off with every hold
# above; mobile data off at once) and holds for the rest of the session
# (cell_gate_step), and a gate raised during a session changes nothing
# until the next start, so the radio never comes on in the middle of a
# session started with it refused, or after the gate was taken away.
# The radio comes on at Start only, never before (decision D12). The gate
# is the root-only file /data/adb/antumbra-cell (cell_gate): no file, as
# installed, is "off", and every session keeps the radio off whatever
# Welcome's row says. The install's PH3 step writes "phone" for the
# measurement and keeps it only as PH3 decides (outcome A, or B once FW6
# passes); CI's emulator writes it as root, the same way. "data" counts
# only on the emulator until FW9 and CI12 have passed (CELL_DATA_ON_PHONE,
# which a later queue item sets): on the phone the gate goes no higher
# than "phone", whatever the file says. Nothing else turns the gate on:
# no property, no setting, no build flag; the zip CI tests is the zip a
# release ships. The module tells Welcome the gate, what it carries out and
# the radio as it last read it (module_cell, cell_offer_tell), so that
# Welcome offers only what the module will do; Welcome cannot raise it.
# Emergency calls get nothing new in any case: no call or SMS restriction,
# and no radio step but airplane mode, which the emergency path undoes.

# Seconds the radio stays as it is after a call (Android's callback mode
# lasts 300000 ms; Welcome's CallWatch waits as long).
CELL_AFTER=300
# Seconds airplane mode must read off before the list is narrowed: Wi-Fi
# updates its copy of airplane mode only while the list names Wi-Fi, so it
# must have handled the last airplane-off broadcast first.
CELL_STEADY=30
# Seconds between looks: while the radio is on (or not known to be off), a
# hold lasts or the fail-safe waits; otherwise; and after a look that could
# not read the state.
CELL_LOOK_BUSY=10
CELL_LOOK_IDLE=60
CELL_LOOK_FAILED=30
# The narrowed list (settings.conf's "cell:" line records the old one).
CELL_RADIOS=cell
# Welcome's provider takes the module's word through a call that only uid
# 0 may make (StateProvider.call); seconds between IMS readings in Phone
# mode.
WORD_URI=content://org.antumbra.welcome.state
WORD_METHOD=module_word
CELL_IMS_EVERY=300
# Seconds between tries while Welcome does not take the word (a Welcome
# without module_word answers "Result: null" every time).
WORD_RETRY=300
# The Phone-mode gate (WEL8): a root-only file (cell_gate).
CELL_GATE_FILE=/data/adb/antumbra-cell
# 1 lets the gate say "data" on a phone. 0 until FW9 (the SIM's mobile data
# through Tor) and CI12 (an emulator run over the emulated radio) have
# passed: until then mobile data through Tor is carried out on the emulator
# only, and a phone's gate stops at "phone".
CELL_DATA_ON_PHONE=0
# Welcome's provider takes the module's word on the cell radio
# (module_cell) from uid 0 only; seconds between words when nothing
# changes, so that Welcome can tell a live reading from an old one.
CELL_OFFER_METHOD=module_cell
CELL_OFFER_EVERY=300
# Seconds from a first refusal of it to the next try; doubled at each
# refusal after that, up to CELL_OFFER_EVERY.
CELL_OFFER_RETRY=30

# What the cell radio's watch keeps (service.sh's loop; cell_step).
CELL_AIR=          # airplane_mode_on as last read: 1, 0, or empty (unread)
CELL_AIR_OFF_AT=0  # uptime since which airplane mode reads off
CELL_NARROW=0      # 1 once airplane_mode_radios reads "cell"
CELL_ECM=          # ril.cdma.inecmmode as last read
CELL_SIM=          # gsm.sim.state as last read
CELL_BOOT=unread   # enable_cellular_on_boot as last read or written (empty: unset)
CELL_LOOKED=       # uptime of the last look (empty: none yet)
CELL_LOOK_NEXT=0   # uptime of the next look
CELL_LAST=         # uptime of the last call-like event (empty: none)
CELL_BUSY=0        # 1 if the last look saw a call, callback mode or nothing readable
CELL_ID=           # Telecom's highest call number at the last look
CELL_RADIO=        # radio power at the last look: on, off, wait, unknown
CELL_MINE_AT=      # uptime of the module's own switch-on (Phone mode)
CELL_ON_DONE=0     # 1 once Phone mode's switch-on is done
CELL_TRY_AT=       # uptime of the last step taken (one try per 10 s)
CELL_HELD=         # the hold last logged
# The module's word to Welcome (MOD11; cell_note, cell_forget, cell_tell).
CELL_LIVE=         # Telecom's numbers of the calls not over at the last look: listed, or not ended ("3,4", "-")
CELL_FROM=         # CELL_ID before the last look: the calls numbered since are read once more
CELL_XN=           # Analytics entries (Android 17: event-log records) without a TC@ number at the last look
CELL_WIN=          # Android 17: the zones of the calls in the next look's scope, "ID:LO:HI:N,..." (telecom_state17)
CELL_WALL=         # Android 17: the wall clock (s) when the last readable look's dump ended
CELL_API=          # ro.build.version.sdk, once read (cell_android17)
CELL_PHONE=        # the phone process at the last look, "PID:START" ("-": not running; empty: unread)
CELL_EM_AT=        # uptime of the last look that saw an emergency sign, or of the look after (renewed by calls)
CELL_UNK_AT=       # the same for a doubt (something the module could not read or classify)
CELL_EM_SEEN=0     # 1 if the last look saw an emergency sign
CELL_UNK_SEEN=0    # 1 if the last look saw a doubt
CELL_WORD=         # the last word Welcome took, "KIND UNTIL IMS IMS_AT" (empty: none yet)
CELL_WORD_BAD=0    # 1 while Welcome does not take the word (logged once)
CELL_BAD_AT=0      # uptime of the last try Welcome did not take
CELL_BAD_KIND=     # that try's kind
CELL_TOLD_AT=      # uptime of the last word Welcome took
CELL_IMS=off       # IMS registration for Welcome: cell, wifi, registered, none, unknown; off outside Phone mode
CELL_IMS_AT=0      # uptime of that reading (0 with off)
CELL_IMS_NEXT=0    # uptime of the next reading
# The last look: CL_CALL and CL_CBM are 0, 1 or unknown; CL_ID is a number
# or empty; CL_RADIO is on, off, wait or unknown. CL_KIND is telecom_state's
# KIND (e, u, o, -) or unknown; CL_LIVE and CL_XN are its LIVE and XN;
# CL_WIN and CL_WALL telecom_state17's WIN and WALL (Android 17; empty on
# Android 16);
# CL_ALONE is 1 when the registry shows a call that Telecom does not list;
# CL_PHONE is phone_proc's "PID:START", or "-".
CL_CALL=unknown
CL_CBM=unknown
CL_ID=
CL_RADIO=unknown
CL_KIND=unknown
CL_LIVE=
CL_XN=
CL_WIN=
CL_WALL=
CL_ALONE=0
CL_PHONE=-
# The session's choice ("off", "phone" or "data"; service.sh's
# session_cell), the gate in force at Start (SES_GATE, service.sh's
# session_read) and the fail-safe's state (service.sh's RADIOS) are read
# from service.sh.
SES_CELL=${SES_CELL:-off}
SES_GATE=${SES_GATE:-off}
RADIOS=${RADIOS:-}
CELL_GATE=off      # the gate now, as cell_gate_step last read it
CELL_GATE_SEEN=    # the gate last logged (empty: not read yet)
CELL_DATA_ON=0     # 1 once the module switched mobile data on (a data session); 0 after any mobile_data_off
CELL_EMULATOR=     # 1 on the emulator, 0 on a phone (empty: not asked yet)
# The module's word on the cell radio to Welcome (module_cell; cell_offer_tell).
CELL_OFFER=        # the last word Welcome took, "GATE CELL RADIO AT" (empty: none yet)
CELL_OFFER_AT=     # uptime when Welcome took it
CELL_OFFER_SID=    # Welcome's session_id then (WELCOME_SID)
CELL_OFFER_BAD=0   # 1 while Welcome does not take it (logged once)
CELL_OFFER_BAD_AT=0
CELL_OFFER_WAIT=30 # seconds from a refusal to the next try (CELL_OFFER_RETRY doubling, up to CELL_OFFER_EVERY)
CELL_OFFER_TOLD=   # uptime of the last try (service.sh checks the ports again after it)
# Welcome's session_id at the last read of its row (session_read): before
# Start a new one means Welcome's process started again, and lost the word.
WELCOME_SID=${WELCOME_SID:-}
# 1 while the module reads Welcome's row without the cell column (an older
# Welcome; service.sh's session_read): its sessions keep the cell radio
# off, so the gate told to Welcome is "off" meanwhile (cell_offer_tell).
WELCOME_OLD=${WELCOME_OLD:-0}
# The cell radio's current problem, for status.json (service.sh).
# shellcheck disable=SC2034 # read by service.sh
P_CELL=
CELL_READ=         # 1 or 0: whether the last look could read the call state
CELL_CLOCKLESS=0   # 1 while the time since boot cannot be read

# telecom_state [SINCE [LIVE [XN [FROM]]]]: read 'dumpsys telecom' on
# standard input and print "CALLS LASTID KIND LIVE XN": the calls Telecom
# lists now, in any state (VoIP calls too); the highest call number seen (0
# if none); what the calls in scope were (KIND, below); the numbers of the
# calls not over, the next look's LIVE: those listed now and those whose
# entry has not ended ("3,4", or "-"); and how many Analytics entries have
# an id that is not TC@<number> (conference parts, calls from other
# devices, some VoIP calls). Returns 1 when the dump lacks CallsManager,
# its mCalls list or Analytics (Telecom not ready, a timeout, a format this
# does not know: Android 17 prints no Analytics), when it lacks the end of
# Analytics ("Hardware Version:", which Telecom prints after the last
# entry), and when dumpsys says it gave up ("DUMP TIMEOUT"). Telecom prints
# the entries oldest first, so a dump cut short (by dumpsys, by 'timeout',
# or a busy Telecom) loses the newest calls first and would otherwise look
# complete.
#
# In scope: the calls listed now; the calls not over at the last look
# (LIVE, as printed then); the calls numbered above SINCE (LASTID at the
# last look; every call on the module's first look, SINCE empty); the
# calls numbered above FROM up to SINCE, those first counted at the last
# look (FROM is the LASTID of the look before it; empty: none); and every
# call whose entry has not ended ("endTime: 0": Telecom writes the end
# only when the call is disconnected). A call read again (not numbered
# above SINCE) that is not listed now must have an entry that says it
# ended; until it does, it reads u at every look, whatever its entry says
# so far. So every call is read at the look that first counts it and at
# the next, stays in scope while it is listed or its entry has not ended,
# and leaves the scope only after a look that read it not listed and its
# entry ended: its last reading is of its final entry. (Telecom prints
# its call list before Analytics, without a lock, so a look can see an
# entry whose call is not listed yet; the network's "ecall" and a new
# handle's isEmergency can come later in the call; a call Telecom drops
# before listing it, with no account to place it, never ends: u until its
# entry leaves Telecom's last 100.) XN is the last look's. KIND is
#   e  one of them was an emergency call: its entry says "isEmergency:
#      true", or "ecall" (the network said so) or "ecbm" (made in callback
#      mode) is among its callProperties or, for a call listed now, its
#      prop=;
#   u  else one cannot be told: a call listed with another id than
#      TC@<number>, or without prop=; a call in scope without an entry, or
#      whose entry lacks exactly one "endTime: <number>", one
#      "isEmergency: true|false" and one "callProperties: [...]" line; a
#      call read again that is not listed now and whose entry has not
#      ended (still being set up, waiting for the person to confirm, or
#      dropped before Telecom listed it: the module cannot tell which); not
#      one entry for each number above FROM, or above SINCE without FROM
#      (Telecom keeps the last 100 calls); SINCE above LASTID (Telecom
#      restarted: the calls before it cannot be checked); FROM not a number
#      or above SINCE; XN changed, or above 0 on the first look or once
#      Telecom keeps 100 entries (an entry the numbers do not cover);
#   o  else every call in scope was an ordinary call;
#   -  no call in scope.
# Only exact keys and whole words count: "missedReason: [emergency]" (a call
# missed because of an emergency call) and disconnect reasons are not read.
# Nothing but numbers and these letters is printed.
telecom_state() {
	_ts_since=${1-}
	_ts_prev=${2-}
	_ts_xprev=${3-}
	_ts_from=${4-}
	# The call lines first: the substitutions below change the line that
	# starts their range.
	sed -n -e '/^  mCalls: *$/,/^ \{0,2\}[^ ]/{/^    \[Call id=/p;}' \
		-e 's/^\(CallsManager:\) *$/\1/p' -e 's/^\(Analytics:\) *$/\1/p' \
		-e 's/^  \(mCalls:\) *$/\1/p' -e 's/^\*\*\* .*DUMP TIMEOUT.*$/DUMP TIMEOUT/p' \
		-e '/^Analytics: *$/,/^[^ ]/{s/^ *\(Call [^ ]*\): { *$/\1 {/p;s/^ *\(endTime:.*\)$/\1/p;s/^ *\(isEmergency:.*\)$/\1/p;s/^ *\(callProperties:.*\)$/\1/p;s/^ *} *$/}/p;s/^ *\(Hardware Version:\).*$/\1/p;}' |
		{
			_ts_have=
			_ts_n=0
			_ts_last=0
			_ts_live=
			_ts_ents=,
			_ts_open=,
			_ts_tot=0
			_ts_xn=0
			_ts_e=0
			_ts_u=0
			_ts_cur=
			_ts_cn=0
			_ts_ce=0
			_ts_cp=0
			while IFS= read -r _ts_line; do
				_ts_id=
				case $_ts_line in
				CallsManager: | mCalls: | Analytics:)
					_ts_have="$_ts_have${_ts_line%:},"
					continue
					;;
				'Hardware Version:')
					_ts_have="${_ts_have}end,"
					continue
					;;
				'DUMP TIMEOUT') exit 1 ;;
				'    [Call id='*)
					_ts_n=$((_ts_n + 1))
					case $_ts_line in *'[Call id=TC@'[0-9]*)
						_ts_id=${_ts_line#*id=TC@}
						_ts_id=${_ts_id%%[!0-9]*}
						;;
					esac
					# Classified only with an exact TC@<number> and its prop=.
					_ts_x=${_ts_line#'    [Call id='}
					_ts_x=${_ts_x%%,*}
					if [ -n "$_ts_id" ] && [ "$_ts_x" = "TC@$_ts_id" ]; then
						_ts_live=${_ts_live:+$_ts_live,}$_ts_id
					else
						_ts_u=1
					fi
					case $_ts_line in
					*' prop=['*']'*)
						_ts_p=${_ts_line##*' prop=['}
						_ts_p=${_ts_p%%']'*}
						case " $_ts_p " in *' ecall '* | *' ecbm '*) _ts_e=1 ;; esac
						;;
					*) _ts_u=1 ;;
					esac
					;;
				'Call '*' {')
					[ -z "$_ts_cur" ] || _ts_u=1
					_ts_tot=$((_ts_tot + 1))
					_ts_x=${_ts_line#Call }
					_ts_x=${_ts_x% \{}
					_ts_cur=x
					case $_ts_x in TC@[0-9]*)
						_ts_v=${_ts_x#TC@}
						case $_ts_v in *[!0-9]*) ;; *) _ts_cur=$_ts_v ;; esac
						;;
					esac
					if [ "$_ts_cur" = x ]; then
						_ts_xn=$((_ts_xn + 1))
					else
						_ts_id=$_ts_cur
					fi
					_ts_ce=0
					_ts_ct=0
					_ts_cev=
					_ts_cp=0
					_ts_cpv=
					_ts_cn=0
					_ts_cnv=
					;;
				endTime:*)
					[ -n "$_ts_cur" ] || _ts_u=1
					_ts_cn=$((_ts_cn + 1))
					_ts_cnv=${_ts_line#endTime:}
					_ts_cnv=${_ts_cnv# }
					;;
				isEmergency:*)
					[ -n "$_ts_cur" ] || _ts_u=1
					_ts_ce=$((_ts_ce + 1))
					_ts_cev=${_ts_line#isEmergency:}
					_ts_cev=${_ts_cev# }
					[ "$_ts_cev" != true ] || _ts_ct=1
					;;
				callProperties:*)
					[ -n "$_ts_cur" ] || _ts_u=1
					_ts_cp=$((_ts_cp + 1))
					_ts_cpv=${_ts_line#callProperties:}
					;;
				'}')
					case $_ts_cur in
					'') _ts_u=1 ;;
					x) ;;
					*)
						_ts_k=o
						[ "$_ts_ce" = 1 ] && [ "$_ts_cp" = 1 ] || _ts_k=u
						case $_ts_cev in true | false) ;; *) _ts_k=u ;; esac
						case $_ts_cpv in
						' ['*']')
							_ts_p=${_ts_cpv#' ['}
							_ts_p=${_ts_p%']'}
							case " $_ts_p " in *' ecall '* | *' ecbm '*) _ts_ct=1 ;; esac
							;;
						*) _ts_k=u ;;
						esac
						# Ended: one endTime of digits, not 0 (milliseconds
						# since the epoch, compared as text: 13 digits do not
						# fit mksh's arithmetic). 0: not yet (open); anything
						# else cannot be read: unknown, and open.
						_ts_o=1
						if [ "$_ts_cn" = 1 ]; then
							case $_ts_cnv in
							0) ;;
							[1-9]*) case $_ts_cnv in *[!0-9]*) _ts_k=u ;; *) _ts_o=0 ;; esac ;;
							*) _ts_k=u ;;
							esac
						else
							_ts_k=u
						fi
						[ "$_ts_ct" = 0 ] || _ts_k=e
						[ "$_ts_o" = 0 ] || _ts_open="$_ts_open$_ts_cur,"
						_ts_ents="$_ts_ents$_ts_cur:$_ts_k,"
						;;
					esac
					_ts_cur=
					;;
				esac
				[ -n "$_ts_id" ] || continue
				# Shell arithmetic may be 32 bits (mksh).
				[ "${#_ts_id}" -le 9 ] || exit 1
				[ "$_ts_id" -le "$_ts_last" ] || _ts_last=$_ts_id
			done
			case $_ts_have in *CallsManager,*) ;; *) exit 1 ;; esac
			case $_ts_have in *mCalls,*) ;; *) exit 1 ;; esac
			# Analytics to its end, which follows every entry.
			case $_ts_have in *Analytics,*end,*) ;; *) exit 1 ;; esac
			[ -z "$_ts_cur" ] || _ts_u=1
			# The scope.
			_ts_s=$_ts_since
			case $_ts_s in
			'') _ts_s=0 ;;
			*[!0-9]* | ??????????*)
				_ts_s=0
				_ts_u=1
				;;
			esac
			# The calls first counted at the last look: above FROM, up to
			# SINCE (FROM empty: none).
			_ts_f=$_ts_from
			case $_ts_f in
			'') _ts_f=$_ts_s ;;
			*[!0-9]* | ??????????*)
				_ts_f=$_ts_s
				_ts_u=1
				;;
			esac
			if [ "$_ts_f" -gt "$_ts_s" ]; then
				_ts_f=$_ts_s
				_ts_u=1
			fi
			if [ "$_ts_s" -gt "$_ts_last" ]; then
				_ts_s=0
				_ts_f=0
				_ts_u=1
			fi
			_ts_in=0
			_ts_c=0
			_ts_cf=0
			_ts_keep=$_ts_live
			_ts_r=${_ts_ents#,}
			while [ -n "$_ts_r" ]; do
				_ts_one=${_ts_r%%,*}
				_ts_r=${_ts_r#*,}
				_ts_v=${_ts_one%:*}
				_ts_k=${_ts_one#*:}
				# Not listed now and not ended: read again at the next look.
				case ,$_ts_live,:$_ts_open in
				*",$_ts_v,"*:*) ;;
				*:*",$_ts_v,"*) _ts_keep=${_ts_keep:+$_ts_keep,}$_ts_v ;;
				esac
				if [ "$_ts_v" -gt "$_ts_s" ]; then
					_ts_c=$((_ts_c + 1))
				else
					[ "$_ts_v" -le "$_ts_f" ] || _ts_cf=$((_ts_cf + 1))
					# Read again: a call not listed now must have ended,
					# else unknown, whatever its entry says so far. Ended,
					# it stays in scope only above FROM (or in LIVE, below).
					case ,$_ts_live,:$_ts_open in
					*",$_ts_v,"*:*) ;;
					*:*",$_ts_v,"*) _ts_k=u ;;
					*) [ "$_ts_v" -gt "$_ts_f" ] || continue ;;
					esac
				fi
				_ts_in=1
				case $_ts_k in e) _ts_e=1 ;; u) _ts_u=1 ;; esac
			done
			[ "$_ts_c" = $((_ts_last - _ts_s)) ] || _ts_u=1
			[ "$_ts_cf" = $((_ts_s - _ts_f)) ] || _ts_u=1
			# The calls not over at the last look (LIVE) and those listed
			# now, by their entries.
			case $_ts_prev in '' | -) _ts_r= ;; *) _ts_r=$_ts_prev ;; esac
			_ts_r=$_ts_r${_ts_live:+,$_ts_live}
			_ts_r=${_ts_r#,}
			while [ -n "$_ts_r" ]; do
				_ts_one=${_ts_r%%,*}
				case $_ts_r in *,*) _ts_r=${_ts_r#*,} ;; *) _ts_r= ;; esac
				_ts_in=1
				case $_ts_one in '' | *[!0-9]*)
					_ts_u=1
					continue
					;;
				esac
				case $_ts_ents in
				*",$_ts_one:"*)
					_ts_k=${_ts_ents#*",$_ts_one:"}
					_ts_k=${_ts_k%%,*}
					# Not listed now: it must have ended.
					case ,$_ts_live,:$_ts_open in
					*",$_ts_one,"*:*) ;;
					*:*",$_ts_one,"*) _ts_k=u ;;
					esac
					case $_ts_k in e) _ts_e=1 ;; u) _ts_u=1 ;; esac
					;;
				*) _ts_u=1 ;;
				esac
			done
			[ "$_ts_n" = 0 ] || _ts_in=1
			# Entries the numbers do not cover.
			if [ -n "$_ts_xprev" ]; then
				[ "$_ts_xn" = "$_ts_xprev" ] || _ts_u=1
			else
				[ "$_ts_xn" = 0 ] || _ts_u=1
			fi
			[ "$_ts_tot" -lt 100 ] || [ "$_ts_xn" = 0 ] || _ts_u=1
			if [ "$_ts_e" = 1 ]; then
				_ts_kind=e
			elif [ "$_ts_u" = 1 ]; then
				_ts_kind=u
			elif [ "$_ts_in" = 1 ]; then
				_ts_kind=o
			else
				_ts_kind=-
			fi
			echo "$_ts_n $_ts_last $_ts_kind ${_ts_keep:--} $_ts_xn"
		}
}

# --- Android 17's call record (MOD15) ---------------------------------------
# Android 17's Telecom keeps no call analytics: 'dumpsys telecom' prints no
# Analytics section and dumpCallAnalytics() returns an empty list
# (TelecomServiceImpl, android17-release). What it still prints: the calls
# listed now (mCalls) and, last, its event log ("Historical Events:", the
# last 10 calls' records, oldest first: a heading "CallTC@<n> [...]" at two
# spaces, its events at four, "HH:mm:ss.SSS - NAME ..."). A call's record
# gets LOG_CALL when Telecom writes the call to Android's call log,
# SKIP_CALL_LOG when it does not (CallLogManager.logCall: an emergency call
# unless the carrier configuration's allow_emergency_numbers_in_call_log_bool
# is true, an unloggable number), and DESTROYED once Telecom has removed the
# call (CallsManager.removeCall). The call log's row holds the call's start
# (date, milliseconds since the epoch: its creation) and its duration
# (seconds). telecom_state17 reads these, and the call log and the phone's
# emergency number list (cell_match17), and prints telecom_state's line.

# The line cell_telecom17 adds after a dump that dumpsys finished (exit 0):
# Telecom prints its event log last and nothing after it, so without this
# line a dump cut short could look complete. Telecom cannot print it: its
# top-level lines are its own headings, and every line inside a section,
# a value's own line breaks included, is indented (IndentingPrintWriter).
TS17_END=ANTUMBRA-END-OF-TELECOM-DUMP
# The line cell_calllog adds after a query that 'content' finished (exit 0).
TS17_LOG_END=ANTUMBRA-END-OF-CALL-LOG
# Android's awk (BWK awk, /system/bin/awk on every Android since 8; the
# tests run the host's).
CELL_AWK=/system/bin/awk
# The first API level whose Telecom keeps no call analytics (Android 17).
CELL_API17=37

# cell_android17: true when the module reads calls the Android 17 way
# (ro.build.version.sdk at least CELL_API17; read once). An unreadable level
# reads the Android 16 way, whose parser refuses Android 17's dump (no
# Analytics): unknown, a hold.
cell_android17() {
	if [ -z "$CELL_API" ]; then
		_ca=$(getprop ro.build.version.sdk 2>/dev/null) || _ca=
		case $_ca in '' | *[!0-9]* | ?????*) return 1 ;; esac
		CELL_API=$_ca
	fi
	[ "$CELL_API" -ge "$CELL_API17" ]
}

# cell_wall: the wall clock in whole seconds since the epoch (10 digits;
# status 1 otherwise).
cell_wall() {
	_cw=$($TB date +%s 2>/dev/null) || return 1
	case $_cw in [1-9]?????????) ;; *) return 1 ;; esac
	case $_cw in *[!0-9]*) return 1 ;; esac
	echo "$_cw"
}

# num_ge A B: true if A >= B, both decimal digits without leading zeros
# (compared as text: 10 and 13 digits do not fit mksh's arithmetic).
num_ge() {
	[ "${#1}" = "${#2}" ] || {
		[ "${#1}" -gt "${#2}" ]
		return
	}
	_ng_a=$1
	_ng_b=$2
	while [ -n "$_ng_a" ]; do
		_ng_x=${_ng_a%"${_ng_a#?}"}
		_ng_y=${_ng_b%"${_ng_b#?}"}
		if [ "$_ng_x" != "$_ng_y" ]; then
			[ "$_ng_x" -gt "$_ng_y" ]
			return
		fi
		_ng_a=${_ng_a#?}
		_ng_b=${_ng_b#?}
	done
	return 0
}

# cell_telecom17: Telecom's dump, then TS17_END if dumpsys finished.
cell_telecom17() { cell_dump telecom && echo "$TS17_END"; }

# cell_emergency_list: the telephony registry's copy of the phone's
# emergency number list, the line "{<phone>=[[EmergencyNumber: <number>,
# ...], ...], ...}" (TelephonyRegistry's dump prints mEmergencyNumberList,
# the map TelephonyManager.getEmergencyNumberList() gives, the list each
# phone's EmergencyNumberTracker keeps: the SIM's, the network's, the
# modem's and Android's database's). It stays in the pipe.
cell_emergency_list() {
	cell_dump telephony.registry | sed -n '/^last known state:/,/^local logs:/s/^  mEmergencyNumberList=//p'
}

# cell_calllog MS: Android's call log from MS (milliseconds since the
# epoch) on, as root: one "Row: N date=..., duration=..., number=..." line
# per call, then TS17_LOG_END if 'content' finished. It stays in the pipe.
cell_calllog() {
	$TB timeout 6 /system/bin/content query --user 0 --uri content://call_log/calls \
		--projection date:duration:number --where "date>=$1" 2>/dev/null && echo "$TS17_LOG_END"
}

# cell_match17 NOW ID:LO:HI...: for each call ID, whether Android's call log
# shows it as an ordinary call: print "ID o" or "ID u", one line each. o
# only if the emergency number list reads (one line, at least one number)
# and the call log reads to its end, and exactly one row starts in the
# call's zone (from LO + 1 to before HI, whole seconds: after the end of the
# look before the one that first counted the call, before the start of that
# look), its number is not on the list (digits, '+', '*', '#' and the
# separators " -()." only; neither equal to a listed number nor ending in
# one, '+' left out), and it ended (date plus duration) by NOW + 1. The
# numbers never leave the pipe and awk: only the IDs and letters are
# printed, and awk's errors are dropped.
cell_match17() {
	_cm_now=$1
	shift
	_cm_min=
	for _cm_z in "$@"; do
		_cm_lo=${_cm_z#*:}
		_cm_lo=${_cm_lo%%:*}
		if [ -z "$_cm_min" ] || num_ge "$_cm_min" "$_cm_lo"; then _cm_min=$_cm_lo; fi
	done
	# shellcheck disable=SC2016 # awk's own fields and functions
	{
		echo "N $_cm_now"
		for _cm_z in "$@"; do
			_cm_r=${_cm_z#*:}
			echo "Z ${_cm_z%%:*} ${_cm_r%%:*} ${_cm_r#*:}"
		done
		echo '--E'
		cell_emergency_list
		echo '--L'
		cell_calllog "${_cm_min}000"
	} | $CELL_AWK -v logend="$TS17_LOG_END" '
function emlike(n,   d, e, k) {
	d = n
	gsub(/[- ().]/, "", d)
	if (d !~ /^[+]?[0-9*#]+$/) return 1
	gsub(/[+]/, "", d)
	for (e in em) {
		k = length(e)
		if (d == e) return 1
		if (length(d) > k && substr(d, length(d) - k + 1) == e) return 1
	}
	return 0
}
BEGIN { sec = "N"; nz = 0; bad = 0; el = 0; ebad = 0; ne = 0; nrows = 0; nores = 0; lend = 0; lbad = 0; gotn = 0 }
sec == "N" && /^N [1-9][0-9]*$/ { na = ($2 + 1) * 1000; gotn = 1; sec = "Z"; next }
sec == "Z" && /^Z [0-9]+ [1-9][0-9]* [1-9][0-9]*$/ {
	nz++; zid[nz] = $2; zlo[nz] = ($3 + 1) * 1000; zhi[nz] = $4 * 1000; zc[nz] = 0; zem[nz] = 1; zend[nz] = 0
	next
}
sec == "Z" && $0 == "--E" { sec = "E"; next }
sec == "E" && $0 == "--L" { sec = "L"; next }
sec == "E" {
	el++
	line = $0
	if (line !~ /^[{].*[}]$/) ebad = 1
	while (match(line, /[[]EmergencyNumber: [^,]*,/)) {
		num = substr(line, RSTART + 18, RLENGTH - 19)
		if (num !~ /^[+]?[0-9*#]+$/) ebad = 1
		gsub(/[+]/, "", num)
		if (num == "") ebad = 1
		em[num] = 1
		ne++
		line = substr(line, RSTART + RLENGTH)
	}
	next
}
sec == "L" && lend { lbad = 1; next }
sec == "L" && $0 == logend { lend = 1; next }
sec == "L" && $0 == "No result found." { nores++; next }
sec == "L" && /^Row: [0-9]+ date=[0-9]+, duration=[0-9]+, number=/ {
	s = $0
	sub(/^Row: [0-9]+ date=/, "", s)
	d = s
	sub(/,.*$/, "", d)
	s = substr(s, length(d) + 1)
	if (substr(s, 1, 11) != ", duration=") { lbad = 1; next }
	s = substr(s, 12)
	u = s
	sub(/,.*$/, "", u)
	s = substr(s, length(u) + 1)
	if (substr(s, 1, 9) != ", number=") { lbad = 1; next }
	s = substr(s, 10)
	if (d !~ /^[1-9][0-9]+$/ || length(d) < 10 || length(d) > 13 || u !~ /^[0-9]+$/ || length(u) > 9) { lbad = 1; next }
	nrows++
	dd = d + 0
	ee = dd + u * 1000
	x = emlike(s)
	for (i = 1; i <= nz; i++) {
		if (dd >= zlo[i] && dd < zhi[i]) { zc[i]++; zem[i] = x; zend[i] = ee }
	}
	next
}
sec == "L" { lbad = 1; next }
{ bad = 1 }
END {
	okall = gotn && !bad && sec == "L" && lend && !lbad && el == 1 && !ebad && ne > 0
	if (nrows > 0 && nores > 0) okall = 0
	if (nrows == 0 && nores != 1) okall = 0
	for (i = 1; i <= nz; i++) {
		v = "u"
		if (okall && zc[i] == 1 && !zem[i] && zend[i] <= na) v = "o"
		print zid[i], v
	}
}' 2>/dev/null
}

# telecom_state17 [SINCE [LIVE [XN [FROM [WIN [WALL [START]]]]]]]: Android
# 17's telecom_state. Reads 'dumpsys telecom' and TS17_END (cell_telecom17)
# on standard input and prints telecom_state's "CALLS LASTID KIND LIVE XN",
# then WIN and WALL for the next look: "ID:LO:HI:N,..." (the zones of the
# calls in its scope, "-" for none) and the wall clock after the dump (or
# "-"). SINCE, LIVE, XN and FROM are as for telecom_state; WIN and WALL are
# the last readable look's (cell_note), START the wall clock just before
# this dump. Returns 1 when
# the dump lacks CallsManager, its mCalls list, the event log ("Historical
# Events:" or "No Historical Events Logged.") or TS17_END, has anything after
# TS17_END, has an Analytics section (a format this does not know), or
# dumpsys says it gave up ("DUMP TIMEOUT").
#
# The records stand in for Analytics' entries: LASTID is the highest number
# listed or recorded, XN counts the records whose id is not TC@<number>, and
# the scope is telecom_state's, with "ended" read as "not listed, and its
# record has DESTROYED". A call's zone is fixed at the look that first
# counts it: from the end of the last readable look (WALL) to the start of
# this one (START), none if START is not after WALL (the clock set back); a
# call can only have started then, and the zones of two looks never
# overlap while the clock runs on. N is how many numbers that look first counted. KIND
# per call:
#   listed now: as telecom_state (e for ecall or ecbm in its prop=, u for
#     another id than TC@<number> or no prop=); the listing cannot tell an
#     emergency number, so the call is read again once it has ended;
#   not listed, ended: o only if its record has exactly one LOG_CALL and no
#     SKIP_CALL_LOG, it was the only number its look first counted (N 1),
#     its zone is known and cell_match17 says o; u otherwise (an emergency
#     call Telecom did not log, one logged with a number on the list, no
#     row or two in the zone, a call log or list that cannot be read, a call
#     the module first counted at its first look of the boot);
#   not listed, not ended (no DESTROYED: being set up, or dropped before
#     Telecom listed it): u at every look, and in LIVE, until its record
#     ends or leaves the event log;
#   no record (a call in scope, or a number above FROM or SINCE without
#     one): u, as are a record twice and a record's event outside one.
# The call log and the emergency number list are read only when a call may
# be o. Nothing but numbers and these letters is printed; the dump's
# numbers and the call log's never leave the pipes.
telecom_state17() {
	_t7_since=${1-}
	_t7_prev=${2-}
	_t7_xprev=${3-}
	_t7_from=${4-}
	_t7_win=${5-}
	_t7_pa=${6-}
	_t7_nb=${7-}
	_t7_t='[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\.[0-9][0-9][0-9]'
	# Any line after the end line first: AFTER, and nothing else.
	sed -n -e "/^$TS17_END\$/,\${/^$TS17_END\$/!{s/.*/AFTER/p;d;};}" \
		-e '/^  mCalls: *$/,/^ \{0,2\}[^ ]/{/^    \[Call id=/p;}' \
		-e 's/^\(CallsManager:\) *$/\1/p' -e 's/^\(Analytics:\) *$/\1/p' \
		-e 's/^  \(mCalls:\) *$/\1/p' -e 's/^\*\*\* .*DUMP TIMEOUT.*$/DUMP TIMEOUT/p' \
		-e 's/^\(Historical Events:\) *$/\1/p' -e 's/^No Historical Events Logged\. *$/Historical Events:/p' \
		-e "s/^$TS17_END\$/END/p" \
		-e "/^Historical Events: *\$/,/^[^ ]/{s/^  Call \{0,1\}\(TC@[0-9][0-9]*\) \[.*\$/REC \1/p;s/^  SelfMgd Call \{0,1\}\(TC@[0-9][0-9]*\) \[.*\$/REC \1/p;s/^  External Call \{0,1\}\(TC@[0-9][0-9]*\) \[.*\$/REC \1/p;s/^  [A-Za-z].*\$/REC x/p;s/^    $_t7_t - \([A-Z_]*\)\$/EV \1/p;s/^    $_t7_t - \([A-Z_]*\)[ :(].*\$/EV \1/p;}" |
		{
			_t7_have=,
			_t7_n=0
			_t7_last=0
			_t7_live=
			_t7_recs=,
			_t7_tot=0
			_t7_xn=0
			_t7_e=0
			_t7_u=0
			_t7_cur=
			_t7_end=0
			_t7_cl=0
			_t7_cs=0
			_t7_cd=0
			while IFS= read -r _t7_line; do
				# Nothing after the end.
				[ "$_t7_end" = 0 ] || exit 1
				_t7_id=
				case $_t7_line in
				CallsManager: | mCalls: | 'Historical Events:')
					case $_t7_have in *",${_t7_line%:},"*) exit 1 ;; esac
					_t7_have="$_t7_have${_t7_line%:},"
					continue
					;;
				Analytics: | 'DUMP TIMEOUT' | AFTER) exit 1 ;;
				END)
					_t7_end=1
					continue
					;;
				'    [Call id='*)
					_t7_n=$((_t7_n + 1))
					case $_t7_line in *'[Call id=TC@'[0-9]*)
						_t7_id=${_t7_line#*id=TC@}
						_t7_id=${_t7_id%%[!0-9]*}
						;;
					esac
					_t7_x=${_t7_line#'    [Call id='}
					_t7_x=${_t7_x%%,*}
					if [ -n "$_t7_id" ] && [ "$_t7_x" = "TC@$_t7_id" ]; then
						_t7_live=${_t7_live:+$_t7_live,}$_t7_id
					else
						_t7_u=1
					fi
					case $_t7_line in
					*' prop=['*']'*)
						_t7_p=${_t7_line##*' prop=['}
						_t7_p=${_t7_p%%']'*}
						case " $_t7_p " in *' ecall '* | *' ecbm '*) _t7_e=1 ;; esac
						;;
					*) _t7_u=1 ;;
					esac
					;;
				'REC '* | 'EV '*)
					case $_t7_have in *',Historical Events,'*) ;; *) exit 1 ;; esac
					case $_t7_line in
					'EV '*)
						if [ -z "$_t7_cur" ]; then
							_t7_u=1
							continue
						fi
						case ${_t7_line#EV } in
						LOG_CALL) _t7_cl=$((_t7_cl + 1)) ;;
						SKIP_CALL_LOG) _t7_cs=$((_t7_cs + 1)) ;;
						DESTROYED) _t7_cd=$((_t7_cd + 1)) ;;
						esac
						continue
						;;
					esac
					# A new record: the last one first.
					if [ -n "$_t7_cur" ] && [ "$_t7_cur" != x ]; then
						if [ "$_t7_cd" = 0 ]; then
							_t7_k=p
						elif [ "$_t7_cl" = 1 ] && [ "$_t7_cs" = 0 ]; then
							_t7_k=c
						else
							_t7_k=u
						fi
						_t7_recs="$_t7_recs$_t7_cur:$_t7_k,"
					fi
					_t7_tot=$((_t7_tot + 1))
					_t7_cl=0
					_t7_cs=0
					_t7_cd=0
					_t7_cur=x
					_t7_x=${_t7_line#REC }
					case $_t7_x in TC@[0-9]*)
						_t7_v=${_t7_x#TC@}
						case $_t7_v in *[!0-9]*) ;; *) _t7_cur=$_t7_v ;; esac
						;;
					esac
					if [ "$_t7_cur" = x ]; then
						_t7_xn=$((_t7_xn + 1))
					else
						# A record twice: unknown, and its kind u.
						case $_t7_recs in *",$_t7_cur:"*)
							_t7_u=1
							_t7_recs="$_t7_recs$_t7_cur:u,"
							;;
						esac
						_t7_id=$_t7_cur
					fi
					;;
				esac
				[ -n "$_t7_id" ] || continue
				# Shell arithmetic may be 32 bits (mksh).
				[ "${#_t7_id}" -le 9 ] || exit 1
				[ "$_t7_id" -le "$_t7_last" ] || _t7_last=$_t7_id
			done
			[ "$_t7_end" = 1 ] || exit 1
			case $_t7_have in *,CallsManager,*) ;; *) exit 1 ;; esac
			case $_t7_have in *,mCalls,*) ;; *) exit 1 ;; esac
			case $_t7_have in *',Historical Events,'*) ;; *) exit 1 ;; esac
			if [ -n "$_t7_cur" ] && [ "$_t7_cur" != x ]; then
				if [ "$_t7_cd" = 0 ]; then
					_t7_k=p
				elif [ "$_t7_cl" = 1 ] && [ "$_t7_cs" = 0 ]; then
					_t7_k=c
				else
					_t7_k=u
				fi
				_t7_recs="$_t7_recs$_t7_cur:$_t7_k,"
			fi
			# The wall clock after the dump.
			_t7_na=$(cell_wall) || _t7_na=-
			# The scope, as telecom_state's.
			_t7_s=$_t7_since
			case $_t7_s in
			'') _t7_s=0 ;;
			*[!0-9]* | ??????????*)
				_t7_s=0
				_t7_u=1
				;;
			esac
			_t7_f=$_t7_from
			case $_t7_f in
			'') _t7_f=$_t7_s ;;
			*[!0-9]* | ??????????*)
				_t7_f=$_t7_s
				_t7_u=1
				;;
			esac
			if [ "$_t7_f" -gt "$_t7_s" ]; then
				_t7_f=$_t7_s
				_t7_u=1
			fi
			if [ "$_t7_s" -gt "$_t7_last" ]; then
				_t7_s=0
				_t7_f=0
				_t7_u=1
			fi
			# The zone of the calls this look counts first: after WALL,
			# before START; none without both, or START not after WALL.
			_t7_zn=$((_t7_last - _t7_s))
			_t7_zone=-:-
			case $_t7_pa:$_t7_nb in
			[1-9]?????????:[1-9]?????????)
				case $_t7_pa$_t7_nb in *[!0-9]*) ;; *)
					if [ "$_t7_pa" != "$_t7_nb" ] && num_ge "$_t7_nb" "$_t7_pa"; then
						_t7_zone=$_t7_pa:$_t7_nb
					fi
					;;
				esac
				;;
			esac
			_t7_in=0
			_t7_c=0
			_t7_cf=0
			_t7_keep=$_t7_live
			_t7_cand=,
			_t7_r=${_t7_recs#,}
			while [ -n "$_t7_r" ]; do
				_t7_one=${_t7_r%%,*}
				_t7_r=${_t7_r#*,}
				_t7_v=${_t7_one%:*}
				_t7_k=${_t7_one#*:}
				_t7_l=0
				case ,$_t7_live, in *",$_t7_v,"*) _t7_l=1 ;; esac
				# Not listed and not ended: read again at the next look.
				if [ "$_t7_l" = 0 ] && [ "$_t7_k" = p ]; then
					case ,$_t7_keep, in *",$_t7_v,"*) ;; *) _t7_keep=${_t7_keep:+$_t7_keep,}$_t7_v ;; esac
				fi
				if [ "$_t7_v" -gt "$_t7_s" ]; then
					_t7_c=$((_t7_c + 1))
				else
					[ "$_t7_v" -le "$_t7_f" ] || _t7_cf=$((_t7_cf + 1))
					# Ended, it stays in scope only above FROM (or in LIVE).
					[ "$_t7_l" = 1 ] || [ "$_t7_k" = p ] || [ "$_t7_v" -gt "$_t7_f" ] || continue
				fi
				_t7_in=1
				[ "$_t7_l" = 0 ] || continue
				case $_t7_k in
				c) _t7_cand="$_t7_cand$_t7_v," ;;
				*) _t7_u=1 ;;
				esac
			done
			[ "$_t7_c" = "$_t7_zn" ] || _t7_u=1
			[ "$_t7_cf" = $((_t7_s - _t7_f)) ] || _t7_u=1
			# The calls not over at the last look (LIVE) and those listed
			# now, by their records.
			case $_t7_prev in '' | -) _t7_r= ;; *) _t7_r=$_t7_prev ;; esac
			_t7_r=$_t7_r${_t7_live:+,$_t7_live}
			_t7_r=${_t7_r#,}
			while [ -n "$_t7_r" ]; do
				_t7_one=${_t7_r%%,*}
				case $_t7_r in *,*) _t7_r=${_t7_r#*,} ;; *) _t7_r= ;; esac
				_t7_in=1
				case $_t7_one in '' | *[!0-9]* | ??????????*)
					_t7_u=1
					continue
					;;
				esac
				case $_t7_recs in
				*",$_t7_one:"*)
					case ,$_t7_live, in *",$_t7_one,"*) continue ;; esac
					_t7_k=${_t7_recs#*",$_t7_one:"}
					_t7_k=${_t7_k%%,*}
					case $_t7_k in
					c) case $_t7_cand in *",$_t7_one,"*) ;; *) _t7_cand="$_t7_cand$_t7_one," ;; esac ;;
					*) _t7_u=1 ;;
					esac
					;;
				*) _t7_u=1 ;;
				esac
			done
			[ "$_t7_n" = 0 ] || _t7_in=1
			# Records the numbers do not cover.
			if [ -n "$_t7_xprev" ]; then
				[ "$_t7_xn" = "$_t7_xprev" ] || _t7_u=1
			else
				[ "$_t7_xn" = 0 ] || _t7_u=1
			fi
			[ "$_t7_tot" -lt 10 ] || [ "$_t7_xn" = 0 ] || _t7_u=1
			# Each ended call that may be ordinary: its zone, then the
			# call log. A call counted first now has this look's zone.
			_t7_m=
			_t7_r=${_t7_cand#,}
			while [ -n "$_t7_r" ]; do
				_t7_one=${_t7_r%%,*}
				_t7_r=${_t7_r#*,}
				if [ "$_t7_one" -gt "$_t7_s" ]; then
					_t7_z=$_t7_zone:$_t7_zn
				else
					_t7_z=-:-:0
					case ,$_t7_win, in *",$_t7_one:"*)
						_t7_z=,$_t7_win
						_t7_z=${_t7_z#*",$_t7_one:"}
						_t7_z=${_t7_z%%,*}
						;;
					esac
				fi
				case $_t7_z in
				[1-9]?????????:[1-9]?????????:1) _t7_m="$_t7_m $_t7_one:${_t7_z%:1}" ;;
				*) _t7_u=1 ;;
				esac
			done
			if [ -n "$_t7_m" ]; then
				if [ "$_t7_na" = - ]; then
					_t7_u=1
				else
					set -f
					# shellcheck disable=SC2086 # one word per call
					_t7_o=$(cell_match17 "$_t7_na" $_t7_m) || _t7_o=
					set +f
					for _t7_z in $_t7_m; do
						case "
$_t7_o
" in
						*"
${_t7_z%%:*} o
"*) ;;
						*) _t7_u=1 ;;
						esac
					done
				fi
			fi
			# The zones for the next look: the calls it reads again
			# (counted first now) and those not over.
			_t7_w=
			_t7_r=${_t7_recs#,}${_t7_live:+$_t7_live,}${_t7_keep:+$_t7_keep,}
			while [ -n "$_t7_r" ]; do
				_t7_one=${_t7_r%%,*}
				_t7_r=${_t7_r#*,}
				_t7_v=${_t7_one%%:*}
				case $_t7_v in '' | *[!0-9]* | ??????????*) continue ;; esac
				case ,$_t7_w in *",$_t7_v:"*) continue ;; esac
				if [ "$_t7_v" -gt "$_t7_s" ]; then
					_t7_z=$_t7_zone:$_t7_zn
				else
					case ,$_t7_keep, in *",$_t7_v,"*) ;; *) continue ;; esac
					_t7_z=-:-:0
					case ,$_t7_win, in *",$_t7_v:"*)
						_t7_z=,$_t7_win
						_t7_z=${_t7_z#*",$_t7_v:"}
						_t7_z=${_t7_z%%,*}
						;;
					esac
				fi
				_t7_w=${_t7_w:+$_t7_w,}$_t7_v:$_t7_z
			done
			if [ "$_t7_e" = 1 ]; then
				_t7_kind=e
			elif [ "$_t7_u" = 1 ]; then
				_t7_kind=u
			elif [ "$_t7_in" = 1 ]; then
				_t7_kind=o
			else
				_t7_kind=-
			fi
			echo "$_t7_n $_t7_last $_t7_kind ${_t7_keep:--} $_t7_xn ${_t7_w:--} $_t7_na"
		}
}

# registry_state: read 'dumpsys telephony.registry' on standard input and
# print "BUSY CBM RADIO": BUSY 1 if any phone is not idle (mCallState not
# 0, or a precise state other than idle (0), disconnected (7) or not valid
# (-1): ringing, dialing, alerting, active, on hold, incoming, waiting,
# disconnecting); CBM 1 if emergency callback mode for calls or texts lasts
# (a duration other than 0); RADIO on, off or wait (unavailable). Returns 1
# unless there is at least one phone and every phone has the six numbers,
# and mRadioPowerState is 0, 1 or 2. Only the "last known state" part is
# read; mCallIncomingNumber is read past and never printed.
registry_state() {
	_rs_in=0
	_rs_phones=0
	_rs_n=0
	_rs_busy=0
	_rs_cbm=0
	_rs_radio=
	while IFS= read -r _rs_l; do
		case $_rs_l in
		'last known state:')
			_rs_in=1
			continue
			;;
		'local logs:') break ;;
		esac
		[ "$_rs_in" = 1 ] || continue
		_rs_l=${_rs_l#"${_rs_l%%[! ]*}"}
		case $_rs_l in
		'Phone Id='*)
			[ "$_rs_phones" = 0 ] || [ "$_rs_n" = 6 ] || return 1
			_rs_phones=$((_rs_phones + 1))
			_rs_n=0
			;;
		mCallState=* | mRingingCallState=* | mForegroundCallState=* | mBackgroundCallState=* | \
			mECBMDuration=* | mSCBMDuration=*)
			[ "$_rs_phones" -gt 0 ] || return 1
			_rs_k=${_rs_l%%=*}
			_rs_v=${_rs_l#*=}
			case ${_rs_v#-} in '' | *[!0-9]*) return 1 ;; esac
			case $_rs_k in
			mCallState) [ "$_rs_v" = 0 ] || _rs_busy=1 ;;
			*CallState) case $_rs_v in 0 | 7 | -1) ;; *) _rs_busy=1 ;; esac ;;
			*) [ "$_rs_v" = 0 ] || _rs_cbm=1 ;;
			esac
			_rs_n=$((_rs_n + 1))
			;;
		mRadioPowerState=*)
			case ${_rs_l#*=} in
			0) _rs_radio=off ;;
			1) _rs_radio=on ;;
			2) _rs_radio='wait' ;;
			*) return 1 ;;
			esac
			;;
		esac
	done
	[ "$_rs_phones" -gt 0 ] && [ "$_rs_n" = 6 ] && [ -n "$_rs_radio" ] || return 1
	echo "$_rs_busy $_rs_cbm $_rs_radio"
}

# ecbm_value VALUE: 1 if ril.cdma.inecmmode says emergency callback mode
# ("true"), 0 for false, 0 or unset; anything else counts as on.
ecbm_value() {
	case $1 in '' | false | 0) echo 0 ;; *) echo 1 ;; esac
}

# cell_dump SERVICE: Android's dumpsys of SERVICE, bounded: dumpsys gives
# the service 3 seconds, and the whole call ends after 4 (a look, two
# dumps, takes at most 8; on Android 17, after a call, up to 10 more for the
# emergency number list and the call log). A dump cut short reads as
# unknown: a hold (telecom_state needs the end of Analytics, telecom_state17
# the line cell_telecom17 adds once dumpsys has finished, registry_state the
# radio power, which each dump prints after everything they read).
cell_dump() { $TB timeout 4 /system/bin/dumpsys -t 3 "$1" 2>/dev/null; }

# airplane_get: print airplane mode, 1 or 0; returns 1 if it cannot be read.
airplane_get() {
	_ag=$(setting_get airplane_mode_on) || return 1
	case $_ag in
	1) echo 1 ;;
	0 | '') echo 0 ;;
	*) return 1 ;;
	esac
}

# airplane_set enable|disable: Android's own airplane-mode switch (setting
# and broadcast, as Quick Settings does it).
airplane_set() { /system/bin/cmd connectivity airplane-mode "$1" >/dev/null 2>&1; }

# phone_proc: print the phone process (com.android.phone) as "PID:START":
# its pid and its start time (clock ticks since boot, field 22 of
# /proc/PID/stat, read after the name, so a new process that got the old
# pid still differs). Returns 1 if it is not running, runs twice or cannot
# be read. toybox pidof matches the name Android gives the process
# (argv[0]); root sees every process. Telecom's own emergency-number check
# asks this process, and records "not an emergency call" when it cannot
# (the process missing, not ready yet, or dying), while Telephony checks
# again and places the call as an emergency call: a new or missing
# process is a doubt (cell_note).
phone_proc() { proc_of com.android.phone; }

# proc_of NAME: phone_proc's reading for any process name: "PID:START", or
# status 1 (not running, running twice, unreadable).
proc_of() {
	_pp=$($TB pidof "$1" 2>/dev/null) || return 1
	case $_pp in '' | *[!0-9]*) return 1 ;; esac
	read -r _pp_s 2>/dev/null <"/proc/$_pp/stat" || return 1
	_pp_s=${_pp_s##*') '}
	set -f
	# shellcheck disable=SC2086 # the fields after the name, on purpose
	set -- $_pp_s
	set +f
	[ "$#" -ge 20 ] || return 1
	shift 19
	case $1 in '' | *[!0-9]*) return 1 ;; esac
	echo "$_pp:$1"
}

# cell_gate_owner_ok FILE: FILE belongs to root and neither its group nor
# others may write it. (The unit tests replace this one check.)
cell_gate_owner_ok() {
	_go=$($TB stat -c '%u %a' "$1" 2>/dev/null) || return 1
	case $_go in '0 '*) ;; *) return 1 ;; esac
	_go=${_go#0 }
	case $_go in '' | *[!0-7]*) return 1 ;; esac
	# The last two octal digits are the group's and the others': neither
	# may include write (2).
	case $_go in *[2367][0-7] | *[2367]) return 1 ;; esac
	return 0
}

# cell_emulator: true on the Android emulator (asked once; read-only
# properties set at boot).
cell_emulator() {
	if [ -z "$CELL_EMULATOR" ]; then
		CELL_EMULATOR=0
		is_emulator && CELL_EMULATOR=1
	fi
	[ "$CELL_EMULATOR" = 1 ]
}

# cell_gate: print the Phone-mode gate in force on this phone now: "off",
# "phone" or "data". It is "phone" or "data" only when CELL_GATE_FILE is a
# regular file (not a link) that belongs to root, that neither group nor
# others may write, and whose first line is exactly that word; anything
# else, or no file, is "off". /data/adb is root's alone (0711 since
# post-fs-data.sh, 0700 as Magisk makes it), so no app can write the file.
# "data" counts only on the emulator unless CELL_DATA_ON_PHONE is 1; on a
# phone it is "phone" until then.
cell_gate() {
	_cg=off
	if [ -f "$CELL_GATE_FILE" ] && [ ! -L "$CELL_GATE_FILE" ] && cell_gate_owner_ok "$CELL_GATE_FILE"; then
		case $(read_value "$CELL_GATE_FILE") in
		phone) _cg=phone ;;
		data) _cg=data ;;
		esac
	fi
	if [ "$_cg" = data ] && [ "$CELL_DATA_ON_PHONE" != 1 ] && ! cell_emulator; then
		_cg=phone
	fi
	echo "$_cg"
}

# cell_rank LEVEL: 0 for off (and anything else), 1 for phone, 2 for data.
cell_rank() {
	case $1 in
	phone) echo 1 ;;
	data) echo 2 ;;
	*) echo 0 ;;
	esac
}

# cell_effective: what the module carries out for the cell radio: "none"
# before Start; then the lowest of the session's choice (SES_CELL), the
# gate at Start (SES_GATE) and the gate now (CELL_GATE), in the order off,
# phone, data.
cell_effective() {
	if [ "${S_STARTED:-0}" != 1 ]; then
		echo none
		return 0
	fi
	_ce=$SES_CELL
	[ "$(cell_rank "$SES_GATE")" -ge "$(cell_rank "$_ce")" ] || _ce=$SES_GATE
	[ "$(cell_rank "$CELL_GATE")" -ge "$(cell_rank "$_ce")" ] || _ce=$CELL_GATE
	case $_ce in phone | data) echo "$_ce" ;; *) echo off ;; esac
}

# cell_gate_step: read the gate at every turn (a stat and a read, no Java
# start); a change is logged once. After Start a gate can only go down: a
# gate lowered during a session takes effect through cell_effective, and
# SES_GATE takes it, so that it holds for the rest of the session (logged
# once); raised again, it counts only from the next start.
cell_gate_step() {
	# Asked here, outside cell_gate's subshell, so that it is asked once.
	cell_emulator || :
	CELL_GATE=$(cell_gate)
	if [ "${S_STARTED:-0}" = 1 ] && [ "$(cell_rank "$CELL_GATE")" -lt "$(cell_rank "$SES_GATE")" ]; then
		SES_GATE=$CELL_GATE
		log "cell: the Phone-mode gate went down to $SES_GATE; it stays so for this session, until the next start"
	fi
	[ "$CELL_GATE" != "$CELL_GATE_SEEN" ] || return 0
	if [ -z "$CELL_GATE_SEEN" ]; then
		log "cell: this phone's Phone-mode gate: $CELL_GATE"
	else
		log "cell: Phone-mode gate now $CELL_GATE"
	fi
	CELL_GATE_SEEN=$CELL_GATE
}

# cell_phone_mode: true in a Phone-mode session (cell_effective "phone" or
# "data") once the module's switch-on is done and the fail-safe holds no
# radio: the only time the cell radio is on on purpose. Otherwise it is off
# by design (before Start, outside Phone mode, a gate that does not allow
# it, before the switch-on). Telephony refuses an ordinary call while the
# phone's voice service reads powered off (TelephonyConnectionService:
# POWER_OFF; an emergency number switches the radio on), but that state
# counts IMS registered over Wi-Fi as in service (GsmCdmaPhone's
# mergeVoiceServiceStates), so a carrier call there is an emergency call, a
# Wi-Fi call (switched off by MOD7 and stopped by the firewall, both
# unverified on the phone) or follows a switch-on by something else: the
# module cannot tell which.
cell_phone_mode() {
	case $(cell_effective) in phone | data) ;; *) return 1 ;; esac
	[ -z "$RADIOS" ] && [ "$CELL_ON_DONE" = 1 ]
}

# cell_look: one look at the call state, the radio and the phone process
# (sets CL_*). The calls in scope for CL_KIND follow the last readable look
# (CELL_ID, CELL_LIVE, CELL_XN, CELL_FROM; on Android 17 also CELL_WIN and
# CELL_WALL: telecom_state17).
cell_look() {
	CL_CALL=unknown
	CL_CBM=unknown
	CL_ID=
	CL_RADIO=unknown
	CL_KIND=unknown
	CL_LIVE=
	CL_XN=
	CL_WIN=
	CL_WALL=
	CL_ALONE=0
	CL_PHONE=$(phone_proc) || CL_PHONE=-
	if cell_android17; then
		_cl_w=$(cell_wall) || _cl_w=-
		_cl_t=$(cell_telecom17 | telecom_state17 "$CELL_ID" "$CELL_LIVE" "$CELL_XN" "$CELL_FROM" \
			"$CELL_WIN" "$CELL_WALL" "$_cl_w") || _cl_t=
	else
		_cl_t=$(cell_dump telecom | telecom_state "$CELL_ID" "$CELL_LIVE" "$CELL_XN" "$CELL_FROM") || _cl_t=
	fi
	_cl_r=$(cell_dump telephony.registry | registry_state) || _cl_r=
	if _cl_e=$(getprop ril.cdma.inecmmode 2>/dev/null); then
		_cl_e=$(ecbm_value "$_cl_e")
	else
		_cl_e=unknown
	fi
	if [ -n "$_cl_r" ]; then
		set -f
		# shellcheck disable=SC2086 # three words on purpose
		set -- $_cl_r
		set +f
		CL_CBM=$2
		case $_cl_e in 0) ;; 1) CL_CBM=1 ;; *) CL_CBM=unknown ;; esac
		CL_RADIO=$3
		if [ -n "$_cl_t" ]; then
			CL_CALL=$1
			set -f
			# shellcheck disable=SC2086 # five words on purpose (seven on Android 17)
			set -- $_cl_t
			set +f
			CL_ID=$2
			CL_KIND=$3
			CL_LIVE=$4
			CL_XN=$5
			CL_WIN=${6-}
			CL_WALL=${7-}
			if [ "$1" != 0 ]; then
				CL_CALL=1
			elif [ "$CL_CALL" = 1 ]; then
				CL_ALONE=1
			fi
		fi
	fi
}

# cell_mine NOW: true if the module itself switched the radio on in the
# last 60 seconds (Phone mode).
cell_mine() {
	[ -n "$CELL_MINE_AT" ] && [ "$1" -ge "$CELL_MINE_AT" ] && [ $(($1 - CELL_MINE_AT)) -le 60 ]
}

# cell_note NOW: take the last look into the watch: CELL_LAST becomes NOW
# when the look sees a call, callback mode or nothing readable, when the
# one before did (so the 5 minutes count from when the end was seen, not
# from the last look that still saw the call), when Telecom's call counter
# moved (up, or down after Telecom restarted; on the first look, when any
# call has happened in this boot), when a call not over at the last look
# (CELL_LIVE: listed, or its entry not ended) is over now (a call listed
# only between two looks ends there), and when the radio came on without
# the module doing it.
#
# For the module's word (MOD11): CELL_EM_AT becomes NOW when the look sees
# an emergency sign (an emergency call in scope, callback mode) and at the
# look after one; CELL_UNK_AT likewise for a doubt: a call in scope that
# cannot be classified; an ordinary call outside Phone mode (cell_phone_mode:
# with the cell radio off a carrier call may be an emergency call, a Wi-Fi
# call or follow a switch-on by something else, and the dump cannot tell a
# carrier call from a VoIP call at every moment); a state that cannot be
# read; a call in the registry that Telecom does not list; the radio on
# without the module (an emergency text switches it on and starts no
# call); the phone process not running, or another one than at the last
# look (phone_proc). A sign or a doubt still kept is renewed by every
# call-like event (those that set CELL_LAST, here and in cell_step: the
# clock readable again, airplane mode switched off by something else), so
# it lasts until 5 minutes after the look that saw the last call end,
# however long the calls go on; records already past their 5 minutes are
# forgotten first and not renewed. CELL_FROM becomes the last readable
# look's CELL_ID (0 on the first, or when the counter went down):
# telecom_state reads the calls it first counted once more.
cell_note() {
	cell_forget "$1"
	_cn_busy=0
	[ "$CL_CALL" = 0 ] || _cn_busy=1
	[ "$CL_CBM" = 0 ] || _cn_busy=1
	_cn_event=$_cn_busy
	[ "$CELL_BUSY" = 0 ] || _cn_event=1
	_cn_em=0
	_cn_unk=0
	case $CL_KIND in
	e) _cn_em=1 ;;
	-) ;;
	o) cell_phone_mode || _cn_unk=1 ;;
	*) _cn_unk=1 ;;
	esac
	case $CL_CBM in 0) ;; 1) _cn_em=1 ;; *) _cn_unk=1 ;; esac
	[ "$CL_ALONE" = 0 ] || _cn_unk=1
	if [ "$CL_PHONE" = - ] || { [ -n "$CELL_PHONE" ] && [ "$CL_PHONE" != "$CELL_PHONE" ]; }; then
		_cn_unk=1
	fi
	CELL_PHONE=$CL_PHONE
	if [ -n "$CL_ID" ]; then
		if [ -z "$CELL_ID" ]; then
			[ "$CL_ID" = 0 ] || _cn_event=1
		elif [ "$CL_ID" != "$CELL_ID" ]; then
			_cn_event=1
		fi
		if [ -z "$CELL_ID" ] || [ "$CL_ID" -lt "$CELL_ID" ]; then
			CELL_FROM=0
		else
			CELL_FROM=$CELL_ID
		fi
		# A call not over at the last look (listed, or its entry not
		# ended) that is over now: its end counts from this look.
		case $CELL_LIVE in '' | -) _cn_r= ;; *) _cn_r=$CELL_LIVE ;; esac
		while [ -n "$_cn_r" ]; do
			_cn_one=${_cn_r%%,*}
			case $_cn_r in *,*) _cn_r=${_cn_r#*,} ;; *) _cn_r= ;; esac
			case ,$CL_LIVE, in *",$_cn_one,"*) ;; *) _cn_event=1 ;; esac
		done
		CELL_ID=$CL_ID
		CELL_LIVE=$CL_LIVE
		CELL_XN=$CL_XN
		# Android 17: the zones, and when this dump ended ("-": the
		# clock could not be read, so the next look's calls have no zone).
		CELL_WIN=$CL_WIN
		CELL_WALL=$CL_WALL
	fi
	if [ "$CL_RADIO" = on ] && [ "$CELL_RADIO" != on ] && ! cell_mine "$1"; then
		_cn_event=1
		_cn_unk=1
	fi
	CELL_BUSY=$_cn_busy
	CELL_RADIO=$CL_RADIO
	[ "$_cn_event" = 0 ] || CELL_LAST=$1
	[ "$_cn_em" = 0 ] && [ "$CELL_EM_SEEN" = 0 ] || CELL_EM_AT=$1
	[ "$_cn_unk" = 0 ] && [ "$CELL_UNK_SEEN" = 0 ] || CELL_UNK_AT=$1
	if [ "$_cn_event" = 1 ]; then
		[ -z "$CELL_EM_AT" ] || CELL_EM_AT=$1
		[ -z "$CELL_UNK_AT" ] || CELL_UNK_AT=$1
	fi
	CELL_EM_SEEN=$_cn_em
	CELL_UNK_SEEN=$_cn_unk
}

# cell_forget NOW: 5 minutes after the last look that saw a call, a sign or
# a doubt (cell_note renews a sign or a doubt at every call-like event),
# the watch forgets it (CELL_LAST, CELL_EM_AT, CELL_UNK_AT): from then on
# the module keeps nothing about those calls but Telecom's own counter
# (CELL_ID, CELL_FROM) and the phone process's pid and start time
# (CELL_PHONE). cell_hold answers the same with or without them. A clock
# below a time, or none (NOW 0), clears nothing.
cell_forget() {
	if [ -n "$CELL_LAST" ] && [ "$1" -ge "$CELL_LAST" ] && [ $(($1 - CELL_LAST)) -ge "$CELL_AFTER" ]; then
		CELL_LAST=
	fi
	if [ -n "$CELL_EM_AT" ] && [ "$1" -ge "$CELL_EM_AT" ] && [ $(($1 - CELL_EM_AT)) -ge "$CELL_AFTER" ]; then
		CELL_EM_AT=
	fi
	if [ -n "$CELL_UNK_AT" ] && [ "$1" -ge "$CELL_UNK_AT" ] && [ $(($1 - CELL_UNK_AT)) -ge "$CELL_AFTER" ]; then
		CELL_UNK_AT=
	fi
}

# cell_word NOW: the module's word on the calls of the last 5 minutes,
# "KIND UNTIL": "emergency END" (END: when Welcome may stop waiting for
# it, 5 minutes after the look that saw the sign or its end, or the last
# call-like event since); "unknown 0" (no time since boot, the last look
# could not read the state, or a doubt kept: cell_note); "ordinary 0" (a
# call-like event in the last 5 minutes, every call classified as an
# ordinary call in a Phone-mode session); "none 0". In this order:
# emergency, unknown, ordinary, none.
cell_word() {
	if [ "$1" -le 0 ]; then
		echo "unknown 0"
	elif [ -n "$CELL_EM_AT" ]; then
		echo "emergency $((CELL_EM_AT + CELL_AFTER))"
	elif [ -n "$CELL_UNK_AT" ]; then
		echo "unknown 0"
	else
		case $CL_CALL:$CL_CBM in
		[01]:[01])
			if [ -n "$CELL_LAST" ]; then echo "ordinary 0"; else echo "none 0"; fi
			;;
		*) echo "unknown 0" ;;
		esac
	fi
}

# cell_hold NOW: print why a radio-off or airplane step must wait, and
# return 0; return 1 when nothing holds it. In this order: unknown (the
# state cannot be read, or the time since boot cannot: NOW 0), call,
# callback, recent (less than CELL_AFTER seconds since CELL_LAST).
cell_hold() {
	case $CL_CALL:$CL_CBM in [01]:[01]) ;; *)
		echo unknown
		return 0
		;;
	esac
	if [ "$1" -le 0 ]; then
		echo unknown
		return 0
	fi
	if [ "$CL_CALL" = 1 ]; then
		echo call
		return 0
	fi
	if [ "$CL_CBM" = 1 ]; then
		echo callback
		return 0
	fi
	if [ -n "$CELL_LAST" ] && { [ "$1" -lt "$CELL_LAST" ] || [ $(($1 - CELL_LAST)) -lt "$CELL_AFTER" ]; }; then
		echo recent
		return 0
	fi
	return 1
}

# cell_hold_text REASON: the hold in words, for the module's log (never in
# status.json, which every app can read: a call is nobody's business).
cell_hold_text() {
	case $1 in
	unknown) echo "the call state cannot be read" ;;
	call) echo "a call is ringing, being set up, active or on hold" ;;
	callback) echo "emergency callback mode" ;;
	recent) echo "less than 5 minutes after a call, callback mode or a switch-on by something else" ;;
	esac
}

# cell_boot_value NOW: the enable_cellular_on_boot the watch keeps: 1 while
# cell_hold holds and the last look did not read the radio off (a restart
# of the phone process then keeps the radio on), 0 otherwise.
cell_boot_value() {
	if [ "$CL_RADIO" != off ] && cell_hold "$1" >/dev/null; then echo 1; else echo 0; fi
}

# cell_want: what the cell radio should be: "failsafe" while the fail-safe
# waits to switch it off; "on" in a Phone-mode session (cell_effective
# "phone" or "data": after Start only, decision D12, and only as far as
# the gate allows), "leave" there once the fail-safe has switched the
# radios off (the person decides from then on); "off" otherwise.
cell_want() {
	case $RADIOS in wanted | waiting)
		echo failsafe
		return 0
		;;
	esac
	case $(cell_effective) in phone | data)
		if [ -z "$RADIOS" ]; then echo on; else echo leave; fi
		return 0
		;;
	esac
	echo off
}

# cell_decide NOW: print the cell radio's next step: none; look (a step
# that nothing holds by the last look needs a look taken in this turn,
# whose NOW is the look's time, before it is taken); narrow (the
# list to the cell radio, once airplane mode has read off for CELL_STEADY
# seconds; before that, "wait narrow" for steps that need it); keys (Phone
# mode, the radio already on); off, power (Phone mode's switch-on) or
# failsafe, or "held REASON" while cell_hold holds them.
cell_decide() {
	_cd_now=$1
	case $CELL_AIR in 0 | 1) ;; *)
		echo none
		return 0
		;;
	esac
	if [ -z "$CELL_LOOKED" ]; then
		echo look
		return 0
	fi
	_cd_step=none
	case $(cell_want) in
	failsafe) _cd_step=failsafe ;;
	off)
		if [ "$CELL_AIR" = 0 ]; then
			case $CL_RADIO in off | wait) ;; *) _cd_step=off ;; esac
		fi
		;;
	on)
		if [ "$CELL_ON_DONE" = 0 ]; then
			if [ "$CL_RADIO" = on ]; then _cd_step=keys; else _cd_step=power; fi
		elif [ "$CELL_AIR" = 0 ] && [ "$CL_RADIO" = off ]; then
			# The phone process restarted and read enable_cellular_on_boot=0.
			_cd_step=power
		fi
		;;
	esac
	if [ "$CELL_NARROW" != 1 ] && [ "$CELL_AIR" = 0 ]; then
		if [ "$_cd_now" -ge "$CELL_AIR_OFF_AT" ] && [ $((_cd_now - CELL_AIR_OFF_AT)) -ge "$CELL_STEADY" ]; then
			echo narrow
			return 0
		fi
		case $_cd_step in off | power)
			echo "wait narrow"
			return 0
			;;
		esac
	fi
	case $_cd_step in none | keys)
		echo "$_cd_step"
		return 0
		;;
	esac
	# Held by the last look: only a later look (at its time) or the clock
	# can end it. Free by the last look: one try per 10 seconds, and a
	# look taken in this turn decides. A look from an earlier turn is never
	# used: NOW is read once, at the start of a turn, so even one that reads
	# a second or two old can be several seconds old, and a call could have
	# begun to ring since.
	if _cd_why=$(cell_hold "$_cd_now"); then
		echo "held $_cd_why"
		return 0
	fi
	if [ -n "$CELL_TRY_AT" ] && [ "$_cd_now" -ge "$CELL_TRY_AT" ] && [ $((_cd_now - CELL_TRY_AT)) -lt 10 ]; then
		echo none
		return 0
	fi
	if [ "$CELL_LOOKED" != "$_cd_now" ]; then
		echo look
		return 0
	fi
	echo "$_cd_step"
}

# cell_keys: mobile data off again after a switch-on, for every SIM Android
# knows (a SIM it had not seen gets its key), and mobile_data_always_on 0.
# No radio is switched: allowed during a hold. (enable_cellular_on_boot is
# cell_step's, which keeps it by cell_boot_value.)
cell_keys() {
	settings_put mobile_data_always_on 0
	mobile_data_off
}

# cell_narrow: airplane mode switches the cell radio only.
cell_narrow() { settings_put airplane_mode_radios "$CELL_RADIOS"; }

# cell_off: the cell radio off, through airplane mode. Callers check the
# hold first, and that the list is narrowed (or, for the fail-safe, that
# Wi-Fi going off too is wanted).
cell_off() { airplane_set enable; }

# cell_power: Phone mode's switch-on (after Start only). Mobile data off
# first, for every SIM Android knows; then Android's airplane-mode path:
# with airplane mode on, 'disable' (the phone process switches the radio
# on); with it off, 'enable' then 'disable' (the radio has been off since
# power-on, which the phone process only undoes on an airplane-mode
# change). enable_cellular_on_boot, which that path sets to 1, is put back
# to 0 by cell_step at its next turn (unless a hold has begun meanwhile).
cell_power() {
	settings_put mobile_data_always_on 0
	mobile_data_off
	if [ "$CELL_AIR" = 0 ]; then
		airplane_set enable || return 1
	fi
	airplane_set disable
}

# cell_reset: at shutdown only: airplane mode stored off, so that Wi-Fi
# starts with its copy off at the next start, and cell_on stored as "on"
# (1), so that the phone process, which reads it with airplane mode at its
# start, does not switch the radio on (it would with 2, "off for airplane
# mode"). No broadcast: nothing switches now; with
# enable_cellular_on_boot=0 the next start has the radio off.
cell_reset() {
	settings_put cell_on 1
	settings_put airplane_mode_on 0
}

# cell_update NOW: a look, taken into the watch.
cell_update() {
	_cu_was=$CELL_RADIO
	cell_look
	cell_note "$1"
	CELL_LOOKED=$1
	if _cu_v=$(setting_get airplane_mode_radios); then
		if [ "$_cu_v" = "$CELL_RADIOS" ]; then CELL_NARROW=1; else CELL_NARROW=0; fi
	fi
	_cu_v=1
	[ "$CL_CALL" != unknown ] || _cu_v=0
	if [ "$_cu_v" != "$CELL_READ" ]; then
		if [ "$_cu_v" = 0 ]; then
			log "cell: the call state cannot be read; nothing switches the radio off until it can, and for 5 minutes after"
		elif [ -n "$CELL_READ" ]; then
			log "cell: the call state can be read again"
		fi
		CELL_READ=$_cu_v
	fi
	if [ "$CL_RADIO" != "$_cu_was" ]; then
		case $CL_RADIO in
		on)
			log "cell: the cell radio is on; mobile data off again"
			cell_keys
			;;
		off) log "cell: the cell radio is off" ;;
		esac
	fi
	if [ "$CL_CALL" = unknown ]; then
		CELL_LOOK_NEXT=$(($1 + CELL_LOOK_FAILED))
	elif [ "$CL_RADIO" = off ] && [ "$RADIOS" != waiting ] && ! cell_hold "$1" >/dev/null; then
		CELL_LOOK_NEXT=$(($1 + CELL_LOOK_IDLE))
	else
		CELL_LOOK_NEXT=$(($1 + CELL_LOOK_BUSY))
	fi
}

# cell_data_step NOW: mobile data for the session's Internet (WEL8). In a
# session whose Internet is mobile data (cell_effective "data"): on for
# the default data SIM (mobile_data_on), once the module's switch-on is
# done, the last look read the radio on, the firewall is live and the
# fail-safe holds no radio; again after each of the module's own
# mobile-data-off writes (a radio switch-on, a SIM change: CELL_DATA_ON
# back to 0). Not a radio step: no hold applies, and it never waits for
# one. The person switching mobile data off in Settings is respected until
# the module's next own write. In every other session: off at once if the
# module had switched it on (the gate was lowered), and off again whenever
# a look that did not read the radio off finds it stored on
# (cell_data_check): Internet is a choice made at Start.
cell_data_step() {
	if [ "$(cell_effective)" = data ]; then
		[ "$CELL_DATA_ON" = 0 ] || return 0
		[ "$CELL_ON_DONE" = 1 ] && [ "$CL_RADIO" = on ] && [ "${S_FW_STATE:-}" = live ] && [ -z "$RADIOS" ] ||
			return 0
		mobile_data_on || return 0
		CELL_DATA_ON=1
		log "cell: mobile data on (the session's Internet is mobile data)"
		return 0
	fi
	if [ "$CELL_DATA_ON" = 1 ]; then
		mobile_data_off
		log "cell: mobile data off (this phone's gate no longer allows it)"
	fi
	[ "$CELL_LOOKED" = "$1" ] && [ "$CL_RADIO" != off ] || return 0
	cell_data_check
}

# cell_data_check: mobile data stored on for any SIM (mobile_data or
# mobile_data<subId> = 1: the person in Settings, an app allowed to, a new
# SIM's default) is switched off again. 'settings' is native (no Java
# start), so this is cheap.
cell_data_check() {
	settings_list | grep -q -E '^mobile_data[0-9]*=1$' || return 0
	mobile_data_off
	log "cell: mobile data was switched on; off again (this session's Internet is not mobile data)"
}

# cell_step NOW: one turn of the cell radio's watch (service.sh, at every
# turn once the framework has answered).
cell_step() {
	_cs_now=$1
	# The module's files are gone (Magisk itself uninstalled while this
	# loop still runs): the stored values are uninstall.sh's from now on.
	[ -f "$SETTINGS_CONF" ] || return 0
	cell_gate_step
	# Without the time since boot every step is held (cell_hold); once it
	# can be read again, the 5 minutes start from then.
	if [ "$_cs_now" -le 0 ]; then
		CELL_CLOCKLESS=1
	elif [ "$CELL_CLOCKLESS" = 1 ]; then
		CELL_CLOCKLESS=0
		CELL_LAST=$_cs_now
		CELL_UNK_AT=$_cs_now
		[ -z "$CELL_EM_AT" ] || CELL_EM_AT=$_cs_now
	fi
	# Cheap reads at every turn; a change brings the next look forward.
	_cs_v=$(airplane_get) || _cs_v=
	if [ "$_cs_v" != "$CELL_AIR" ]; then
		if [ "$CELL_AIR" = 1 ] && [ "$_cs_v" = 0 ] && ! cell_mine "$_cs_now"; then
			CELL_LAST=$_cs_now
			CELL_UNK_AT=$_cs_now
			[ -z "$CELL_EM_AT" ] || CELL_EM_AT=$_cs_now
			log "cell: airplane mode switched off by something else; the radio stays on for at least 5 minutes"
		fi
		[ "$_cs_v" = 0 ] && CELL_AIR_OFF_AT=$_cs_now
		CELL_AIR=$_cs_v
		CELL_LOOK_NEXT=0
	fi
	# enable_cellular_on_boot set to something else than the watch left
	# (Android's airplane-mode path writes 1 whenever it switches the radio
	# on): mobile data off again, and a look. What the watch keeps there is
	# decided below, once the look is in.
	if _cs_boot=$(setting_get enable_cellular_on_boot); then
		if [ "$CELL_BOOT" != unread ] && [ "$_cs_boot" != "$CELL_BOOT" ] && [ "$_cs_boot" != 0 ]; then
			cell_keys
			CELL_LOOK_NEXT=0
			log "cell: enable_cellular_on_boot changed to ${_cs_boot:-unset} by something else (a switch-on); mobile data off again"
		fi
		CELL_BOOT=$_cs_boot
	else
		_cs_boot=unread
	fi
	_cs_v=$(getprop ril.cdma.inecmmode 2>/dev/null)
	if [ "$_cs_v" != "$CELL_ECM" ]; then
		CELL_ECM=$_cs_v
		CELL_LOOK_NEXT=0
	fi
	_cs_v=$(getprop gsm.sim.state 2>/dev/null)
	if [ "$_cs_v" != "$CELL_SIM" ]; then
		# A SIM came, went or was unlocked: mobile data off for it before
		# its radio may come on. (The first reading follows apply_settings,
		# which has just done it.)
		if [ -n "$CELL_SIM" ]; then
			log "cell: a SIM's state changed; mobile data off for every SIM"
			mobile_data_off
		fi
		CELL_SIM=$_cs_v
		CELL_LOOK_NEXT=0
	fi
	[ "$_cs_now" -lt "$CELL_LOOK_NEXT" ] || cell_update "$_cs_now"

	# The fail-safe: Wi-Fi and mobile data off at once (as soon as the
	# framework answers); the cell radio and Bluetooth when nothing holds
	# them.
	if [ "$RADIOS" = wanted ] && framework_ready; then
		radios_off_now
		RADIOS=waiting
		S_PROBLEM="${S_PROBLEM:+$S_PROBLEM; }the firewall could not be loaded: Wi-Fi off"
		log "radios: Wi-Fi and mobile data off; the cell radio and Bluetooth follow when no call holds them"
	fi

	_cs_looked=0
	while :; do
		_cs_do=$(cell_decide "$_cs_now")
		[ "$_cs_do" = look ] || break
		[ "$_cs_looked" = 0 ] || break
		cell_update "$_cs_now"
		_cs_looked=1
	done
	case $_cs_do in
	'held '*)
		_cs_v=${_cs_do#held }
		if [ "$_cs_v" != "$CELL_HELD" ]; then
			CELL_HELD=$_cs_v
			log "cell: switching the radio waits, held: $_cs_v ($(cell_hold_text "$_cs_v"))"
		fi
		;;
	*) CELL_HELD= ;;
	esac
	# enable_cellular_on_boot, by the look just taken: 1 while a hold lasts
	# and the radio is not off, so that a restart of the phone process does
	# not switch it off then; 0 otherwise, so before any switch-off below.
	if [ "$_cs_boot" != unread ]; then
		_cs_v=$(cell_boot_value "$_cs_now")
		if [ "$_cs_boot" != "$_cs_v" ] && settings_put enable_cellular_on_boot "$_cs_v"; then
			CELL_BOOT=$_cs_v
			if [ "$_cs_v" = 1 ]; then
				log "cell: enable_cellular_on_boot 1 while the hold lasts (a restart of the phone process keeps the radio on)"
			else
				log "cell: enable_cellular_on_boot 0 again (the radio off from the next start)"
			fi
		fi
	fi
	# After an airplane step, the watch takes the airplane mode it asked for
	# as the last reading: if airplane mode then reads otherwise, something
	# else changed it (the emergency path right after the step, the person),
	# and that counts as an event even when it happens before the next turn.
	# The radio takes a few seconds to power down: the next look waits.
	case $_cs_do in
	narrow)
		cell_narrow
		CELL_NARROW=1
		log "cell: airplane mode's radio list narrowed to the cell radio"
		;;
	keys)
		cell_keys
		CELL_ON_DONE=1
		log "cell: Phone mode: the radio is already on; mobile data off"
		;;
	off)
		CELL_TRY_AT=$_cs_now
		cell_off
		CELL_AIR=1
		CELL_LOOK_NEXT=$((_cs_now + CELL_LOOK_BUSY))
		log "cell: the cell radio off (airplane mode, for the cell radio only)"
		;;
	power)
		CELL_TRY_AT=$_cs_now
		CELL_MINE_AT=$_cs_now
		cell_power
		[ "$CELL_AIR" = 0 ] || CELL_AIR_OFF_AT=$_cs_now
		CELL_AIR=0
		CELL_RADIO=on
		CELL_ON_DONE=1
		CELL_LOOK_NEXT=0
		log "cell: Phone mode: the cell radio on, mobile data off"
		;;
	failsafe)
		CELL_TRY_AT=$_cs_now
		if [ "$CELL_AIR" != 1 ]; then
			cell_off
			CELL_AIR=1
			CELL_LOOK_NEXT=$((_cs_now + CELL_LOOK_BUSY))
		fi
		bluetooth_off
		RADIOS=switched
		S_PROBLEM="${S_PROBLEM:+$S_PROBLEM; }the firewall could not be loaded: cellular radio and Bluetooth off"
		log "radios: the cell radio (airplane mode) and Bluetooth off"
		;;
	esac
	# shellcheck disable=SC2034 # read by service.sh
	if [ "$RADIOS" = waiting ]; then
		P_CELL="cellular radio and Bluetooth off shortly"
	else
		P_CELL=
	fi
	cell_data_step "$_cs_now"
	ims_step "$_cs_now"
	cell_forget "$_cs_now"
}

# --- The module's word to Welcome (MOD11) -------------------------------------------
#
# After a look, root calls Welcome's provider:
#   content call --user 0 --uri content://org.antumbra.welcome.state \
#     --method module_word --extra v:i:1 --extra calls:s:KIND \
#     --extra at:l:AT --extra until:l:UNTIL --extra ims:s:IMS --extra ims_at:l:IMS_AT
# Welcome takes it only from uid 0 (the binder's uid, which no app can
# fake), keeps it in memory, answers "Result: Bundle[{v=1}]" and offers no
# way to read it back. AT is the look's time since boot (/proc/uptime,
# which is Welcome's elapsedRealtime clock). Nothing of it is written to a
# file, status.json, a property or the log; no other app sees root's
# command line (/proc is mounted hidepid=2).

# word_send EXTRA...: 'content call' to Welcome's provider with the
# module_word method and these --extra arguments; prints what the tool
# prints on standard output. Bounded at 10 s ('content' starts a Java
# process, about a second).
word_send() {
	$TB timeout 10 /system/bin/content call --user 0 --uri "$WORD_URI" --method "$WORD_METHOD" "$@" 2>/dev/null
}

# welcome_tell KIND AT UNTIL IMS IMS_AT: give Welcome the word. True only if
# Welcome answered exactly "Result: Bundle[{v=1}]": 'content' reports a
# refusal or a missing provider on standard error and exits 0.
welcome_tell() {
	_wt=$(word_send --extra v:i:1 --extra "calls:s:$1" --extra "at:l:$2" --extra "until:l:$3" \
		--extra "ims:s:$4" --extra "ims_at:l:$5")
	[ "$_wt" = 'Result: Bundle[{v=1}]' ]
}

# cell_tell NOW: in a turn that took a look, tell Welcome the word: when it
# changed (the first turn included, which replaces a word an earlier run
# left); after every look while it is "emergency" (its end moves on);
# after every look while it is "ordinary" outside a call (Welcome uses an
# ordinary word for 30 s only, and its process may have restarted); every
# CELL_IMS_EVERY seconds while there is an IMS reading. During a call an
# unchanged "ordinary" is not told again: Welcome waits during a call
# whatever the word says, and a word from a look before the call's end
# covers nothing; the first look after the call tells it again. While
# Welcome does not take the word (a Welcome without module_word answers
# "Result: null"), once every WORD_RETRY seconds, and at once for an
# emergency word or a word of another kind than the last try (Welcome may
# still hold an earlier word: an ordinary one counts for 30 s). Each word
# Welcome skips only makes it wait as it would without the module. Only
# while Welcome is the device owner (the authority is then Welcome's).
# Logs that telling failed and that it works again, never the word.
cell_tell() {
	_ct_now=$1
	[ "$CELL_LOOKED" = "$_ct_now" ] || return 0
	_ct_w=$(cell_word "$_ct_now")
	_ct_k=${_ct_w%% *}
	_ct_new="$_ct_w $CELL_IMS $CELL_IMS_AT"
	_ct_go=0
	if [ "$CELL_WORD_BAD" = 1 ]; then
		[ "$_ct_k" != emergency ] || _ct_go=1
		[ "$_ct_k" = "$CELL_BAD_KIND" ] || _ct_go=1
		if [ "$_ct_now" -lt "$CELL_BAD_AT" ] || [ $((_ct_now - CELL_BAD_AT)) -ge "$WORD_RETRY" ]; then
			_ct_go=1
		fi
	else
		[ "$_ct_new" = "$CELL_WORD" ] || _ct_go=1
		case $_ct_k in
		emergency) _ct_go=1 ;;
		ordinary) [ "$CL_CALL" = 1 ] || _ct_go=1 ;;
		esac
		if [ "$CELL_IMS" != off ] && { [ -z "$CELL_TOLD_AT" ] || [ $((_ct_now - CELL_TOLD_AT)) -ge "$CELL_IMS_EVERY" ]; }; then
			_ct_go=1
		fi
	fi
	[ "$_ct_go" = 1 ] || return 0
	welcome_is_owner || return 0
	if welcome_tell "$_ct_k" "$_ct_now" "${_ct_w#* }" "$CELL_IMS" "$CELL_IMS_AT"; then
		CELL_WORD=$_ct_new
		CELL_TOLD_AT=$_ct_now
		if [ "$CELL_WORD_BAD" = 1 ]; then
			CELL_WORD_BAD=0
			log "cell: Welcome takes the module's word again"
		fi
	else
		CELL_BAD_AT=$_ct_now
		CELL_BAD_KIND=$_ct_k
		if [ "$CELL_WORD_BAD" = 0 ]; then
			CELL_WORD_BAD=1
			log "cell: Welcome did not take the module's word; Quick power off waits as it would without it"
		fi
	fi
}

# --- The module's word on the cell radio to Welcome (WEL8) ---------------------------
#
# Root calls Welcome's provider, as for the word on the calls:
#   content call --user 0 --uri content://org.antumbra.welcome.state \
#     --method module_cell --extra v:i:1 --extra gate:s:GATE \
#     --extra cell:s:CELL --extra radio:s:RADIO --extra at:l:AT
# GATE is this phone's gate now (cell_gate: off, phone, data); CELL what
# the module carries out (cell_effective: none before Start, then off,
# phone or data); RADIO the radio at the last look (on, off, wait for
# unavailable, unknown) and AT that look's time since boot (0 before the
# first look). Welcome offers Phone and mobile data only as far as GATE
# allows, and shows RADIO as the cellular radio's line. Welcome takes it
# from uid 0 only and keeps it in memory; nothing of it goes into a file,
# status.json, a property or the log (none of it is about calls, but every
# app can read status.json and properties, and the SIM's state and the
# radio are the person's business).

# cell_send EXTRA...: 'content call' to Welcome's provider with the
# module_cell method; prints what the tool prints on standard output.
# Bounded at 10 s.
cell_send() {
	$TB timeout 10 /system/bin/content call --user 0 --uri "$WORD_URI" --method "$CELL_OFFER_METHOD" "$@" 2>/dev/null
}

# cell_offer_tell NOW: tell Welcome the gate, what the module carries out
# and the radio as the last look read it: when any of them changed (the
# first turn included), when Welcome's process started again before Start
# (its session_id changed: the new process holds no word), and every
# CELL_OFFER_EVERY seconds, so that Welcome can tell a live reading from an
# old one. While Welcome does not take it, again after 30 s, then after
# twice as long each time, up to CELL_OFFER_EVERY: a passing failure (a
# Java start that took longer than 10 s) costs half a minute, a Welcome
# from before WEL8 (it answers "Unknown method") one try every 5 minutes.
# The refusal and the recovery are logged once each, never the word. Only
# while Welcome is the device owner. The gate told is "off" while the
# module reads Welcome's row without the cell column (WELCOME_OLD): it
# carries out nothing above off for such a Welcome's sessions, so a newer
# Welcome must not offer more until the module reads its row with the
# column. Sets CELL_OFFER_TOLD to NOW when it tried (service.sh then checks
# the ports again).
cell_offer_tell() {
	_co_now=$1
	_co_gate=$CELL_GATE
	[ "$WELCOME_OLD" != 1 ] || _co_gate=off
	_co_cell=$(cell_effective)
	_co_at=${CELL_LOOKED:-0}
	case $_co_at in '' | *[!0-9]*) _co_at=0 ;; esac
	# Only the four words Welcome takes: anything else reads "unknown".
	_co_radio=$CL_RADIO
	case $_co_radio in on | off | wait) ;; *) _co_radio=unknown ;; esac
	_co_new="$_co_gate $_co_cell $_co_radio $_co_at"
	_co_go=0
	if [ "$CELL_OFFER_BAD" = 1 ]; then
		if [ "$_co_now" -lt "$CELL_OFFER_BAD_AT" ] || [ $((_co_now - CELL_OFFER_BAD_AT)) -ge "$CELL_OFFER_WAIT" ]; then
			_co_go=1
		fi
	else
		# A new look alone (AT) is no change: the word goes again when its
		# gate, cell or radio changed.
		[ "${_co_new% *}" = "${CELL_OFFER% *}" ] || _co_go=1
		[ "$WELCOME_SID" = "$CELL_OFFER_SID" ] || _co_go=1
		if [ -z "$CELL_OFFER_AT" ] || [ "$_co_now" -lt "$CELL_OFFER_AT" ] ||
			[ $((_co_now - CELL_OFFER_AT)) -ge "$CELL_OFFER_EVERY" ]; then
			_co_go=1
		fi
	fi
	[ "$_co_go" = 1 ] || return 0
	welcome_is_owner || return 0
	# shellcheck disable=SC2034 # read by service.sh
	CELL_OFFER_TOLD=$_co_now
	_co_out=$(cell_send --extra v:i:1 --extra "gate:s:$_co_gate" --extra "cell:s:$_co_cell" \
		--extra "radio:s:$_co_radio" --extra "at:l:$_co_at")
	if [ "$_co_out" = 'Result: Bundle[{v=1}]' ]; then
		CELL_OFFER=$_co_new
		CELL_OFFER_AT=$_co_now
		CELL_OFFER_SID=$WELCOME_SID
		if [ "$CELL_OFFER_BAD" = 1 ]; then
			CELL_OFFER_BAD=0
			log "cell: Welcome takes the module's word on the cell radio again"
		fi
	else
		CELL_OFFER_BAD_AT=$_co_now
		if [ "$CELL_OFFER_BAD" = 1 ]; then
			CELL_OFFER_WAIT=$((CELL_OFFER_WAIT * 2))
			[ "$CELL_OFFER_WAIT" -le "$CELL_OFFER_EVERY" ] || CELL_OFFER_WAIT=$CELL_OFFER_EVERY
		else
			CELL_OFFER_BAD=1
			CELL_OFFER_WAIT=$CELL_OFFER_RETRY
			log "cell: Welcome did not take the module's word on the cell radio (an older Welcome?); it offers no Phone mode then"
		fi
	fi
}

# ims_dump: the phone process's own dump (TelephonyDebugService, which
# PhoneGlobals starts with the phone process), bounded at 8 s. It is large
# (every phone, local logs): read through a pipe only.
ims_dump() {
	$TB timeout 8 /system/bin/dumpsys -t 6 activity service com.android.phone/com.android.phone.TelephonyDebugService 2>/dev/null
}

# ims_block_end: ims_state's helper, at the end of an ImsPhone block.
ims_block_end() {
	[ "$_im_in" = 1 ] || return 0
	_im_in=0
	[ "$_im_n" = 1 ] || return 1
	case $_im_st in
	0 | 1) ;;
	2)
		case $_im_last in
		WWAN) _im_b=cell ;;
		WLAN) _im_b=wifi ;;
		*) _im_b=registered ;;
		esac
		if [ -z "$_im_bear" ]; then
			_im_bear=$_im_b
		elif [ "$_im_bear" != "$_im_b" ]; then
			_im_bear=registered
		fi
		;;
	*) return 1 ;;
	esac
}

# ims_state: read ims_dump's output on standard input and print the IMS
# (VoLTE) registration: "cell" (registered over the cell network, WWAN),
# "wifi" (over Wi-Fi, WLAN: Wi-Fi calling), "registered" (the bearer not
# known, or two phones on different ones) or "none" (no phone registered).
# Returns 1 unless there is at least one "ImsPhone:" block and each has
# exactly one "mImsMmTelRegistrationState = 0|1|2" (not registered,
# registering, registered; Android 17's emergency registration line is
# another key and is not read). The bearer is that of the block's last
# handleIms... line in its Registration Log.
ims_state() {
	_im_in=0
	_im_blocks=0
	_im_bear=
	while IFS= read -r _im_l; do
		_im_l=${_im_l#"${_im_l%%[! ]*}"}
		case $_im_l in
		ImsPhone:)
			ims_block_end || return 1
			_im_in=1
			_im_blocks=$((_im_blocks + 1))
			_im_n=0
			_im_st=
			_im_last=
			;;
		'++++'*) ims_block_end || return 1 ;;
		'mImsMmTelRegistrationState = '*)
			[ "$_im_in" = 1 ] || return 1
			_im_n=$((_im_n + 1))
			_im_st=${_im_l#*= }
			;;
		*'handleImsRegistered: '*'imsTransportType='*)
			[ "$_im_in" = 0 ] || _im_last=${_im_l##*imsTransportType=}
			;;
		*'handleImsRegistering: '* | *'handleImsUnregistered: '*)
			[ "$_im_in" = 0 ] || _im_last=-
			;;
		esac
	done
	ims_block_end || return 1
	[ "$_im_blocks" -gt 0 ] || return 1
	echo "${_im_bear:-none}"
}

# ims_step NOW: the IMS registration for Welcome (WEL8's VoLTE line). In a
# Phone-mode session only, after a look taken in this turn, once the
# module's switch-on is done, with the radio on and nothing holding it (no
# heavy dump of the phone process during a call, callback mode or the 5
# minutes after), at most every CELL_IMS_EVERY seconds; an unreadable dump
# gives "unknown". Outside Phone mode (cell_effective neither "phone" nor
# "data": before Start, Phone off, or a gate that does not allow it) "off".
ims_step() {
	case $(cell_effective) in
	phone | data) ;;
	*)
		CELL_IMS=off
		CELL_IMS_AT=0
		return 0
		;;
	esac
	[ "$CELL_LOOKED" = "$1" ] && [ "$CELL_ON_DONE" = 1 ] && [ "$CL_RADIO" = on ] || return 0
	[ "$1" -ge "$CELL_IMS_NEXT" ] || return 0
	! cell_hold "$1" >/dev/null || return 0
	CELL_IMS_NEXT=$(($1 + CELL_IMS_EVERY))
	CELL_IMS=$(ims_dump | ims_state) || CELL_IMS=unknown
	CELL_IMS_AT=$1
}

# cell_shutdown NOW: once Android has begun to shut down, store airplane
# mode off and cell_on=1 for the next start (cell_reset), unless a call,
# callback mode or a recent call holds it, or the state cannot be read
# (then the next start keeps airplane mode on, and Wi-Fi's copy with it).
cell_shutdown() {
	_cx_air=$(airplane_get) || return 0
	_cx_on=$(setting_get cell_on) || return 0
	if [ "$_cx_air" = 0 ] && { [ -z "$_cx_on" ] || [ "$_cx_on" = 1 ]; }; then
		return 0
	fi
	cell_update "$1"
	if _cx_why=$(cell_hold "$1"); then
		log "shutdown: airplane mode left as it is, held: $_cx_why ($(cell_hold_text "$_cx_why"))"
		return 0
	fi
	cell_reset
	log "shutdown: airplane mode stored off and cell_on 1, without a broadcast; the radio stays off at the next start"
}

# --- Apps with carrier privileges: the live list for Welcome (MOD10) -------------------
#
# Android gives carrier privileges from three sources
# (CarrierPrivilegesTracker): the SIM's own access rules (an eSIM profile's
# among them), the carrier configuration's certificate list and test
# overrides. Welcome, as the device owner, can read only the second (WEL9's
# CarrierConfigSource); the others are @SystemApi. The tracker sends its
# whole set, package names and uids, to the telephony registry, whose dump
# prints it for each phone:
#   mCarrierPrivilegeState=<packages=[a.b, c.d], uids=[10123, 10124]>
# the names in clear on a debuggable build (LineageOS's userdebug builds,
# the emulator), "[***, size=N]" otherwise; the uids always. The module
# reads that line (one native dump, no Java start) and tells Welcome the
# packages, through its provider as for its other words:
#   content call --user 0 --uri content://org.antumbra.welcome.state \
#     --method module_carrier --extra v:i:1 --extra packages:s:a.b,c.d \
#     --extra at:l:AT
# Welcome refuses those WEL9 may refuse (hidden, their data kept; never a
# system app, Welcome itself or the default phone or SMS app). Read in
# every mode, not only in Phone mode: the SIM, and its access rules with
# it, is read with the radio off too (the radio's power is not the card's),
# and a read costs one native dump every 5 minutes. Nothing of it goes
# into status.json, a property, a file or the log (the log says only that
# Welcome did or did not take a list, never what it holds).
PRIV_METHOD=module_carrier
# Seconds between reads; a read this soon after the SIM's state or the
# installed packages changed (the tracker updates the registry a moment
# after them); seconds between looks at packages.list's time; seconds
# between tries while Welcome does not take the list; at most this many
# packages (more reads as unreadable).
PRIV_EVERY=300
PRIV_SOON=15
PRIV_STAT_EVERY=30
PRIV_RETRY=300
PRIV_MAX=200
# Package names with their uids, as PackageManager writes them for native
# code (Settings.writePackageListLPr: "NAME UID ..."); root may read it.
PKG_LIST=/data/system/packages.list
PRIV_NEXT=0        # uptime of the next read (0: at the first turn)
PRIV_LIST=         # the packages at the last read that could read them, "a.b,c.d" (empty: none)
PRIV_READ=         # 1 or 0: whether the last read could read them (empty: no read yet)
PRIV_TOLD=         # the list Welcome took last (empty: none, which is what Welcome holds at its start)
PRIV_WELCOME=      # Welcome's process when it took it, "PID:START" (proc_of)
PRIV_BAD=0         # 1 while Welcome does not take it (logged once)
PRIV_BAD_AT=0      # uptime of the last try Welcome did not take
PRIV_BAD_LIST=     # that try's list
PRIV_SIM=          # gsm.sim.state (cell_step's CELL_SIM) at the last turn
PRIV_PKGS=         # packages.list's time at the last look (empty: not looked at yet)
PRIV_STAT_NEXT=0   # uptime of the next look at it
PRIV_TURN=         # uptime of the last turn that read the list or told it (service.sh checks the ports again then)

# priv_name_ok NAME: NAME is a package name as Android takes it: segments of
# letters, digits and "_" joined by dots, each beginning with a letter.
priv_name_ok() {
	case $1 in '' | [!A-Za-z]* | *[!A-Za-z0-9_.]* | *. | *.[!A-Za-z]*) return 1 ;; esac
	return 0
}

# priv_state: read 'dumpsys telephony.registry' on standard input and print
# the apps with carrier privileges, one line each: "p NAME" for a package
# named in clear, "u UID" for each uid of a phone whose names are hidden
# ("[***, size=N]": a build that is not debuggable). Only the "last known
# state" part is read, and in it only mCarrierPrivilegeState (the dump
# also holds numbers and cells, which are read past). Returns 1 unless
# there is at least one phone, each with exactly one such line of that
# form, with valid names and uids (decimal, no leading zero).
priv_state() {
	_ps_in=0
	_ps_phones=0
	_ps_n=0
	_ps_out=
	while IFS= read -r _ps_l; do
		case $_ps_l in
		'last known state:')
			_ps_in=1
			continue
			;;
		'local logs:') break ;;
		esac
		[ "$_ps_in" = 1 ] || continue
		_ps_l=${_ps_l#"${_ps_l%%[! ]*}"}
		case $_ps_l in
		'Phone Id='*)
			[ "$_ps_phones" = 0 ] || [ "$_ps_n" = 1 ] || return 1
			_ps_phones=$((_ps_phones + 1))
			_ps_n=0
			;;
		mCarrierPrivilegeState=*)
			[ "$_ps_phones" -gt 0 ] && [ "$_ps_n" = 0 ] || return 1
			_ps_n=1
			_ps_v=${_ps_l#mCarrierPrivilegeState=}
			case $_ps_v in '<packages=['*'], uids=['*']>') ;; *) return 1 ;; esac
			_ps_p=${_ps_v#'<packages=['}
			_ps_p=${_ps_p%%'], uids=['*}
			_ps_u=${_ps_v#*'], uids=['}
			_ps_u=${_ps_u%']>'}
			# No empty entry (an empty list is "[]").
			case "$_ps_p|$_ps_u" in ', '* | *', |'* | *', , '* | *'|, '* | *', ') return 1 ;; esac
			_ps_k=p
			case $_ps_p in '***, size='*)
				case ${_ps_p#'***, size='} in '' | *[!0-9]*) return 1 ;; esac
				_ps_k=u
				;;
			esac
			# The uids always checked; told for a phone whose names are hidden.
			_ps_x=$_ps_u
			while [ -n "$_ps_x" ]; do
				_ps_y=${_ps_x%%', '*}
				if [ "$_ps_y" = "$_ps_x" ]; then _ps_x=; else _ps_x=${_ps_x#*', '}; fi
				case $_ps_y in '' | 0?* | *[!0-9]*) return 1 ;; esac
				[ "$_ps_k" = p ] || _ps_out="${_ps_out}u $_ps_y
"
			done
			[ "$_ps_k" = p ] || continue
			while [ -n "$_ps_p" ]; do
				_ps_y=${_ps_p%%', '*}
				if [ "$_ps_y" = "$_ps_p" ]; then _ps_p=; else _ps_p=${_ps_p#*', '}; fi
				priv_name_ok "$_ps_y" || return 1
				_ps_out="${_ps_out}p $_ps_y
"
			done
			;;
		esac
	done
	[ "$_ps_phones" -gt 0 ] && [ "$_ps_n" = 1 ] || return 1
	printf '%s' "$_ps_out"
}

# priv_list: priv_state's lines on standard input as the list told to
# Welcome: the names, and every package of each uid's app id (the uid in
# user 0, as PKG_LIST names each package with it), sorted, once each,
# joined by commas; empty for none. Returns 1 when a uid must be looked up
# and PKG_LIST cannot be read, or when there are more than PRIV_MAX.
priv_list() {
	_pl_p=
	_pl_u=
	while read -r _pl_k _pl_x || [ -n "$_pl_k" ]; do
		case $_pl_k in
		p) _pl_p="$_pl_p$_pl_x
" ;;
		u) _pl_u="$_pl_u $((_pl_x % 100000))" ;;
		esac
	done
	if [ -n "$_pl_u" ]; then
		[ -r "$PKG_LIST" ] || return 1
		while read -r _pl_x _pl_id _ || [ -n "$_pl_x" ]; do
			case $_pl_id in '' | *[!0-9]*) continue ;; esac
			case "$_pl_u " in *" $_pl_id "*)
				priv_name_ok "$_pl_x" && _pl_p="$_pl_p$_pl_x
"
				;;
			esac
		done <"$PKG_LIST"
	fi
	_pl_p=$(printf '%s' "$_pl_p" | sort -u)
	[ "$(printf '%s\n' "$_pl_p" | grep -c .)" -le "$PRIV_MAX" ] || return 1
	printf '%s' "$_pl_p" | tr '\n' ','
}

# priv_soon NOW: the next read PRIV_SOON seconds after NOW at the latest.
priv_soon() {
	[ "$PRIV_NEXT" -le $(($1 + PRIV_SOON)) ] || PRIV_NEXT=$(($1 + PRIV_SOON))
}

# priv_step NOW: at every turn once the framework answers (service.sh, after
# the cell radio's steps): the list read at the first turn, every
# PRIV_EVERY seconds, and PRIV_SOON seconds after the SIM's state
# (gsm.sim.state, which cell_step reads at every turn) or packages.list's
# time (looked at every PRIV_STAT_EVERY seconds: an install, an update or a
# removal) changed; then told to Welcome (priv_tell). Nothing while a call,
# emergency callback mode or the 5 minutes after either hold, or while the
# call state cannot be read (cell_hold): no dump and no Java start then,
# the read waits until the hold ends. A list that cannot be read changes
# nothing; that is logged once, and once when it can be read again.
priv_step() {
	if [ "$CELL_SIM" != "$PRIV_SIM" ]; then
		[ -z "$PRIV_SIM" ] || priv_soon "$1"
		PRIV_SIM=$CELL_SIM
	fi
	if [ "$1" -ge "$PRIV_STAT_NEXT" ]; then
		PRIV_STAT_NEXT=$(($1 + PRIV_STAT_EVERY))
		_pr_m=$($TB stat -c %Y "$PKG_LIST" 2>/dev/null)
		_pr_m=${_pr_m:--}
		[ -z "$PRIV_PKGS" ] || [ "$_pr_m" = "$PRIV_PKGS" ] || priv_soon "$1"
		PRIV_PKGS=$_pr_m
	fi
	[ "$1" -ge "$PRIV_NEXT" ] || return 0
	! cell_hold "$1" >/dev/null || return 0
	PRIV_NEXT=$(($1 + PRIV_EVERY))
	# shellcheck disable=SC2034 # read by service.sh
	PRIV_TURN=$1
	if _pr_s=$(cell_dump telephony.registry | priv_state) && _pr_l=$(printf '%s\n' "$_pr_s" | priv_list); then
		[ "$PRIV_READ" != 0 ] || log "carrier: the list of apps with carrier privileges can be read again"
		PRIV_READ=1
		PRIV_LIST=$_pr_l
		priv_tell "$1"
	else
		[ "$PRIV_READ" = 0 ] || log "carrier: the list of apps with carrier privileges could not be read; Welcome keeps the one it took"
		PRIV_READ=0
	fi
}

# priv_send EXTRA...: 'content call' to Welcome's provider with the
# module_carrier method; prints what the tool prints on standard output.
# Bounded at 10 s.
priv_send() {
	$TB timeout 10 /system/bin/content call --user 0 --uri "$WORD_URI" --method "$PRIV_METHOD" "$@" 2>/dev/null
}

# priv_tell NOW: tell Welcome the list just read when it differs from the
# one Welcome took last (Welcome holds none at its start), or when
# Welcome's process is another than the one that took it (a new process
# holds none) and the list is not empty. While Welcome does not take it (a
# Welcome from before MOD10 answers "Unknown method"), again every
# PRIV_RETRY seconds and at once when the list changes, but never for the
# list Welcome took. Only while Welcome is the device owner (the authority
# is then Welcome's). The refusal and the recovery are logged once each,
# never the list.
priv_tell() {
	_pt_w=$(proc_of "$WELCOME_PKG") || _pt_w=-
	_pt_go=0
	if [ "$PRIV_BAD" = 1 ]; then
		if [ "$PRIV_LIST" != "$PRIV_BAD_LIST" ]; then
			_pt_go=1
		elif [ "$PRIV_LIST" != "$PRIV_TOLD" ] &&
			{ [ "$1" -lt "$PRIV_BAD_AT" ] || [ $(($1 - PRIV_BAD_AT)) -ge "$PRIV_RETRY" ]; }; then
			_pt_go=1
		fi
	else
		[ "$PRIV_LIST" = "$PRIV_TOLD" ] || _pt_go=1
		[ -z "$PRIV_LIST" ] || [ "$_pt_w" = "$PRIV_WELCOME" ] || _pt_go=1
	fi
	[ "$_pt_go" = 1 ] || return 0
	welcome_is_owner || return 0
	_pt_o=$(priv_send --extra v:i:1 --extra "packages:s:$PRIV_LIST" --extra "at:l:$1")
	if [ "$_pt_o" = 'Result: Bundle[{v=1}]' ]; then
		PRIV_TOLD=$PRIV_LIST
		PRIV_WELCOME=$_pt_w
		if [ "$PRIV_BAD" = 1 ]; then
			PRIV_BAD=0
			log "carrier: Welcome takes the module's list of apps with carrier privileges again"
		fi
	else
		PRIV_BAD_AT=$1
		PRIV_BAD_LIST=$PRIV_LIST
		if [ "$PRIV_BAD" = 0 ]; then
			PRIV_BAD=1
			log "carrier: Welcome did not take the module's list of apps with carrier privileges (an older Welcome?); it refuses by the carrier configuration alone"
		fi
	fi
}

# --- tor's circuits for Welcome's Tor page (UI5) ----------------------------------------
#
# Welcome's Tor page shows tor's built circuits (View circuits, read only).
# Welcome cannot ask tor: the control socket belongs to tor's uid. So while
# tor is connected (bootstrap 100) and Welcome is the device owner, the
# module reads 'GETINFO circuit-status' at most every CIRC_EVERY seconds
# and, when the reduced list changed, every CIRC_REPEAT seconds while it
# did not (Welcome counts a word for 180 s, and a process started again
# holds none), and at once for a Welcome process other than the one that
# took it, calls Welcome's provider as root, as for its other words:
#   content call --user 0 --uri content://org.antumbra.welcome.state \
#     --method module_circuits --extra v:i:1 --extra at:l:AT --extra list:s:LIST
# AT is the reading's time since boot (taken before it). LIST is the
# number of circuits, then each built one after ";": "ID PURPOSE
# FP~Nick,FP~Nick,...", guard first ("0" for none: 'content' cannot pass an
# empty value). Only BUILT circuits, at most CIRC_MAX, at most CIRC_LEN
# characters in all; each line of tor's reply is checked whole, and one
# that is not exactly as tor writes it is dropped: an ID of 1 to 10
# digits, PURPOSE one of tor's (CIRC_PURPOSES), 1 to 6 hops of "$", 40
# upper-case hex digits, "~" and a nickname of 1 to 19 letters and digits.
# So LIST holds only [A-Za-z0-9 ~,;_], and Welcome checks it again.
# Which relays this phone uses would help anyone who watches its network:
# none of it goes into status.json (every app can read it), a file, a
# property or the log (the log says only that Welcome did or did not take
# it); it stays in this shell's memory and the provider's call, whose
# command line no other app sees (/proc is mounted hidepid=2).
CIRC_METHOD=module_circuits
CIRC_EVERY=30
CIRC_REPEAT=120
# Seconds between tries while Welcome does not take it (a Welcome from
# before UI5 answers "Unknown method").
CIRC_RETRY=120
CIRC_MAX=8
CIRC_LEN=2000
# tor's circuit purposes (control-spec, the CIRC event's PURPOSE).
CIRC_PURPOSES='GENERAL HS_CLIENT_HSDIR HS_CLIENT_INTRO HS_CLIENT_REND HS_SERVICE_HSDIR HS_SERVICE_INTRO HS_SERVICE_REND TESTING CONTROLLER MEASURE_TIMEOUT HS_VANGUARDS PATH_BIAS_TESTING CIRCUIT_PADDING CONFLUX_LINKED CONFLUX_UNLINKED'
CIRC_NEXT=0     # uptime of the next reading
CIRC_TOLD=      # the list Welcome took last (empty: none)
CIRC_TOLD_AT=   # uptime at which Welcome took it
CIRC_WELCOME=   # Welcome's process ("PID:START") that took it
CIRC_BAD=0      # 1 while Welcome does not take it
CIRC_BAD_AT=0   # uptime of the last refused try
CIRC_TURN=      # uptime of the last turn that read or told (service.sh checks the ports again then)

# circ_reduce: torctl's whole answer to 'GETINFO circuit-status' (after
# AUTHENTICATE) on standard input; prints LIST (see above). Returns 1,
# printing nothing, unless the answer is AUTHENTICATE's "250 OK", then
# "250+circuit-status=", data lines and "." or one "250-circuit-status="
# line (empty without circuits), then "250 OK", then at most QUIT's "250
# closing connection". Lines end in CRLF.
circ_reduce() {
	# shellcheck disable=SC2016 # awk's own fields and functions
	tr -d '\r' | $CELL_AWK -v max="$CIRC_MAX" -v len="$CIRC_LEN" -v purposes="$CIRC_PURPOSES" '
function hop(h,   fp, nk) {
	if (substr(h, 1, 1) != "$" || substr(h, 42, 1) != "~") return ""
	fp = substr(h, 2, 40)
	nk = substr(h, 43)
	if (length(fp) != 40 || fp !~ /^[0-9A-F]+$/) return ""
	if (length(nk) < 1 || length(nk) > 19 || nk !~ /^[A-Za-z0-9]+$/) return ""
	return fp "~" nk
}
function circuit(l,   f, n, i, p, nh, h, out, k, item) {
	n = split(l, f, " ")
	if (n < 3 || f[2] != "BUILT") return
	if (length(f[1]) > 10 || f[1] !~ /^[0-9]+$/ || (f[1] in seen)) return
	p = ""
	for (i = 4; i <= n; i++) if (substr(f[i], 1, 8) == "PURPOSE=") p = substr(f[i], 9)
	if (!(p in known)) return
	nh = split(f[3], h, ",")
	if (nh < 1 || nh > 6) return
	out = ""
	for (k = 1; k <= nh; k++) {
		if (hop(h[k]) == "") return
		out = out (k > 1 ? "," : "") hop(h[k])
	}
	seen[f[1]] = 1
	item = f[1] " " p " " out
	if (nc < max && tot + 1 + length(item) <= len) {
		acc = acc ";" item
		tot += 1 + length(item)
		nc++
	}
}
BEGIN {
	st = 0; bad = 0; nc = 0; tot = 1; acc = ""
	np = split(purposes, pl, " ")
	for (i = 1; i <= np; i++) known[pl[i]] = 1
}
st == 0 && $0 == "250 OK" { st = 1; next }
st == 1 && $0 == "250+circuit-status=" { st = 2; next }
st == 1 && substr($0, 1, 19) == "250-circuit-status=" {
	if (length($0) > 19) circuit(substr($0, 20))
	st = 3
	next
}
st == 2 && $0 == "." { st = 3; next }
st == 2 { circuit($0); next }
st == 3 && $0 == "250 OK" { st = 4; next }
st == 4 && $0 == "250 closing connection" { next }
{ bad = 1; exit }
END {
	if (bad || st != 4) exit 1
	print nc acc
}' 2>/dev/null
}

# circ_due NOW LIST WELCOME: true if LIST is to be told now (WELCOME:
# Welcome's process, "PID:START" or "-"). While Welcome does not take it,
# every CIRC_RETRY seconds; otherwise when it differs from the list
# Welcome took (the first included), when CIRC_REPEAT seconds passed since
# (or the clock seems to have gone back), or when Welcome's process is
# another than the one that took it.
circ_due() {
	if [ "$CIRC_BAD" = 1 ]; then
		[ "$1" -lt "$CIRC_BAD_AT" ] || [ $(($1 - CIRC_BAD_AT)) -ge "$CIRC_RETRY" ]
		return
	fi
	[ "$2" = "$CIRC_TOLD" ] || return 0
	[ "$3" = "$CIRC_WELCOME" ] || return 0
	[ -z "$CIRC_TOLD_AT" ] || [ "$1" -lt "$CIRC_TOLD_AT" ] || [ $(($1 - CIRC_TOLD_AT)) -ge "$CIRC_REPEAT" ]
}

# circ_send EXTRA...: 'content call' to Welcome's provider with the
# module_circuits method; prints what the tool prints on standard output.
# Bounded at 10 s.
circ_send() {
	$TB timeout 10 /system/bin/content call --user 0 --uri "$WORD_URI" --method "$CIRC_METHOD" "$@" 2>/dev/null
}

# circ_step NOW: service.sh's turn for the circuits (after refresh_tor):
# only while tor runs with its network on and bootstrap at 100, at most
# every CIRC_EVERY seconds, and only while Welcome is the device owner
# (the authority is then Welcome's): read, reduce, and tell Welcome when
# circ_due says so. A reply that does not read (tor restarting) tells
# nothing. The refusal and the recovery are logged once each, never the
# list. Sets CIRC_TURN to NOW when it read.
circ_step() {
	[ "$S_TOR_RUNNING" = 1 ] && [ "$S_TOR_NETWORK" = enabled ] && [ "${S_TOR_BOOTSTRAP:-0}" = 100 ] || return 0
	[ "$1" -ge "$CIRC_NEXT" ] || [ $((CIRC_NEXT - $1)) -gt "$CIRC_EVERY" ] || return 0
	CIRC_NEXT=$(($1 + CIRC_EVERY))
	welcome_is_owner || return 0
	# shellcheck disable=SC2034 # read by service.sh
	CIRC_TURN=$1
	_ci_l=$(printf 'GETINFO circuit-status\r\n' | torctl | circ_reduce) || return 0
	_ci_w=$(proc_of "$WELCOME_PKG") || _ci_w=-
	circ_due "$1" "$_ci_l" "$_ci_w" || return 0
	_ci_o=$(circ_send --extra v:i:1 --extra "at:l:$1" --extra "list:s:$_ci_l")
	if [ "$_ci_o" = 'Result: Bundle[{v=1}]' ]; then
		CIRC_TOLD=$_ci_l
		CIRC_TOLD_AT=$1
		CIRC_WELCOME=$_ci_w
		if [ "$CIRC_BAD" = 1 ]; then
			CIRC_BAD=0
			log "circuits: Welcome takes the module's word on tor's circuits again"
		fi
	else
		CIRC_BAD_AT=$1
		if [ "$CIRC_BAD" = 0 ]; then
			CIRC_BAD=1
			log "circuits: Welcome did not take the module's word on tor's circuits (an older Welcome?); its Tor page shows none"
		fi
	fi
}

# --- LineageOS's lock-screen switches and the auto reboot (UI5 part 4) -------------------
#
# Two security switches LineageOS already has, set by the module as root at
# every boot (read in LineageOS lineage-24.0: lineage-sdk
# sdk/src/java/lineageos/providers/LineageSettings.java and
# packages/LineageSettingsProvider; frameworks_base
# services/usb/java/com/android/server/usb/UsbDeviceManager.java and
# packages/SystemUI/src/com/android/keyguard/KeyguardPinViewController.java):
#   - LineageSettings.System lockscreen_scramble_pin_layout = 1, per user:
#     the PIN pad's digits in a new order each time it is shown (0 off, 1
#     on; read by SystemUI for the user in front, so set once per user in
#     the foreground, each session's throwaway user too). It changes
#     nothing for a pattern or a password.
#   - LineageSettings.Global trust_restrict_usb = 1, once per boot: USB data
#     off while the lock screen shows and no cable is plugged in (0 never,
#     1 only when locked, 2 always). UsbDeviceManager watches the value and
#     applies it at once, through the USB HAL's enableUsbDataSignal (1.3 or
#     later; an older HAL ignores it): charging is not affected. A cable
#     plugged in while locked carries no data (no adb, no file transfer)
#     until the phone is unlocked; one plugged in before keeps working. A
#     value of 2 (the person's own, stricter) is kept.
# Both are written through LineageSettingsProvider (authority
# "lineagesettings", in the system process), which takes 'content call'
# from root: GET_system / PUT_system / GET_global / PUT_global, the key as
# the call's argument, the value as the extra "value" (a string) and the
# user as "_user" (an int). Each write is read back. On an Android without
# LineageOS (no ro.lineage.version: the CI's emulator) nothing is asked and
# one line is logged; on LineageOS a provider that does not answer is tried
# three times, 30 seconds apart, then left with one line. Nothing else
# depends on them. Settings shows both (Security, Trust; the screen lock's
# options), and the person can change them; the next boot sets them again.
LSW_URI=content://lineagesettings
LSW_PIN_KEY=lockscreen_scramble_pin_layout
LSW_USB_KEY=trust_restrict_usb
LSW_LINEAGE=  # 1 on LineageOS, 0 elsewhere (empty: not asked yet)
LSW_OFF=0     # 1 once skipped for the boot (not LineageOS)
LSW_USB=0     # 1 once trust_restrict_usb was handled (or given up)
LSW_USER=     # the foreground user last seen
LSW_DONE=     # the user whose PIN pad was handled
LSW_TRIES=0   # attempts for LSW_USER
LSW_NEXT=0    # when to look again (uptime)
LSW_TURN=     # the turn (NOW) in which the provider was asked

# lsw_get TABLE KEY USER: the value (empty when unset). Returns 1 when the
# provider gives no answer (absent, not started, or an error).
lsw_get() {
	_lwg=$($TB timeout 10 /system/bin/content call --uri "$LSW_URI" --method "GET_$1" --arg "$2" \
		--extra "_user:i:$3" 2>/dev/null | tr -d '\r')
	case $_lwg in 'Result: Bundle[{value='*'}]') ;; *) return 1 ;; esac
	_lwg=${_lwg#'Result: Bundle[{value='}
	_lwg=${_lwg%'}]'}
	[ "$_lwg" = null ] && _lwg=
	printf '%s\n' "$_lwg"
}

# lsw_put TABLE KEY VALUE USER
lsw_put() {
	$TB timeout 10 /system/bin/content call --uri "$LSW_URI" --method "PUT_$1" --arg "$2" \
		--extra "value:s:$3" --extra "_user:i:$4" >/dev/null 2>&1
}

# lsw_set TABLE KEY WANT USER [KEEP]: print "same" (WANT already), "kept"
# (KEEP, a stricter value of the person's, left), "set" (written and read
# back), "absent" (the provider gives no answer) or "failed" (written but
# not read back as WANT).
lsw_set() {
	if ! _lws_v=$(lsw_get "$1" "$2" "$4"); then
		echo absent
		return 0
	fi
	if [ "$_lws_v" = "$3" ]; then
		echo same
		return 0
	fi
	if [ -n "${5-}" ] && [ "$_lws_v" = "$5" ]; then
		echo kept
		return 0
	fi
	lsw_put "$1" "$2" "$3" "$4"
	if [ "$(lsw_get "$1" "$2" "$4")" = "$3" ]; then echo set; else echo failed; fi
}

# lsw_step NOW: every 5 seconds until done: on LineageOS, trust_restrict_usb
# once per boot and the scrambled PIN pad once per user in the foreground.
# Sets LSW_TURN when it asked the provider. Always returns 0.
lsw_step() {
	[ "$1" -ge "$LSW_NEXT" ] || return 0
	LSW_NEXT=$(($1 + 5))
	[ "$LSW_OFF" = 0 ] || return 0
	if [ -z "$LSW_LINEAGE" ]; then
		LSW_LINEAGE=0
		is_lineage && LSW_LINEAGE=1
	fi
	if [ "$LSW_LINEAGE" = 0 ]; then
		LSW_OFF=1
		log "lock screen: not LineageOS (no ro.lineage.version); its scrambled PIN pad and USB restriction skipped"
		return 0
	fi
	_lw_u=$(look_current_user)
	look_user_ok "$_lw_u" || return 0
	[ "$_lw_u" = "$LSW_DONE" ] && [ "$LSW_USB" = 1 ] && return 0
	if [ "$_lw_u" != "$LSW_USER" ]; then
		LSW_USER=$_lw_u
		LSW_TRIES=0
	fi
	LSW_TRIES=$((LSW_TRIES + 1))
	# shellcheck disable=SC2034 # read by service.sh
	LSW_TURN=$1
	_lw_left=0
	_lw_absent=0
	if [ "$LSW_USB" != 1 ]; then
		_lw_r=$(lsw_set global "$LSW_USB_KEY" 1 0 2)
		case $_lw_r in
		same)
			LSW_USB=1
			log "lock screen: USB data off while locked (trust_restrict_usb 1) already"
			;;
		set)
			LSW_USB=1
			log "lock screen: USB data off while locked (trust_restrict_usb 1) set"
			;;
		kept)
			LSW_USB=1
			log "lock screen: trust_restrict_usb is 2 (USB data always off); kept"
			;;
		absent) _lw_left=1 _lw_absent=1 ;;
		*) _lw_left=1 ;;
		esac
	fi
	if [ "$_lw_u" != "$LSW_DONE" ]; then
		_lw_r=$(lsw_set system "$LSW_PIN_KEY" 1 "$_lw_u")
		case $_lw_r in
		same)
			LSW_DONE=$_lw_u
			log "lock screen: scrambled PIN pad on for user $_lw_u already"
			;;
		set)
			LSW_DONE=$_lw_u
			log "lock screen: scrambled PIN pad set for user $_lw_u"
			;;
		absent) _lw_left=1 _lw_absent=1 ;;
		*) _lw_left=1 ;;
		esac
	fi
	[ "$_lw_left" = 1 ] || return 0
	if [ "$LSW_TRIES" -lt 3 ]; then
		LSW_NEXT=$(($1 + 30))
		return 0
	fi
	if [ "$_lw_absent" = 1 ]; then
		_lw_why="LineageOS's settings provider (lineagesettings) does not answer"
	else
		_lw_why="the value did not read back"
	fi
	if [ "$LSW_USB" != 1 ]; then
		LSW_USB=1
		log "lock screen: trust_restrict_usb could not be set ($_lw_why; 3 tries); left as it is"
	fi
	if [ "$_lw_u" != "$LSW_DONE" ]; then
		LSW_DONE=$_lw_u
		log "lock screen: the scrambled PIN pad could not be set for user $_lw_u ($_lw_why; 3 tries); left as it is"
	fi
	return 0
}

# The auto reboot. After the phone has stayed locked for a set time (18
# hours unless the root-only file /data/adb/antumbra-reboot says otherwise:
# a whole number of hours, 1 to 999, or 0 for never), the module restarts
# it, so that a phone left locked, or taken, goes back to the state before
# the first unlock: the user's keys out of memory, every session gone.
# "Locked" is the user in front's deviceLocked in TrustManagerService's
# dump ('dumpsys trust': " User ... (current): trustState=..., deviceLocked=1,
# ..."; services/core/java/com/android/server/trust/TrustManagerService.java,
# dumpUser; LineageOS lineage-24.0 and AOSP alike): a secure lock screen
# that shows and no trust agent or biometric that unlocked it. Read every
# 10 seconds; the time counts from the first reading that saw it locked,
# and any reading that is not exactly one locked line (unlocked, no lock
# screen set, a dump that cannot be read or parsed) starts it again, so an
# unreadable lock state never reboots. The time is the time since boot
# (CLOCK_BOOTTIME, deep sleep included), never the wall clock; a time below
# the start (impossible, but tested) starts it again.
#
# Never during a call, emergency callback mode or the 5 minutes after a
# call, an emergency sign or a doubt (the cell radio's watch: cell_hold,
# CELL_EM_AT, CELL_UNK_AT, ril.cdma.inecmmode), and never on a call state
# older than 20 seconds: when the reboot is due the watch is asked for a
# fresh look first. The reboot is 'svc power reboot' (PowerManager.reboot:
# Android's own shutdown, which service.sh sees and answers like any other),
# logged with its reason before it. The file is read like the cell gate
# (root's, not writable by group or others); anything else in it means the
# 18 hours.
AR_FILE=/data/adb/antumbra-reboot
AR_HOURS=18     # the default
AR_EVERY=10     # seconds between readings of the lock state
AR_FRESH=20     # the oldest call state a reboot may rest on (seconds)
AR_SINCE=       # uptime of the first reading of the current locked stretch (empty: not locked)
AR_NEXT=0       # when to read again (uptime)
AR_LIMIT_SEEN=  # the limit last logged
AR_HELD=        # the reason last logged for a due reboot that waits
AR_TURN=        # the turn (NOW) in which it asked a system service

# ar_limit: the limit in seconds (0: never).
ar_limit() {
	_arl=$AR_HOURS
	if [ -f "$AR_FILE" ] && [ ! -L "$AR_FILE" ] && cell_gate_owner_ok "$AR_FILE"; then
		_arl_v=$(read_value "$AR_FILE")
		case $_arl_v in
		'' | *[!0-9]* | ????*) ;;
		*)
			# Without leading zeros, which $(( )) would read as octal.
			_arl_v=${_arl_v#"${_arl_v%%[!0]*}"}
			_arl=${_arl_v:-0}
			;;
		esac
	fi
	echo $((_arl * 3600))
}

# ar_lock_state: "locked", "unlocked" or "unknown", for the user in front.
ar_lock_state() {
	_als=$(cell_dump trust | grep -F ' (current): trustState=' | sed -n 's/.*, deviceLocked=\([01]\),.*/\1/p')
	case $_als in
	1) echo locked ;;
	0) echo unlocked ;;
	*) echo unknown ;;
	esac
}

# call_wait NOW FRESH: print why a step that must never happen during or
# soon after a call (the auto reboot, a change of the clock) waits, and
# return 0; return 1 when nothing holds it. Reads the cell radio's watch
# state (CL_CALL, CL_CBM, CELL_LAST, CELL_EM_AT, CELL_UNK_AT, CELL_ECM,
# CELL_LOOKED). In this order: cell_hold's (unknown, call, callback,
# recent), emergency (an emergency sign still kept), doubt, callback (the
# property ril.cdma.inecmmode), stale (no look at the call state in the
# last FRESH seconds, or one after NOW).
call_wait() {
	if _cw_h=$(cell_hold "$1"); then
		echo "$_cw_h"
	elif [ -n "$CELL_EM_AT" ]; then
		echo emergency
	elif [ -n "$CELL_UNK_AT" ]; then
		echo doubt
	elif [ "$(ecbm_value "$CELL_ECM")" != 0 ]; then
		echo callback
	elif [ -z "$CELL_LOOKED" ] || [ "$1" -lt "$CELL_LOOKED" ] || [ $(($1 - CELL_LOOKED)) -gt "$2" ]; then
		echo stale
	else
		return 1
	fi
	return 0
}

# ar_decide NOW LOCK SINCE LIMIT: "reboot", or "wait REASON" and return 1.
# Pure but for the cell radio's watch state it reads (CL_CALL, CL_CBM,
# CELL_LAST, CELL_EM_AT, CELL_UNK_AT, CELL_ECM, CELL_LOOKED). In this
# order: off (LIMIT 0), unlocked (LOCK not exactly "locked", or no SINCE),
# clock (NOW not after SINCE, or 0), early (less than LIMIT since SINCE),
# then call_wait's holds: cell_hold's (unknown, call, callback, recent),
# emergency, doubt, callback (the property), stale (no look in the last
# AR_FRESH seconds).
ar_decide() {
	_ad_wait=
	if [ "$4" -le 0 ]; then
		_ad_wait=off
	elif [ "$2" != locked ] || [ -z "$3" ]; then
		_ad_wait=unlocked
	elif [ "$1" -le 0 ] || [ "$1" -lt "$3" ]; then
		_ad_wait=clock
	elif [ $(($1 - $3)) -lt "$4" ]; then
		_ad_wait=early
	elif _ad_h=$(call_wait "$1" "$AR_FRESH"); then
		_ad_wait=$_ad_h
	fi
	if [ -n "$_ad_wait" ]; then
		echo "wait $_ad_wait"
		return 1
	fi
	echo reboot
}

# ar_reboot: Android's own restart.
ar_reboot() { $TB timeout 20 /system/bin/svc power reboot >/dev/null 2>&1; }

# ar_step NOW: every AR_EVERY seconds the lock state and, once the phone
# has been locked for the limit, the decision; a reboot that is due but
# waits for the watch's fresh look is decided again at the next turn.
# Sets AR_TURN when it asked a system service. Always returns 0.
ar_step() {
	[ "$1" -ge "$AR_NEXT" ] || return 0
	AR_NEXT=$(($1 + AR_EVERY))
	_as_lim=$(ar_limit)
	if [ "$_as_lim" != "$AR_LIMIT_SEEN" ]; then
		AR_LIMIT_SEEN=$_as_lim
		if [ "$_as_lim" = 0 ]; then
			log "auto reboot: off"
		else
			log "auto reboot: after $((_as_lim / 3600)) hours locked"
		fi
	fi
	if [ "$_as_lim" = 0 ]; then
		AR_SINCE=
		return 0
	fi
	# shellcheck disable=SC2034 # read by service.sh
	AR_TURN=$1
	_as_lock=$(ar_lock_state)
	if [ "$_as_lock" = locked ]; then
		if [ -z "$AR_SINCE" ] || [ "$1" -lt "$AR_SINCE" ]; then AR_SINCE=$1; fi
	else
		AR_SINCE=
		AR_HELD=
	fi
	_as_d=$(ar_decide "$1" "$_as_lock" "$AR_SINCE" "$_as_lim")
	case $_as_d in
	reboot)
		log "auto reboot: locked for $((($1 - AR_SINCE) / 60)) minutes (limit $((_as_lim / 3600)) hours), no call, callback mode or recent call; restarting the phone"
		AR_NEXT=$(($1 + 300))
		ar_reboot || log "auto reboot: the restart was refused; tried again in 5 minutes"
		;;
	'wait stale')
		# Due: the watch is asked for a fresh look, and the decision made
		# again at the next turn (then every AR_EVERY seconds, logged once,
		# while no look comes).
		CELL_LOOK_NEXT=0
		if [ "$AR_HELD" != stale ] && [ "$AR_HELD" != 'stale call state' ]; then
			AR_HELD=stale
			AR_NEXT=$1
		elif [ "$AR_HELD" = stale ]; then
			AR_HELD='stale call state'
			log "auto reboot: due, waits: no fresh look at the call state"
		fi
		;;
	'wait off' | 'wait unlocked' | 'wait clock' | 'wait early') ;;
	*)
		_as_d=${_as_d#wait }
		if [ "$_as_d" != "$AR_HELD" ]; then
			AR_HELD=$_as_d
			log "auto reboot: due, waits: $_as_d"
		fi
		;;
	esac
	return 0
}

# --- Time over Tor (MOD2) ----------------------------------------------------------
#
# As Tails does (htpdate; docs/design.md, section 6): once tor has
# connected, the time from the Date headers of HTTPS servers fetched
# through Tor, and the clock set by root when they agree. Android's
# automatic time stays off (Welcome's device-owner policy,
# setAutoTimeEnabled(false), and ntp_server=127.0.0.1 in settings.conf);
# nothing here switches it on.
#
# The route. The fetch is antumbra-dnsfilter -timecheck, run as its own
# uid, TIME_UID (2952), with every capability dropped (antumbra-run), not
# as root and never as tor's uid (2950, which the firewall lets out
# without Tor) or the filter's (2951); the program refuses both. For the
# firewall 2952 is like any app: its name lookups go to the DNS filter
# (and from there to tor's DNSPort), its TCP is redirected into tor's
# TransPort, everything else is refused, and while the firewall is armed
# nothing at all leaves. No SOCKS port, no exemption, no rule of its own.
#
# The servers are in lib/time-sources.conf, in pools of organisations
# that do not depend on each other; one server of each pool is asked, at
# random (another of the pool if it fails), with a HEAD request over TLS
# checked against Android's CA store at the clock as it is. The program
# prints one line per pool, "source POOL OFFSET" (seconds to add to the
# clock) or "fail POOL KIND", never a host name.
#
# The rule (tc_decide): at least TC_MIN pools answered, the answers no more
# than TC_AGREE seconds apart, their median more than TC_STEP seconds from
# the clock, and the new time no earlier than TC_PAST before the valid-after
# time of the consensus tor uses (signed by the directory authorities, so
# no HTTPS server can push the clock back before it: Tails' replay
# concern) and no later than TC_FUTURE after its valid-until (tor would
# not have connected with a clock that far behind). Otherwise the clock is
# not touched. Never during a call, emergency callback mode or the 5
# minutes after a call, an emergency sign or a doubt, or on a call state
# older than TC_FRESH seconds (call_wait, as for the auto reboot). The
# clock is set through AlarmManager ('cmd alarm set-time', which sets the
# kernel's clock and tells Android, as Settings does), never by touching
# the time zone.
#
# When: once for each tor process, once it has reached 100% with its
# network on; a check that failed or was refused is tried again after
# TC_RETRY seconds, at most TC_TRIES times for that tor. The fetch runs in
# the background (up to TC_TIMEOUT seconds), so the loop never waits for
# it. The log gets the size of the correction and the number of pools,
# never a server's name or answer.
TIME_UID=2952
TC_SOURCES=$MODDIR/lib/time-sources.conf
TC_MIN=3
TC_AGREE=30
TC_STEP=60
TC_PAST=3600
TC_FUTURE=86400
TC_FRESH=20
TC_RETRY=600
TC_TRIES=6
TC_KEEP=900     # measured offsets are used for at most this long (seconds)
TC_TIMEOUT=150  # the whole fetch
TC_FOR=         # the tor process (pid) the check is done for
TC_N=0          # failed or refused checks for the current tor process
TC_NEXT=0       # no new fetch before (uptime)
TC_RUN=         # uptime at which the running fetch started (empty: none)
TC_OFFS=        # the offsets measured (empty: none)
TC_NFAIL=0      # pools that did not answer
TC_AT=          # uptime of the measurement
TC_BASE=        # the clock minus the uptime at the measurement
TC_VA=          # the consensus's valid-after and valid-until (seconds)
TC_VU=
TC_HELD=        # the wait last logged
TC_TURN=        # the turn (NOW) in which it asked tor or Android

# tc_epoch "YYYY-MM-DD HH:MM:SS": the seconds since 1970 of that UTC time
# (the form tor's control port gives). Returns 1 for anything else, a date
# that does not exist or a year before 1970.
tc_epoch() {
	case $1 in
	[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' '[0-9][0-9]:[0-9][0-9]:[0-9][0-9]) ;;
	*) return 1 ;;
	esac
	_te_y=${1%%-*}
	_te_m=${1#*-}
	_te_m=${_te_m%%-*}
	_te_d=${1#*-*-}
	_te_d=${_te_d%% *}
	_te_t=${1#* }
	_te_H=${_te_t%%:*}
	_te_M=${_te_t#*:}
	_te_M=${_te_M%%:*}
	_te_S=${_te_t##*:}
	# Without leading zeros, which $(( )) would read as octal.
	_te_m=${_te_m#0} _te_d=${_te_d#0} _te_H=${_te_H#0} _te_M=${_te_M#0} _te_S=${_te_S#0}
	[ "$_te_y" -ge 1970 ] && [ "$_te_m" -ge 1 ] && [ "$_te_m" -le 12 ] && [ "$_te_d" -ge 1 ] &&
		[ "$_te_H" -le 23 ] && [ "$_te_M" -le 59 ] && [ "$_te_S" -le 59 ] || return 1
	case $_te_m in
	4 | 6 | 9 | 11) _te_dim=30 ;;
	2)
		if [ $((_te_y % 4)) = 0 ] && { [ $((_te_y % 100)) != 0 ] || [ $((_te_y % 400)) = 0 ]; }; then
			_te_dim=29
		else
			_te_dim=28
		fi
		;;
	*) _te_dim=31 ;;
	esac
	[ "$_te_d" -le "$_te_dim" ] || return 1
	# Days since 1970 (Howard Hinnant's days_from_civil, years from March).
	if [ "$_te_m" -le 2 ]; then _te_y=$((_te_y - 1)) _te_mp=$((_te_m + 9)); else _te_mp=$((_te_m - 3)); fi
	_te_era=$((_te_y / 400))
	_te_yoe=$((_te_y - _te_era * 400))
	_te_doe=$((_te_yoe * 365 + _te_yoe / 4 - _te_yoe / 100 + (153 * _te_mp + 2) / 5 + _te_d - 1))
	echo $(((_te_era * 146097 + _te_doe - 719468) * 86400 + _te_H * 3600 + _te_M * 60 + _te_S))
}

# tc_parse: the program's output on standard input; prints "NOK NFAIL
# OFFSET..." (the offsets of the pools that answered, the first line of
# each pool only). A line that is not exactly "source POOL OFFSET" or
# "fail POOL KIND" is ignored, and so is an offset that is not an integer
# of at most 9 digits (mksh's arithmetic is 32-bit).
tc_parse() {
	_tp_offs=''
	_tp_pools=' '
	_tp_ok=0
	_tp_fail=0
	while read -r _tp_k _tp_p _tp_v _tp_x; do
		if [ -n "$_tp_x" ] || [ -z "$_tp_v" ]; then continue; fi
		case $_tp_p in '' | *[!a-z0-9_-]*) continue ;; esac
		case $_tp_pools in *" $_tp_p "*) continue ;; esac
		case $_tp_k in
		source)
			_tp_n=${_tp_v#-}
			case $_tp_n in '' | *[!0-9]* | ??????????*) continue ;; esac
			# Without leading zeros (octal), and -0 as 0.
			_tp_n=${_tp_n#"${_tp_n%%[!0]*}"}
			if [ -z "$_tp_n" ]; then _tp_v=0; elif [ "$_tp_v" != "${_tp_v#-}" ]; then _tp_v=-$_tp_n; else _tp_v=$_tp_n; fi
			_tp_offs="$_tp_offs $_tp_v"
			_tp_ok=$((_tp_ok + 1))
			;;
		fail) _tp_fail=$((_tp_fail + 1)) ;;
		*) continue ;;
		esac
		_tp_pools="$_tp_pools$_tp_p "
	done
	echo "$_tp_ok $_tp_fail$_tp_offs"
}

# tc_median OFFSET...: the median (of two middle values, their mean,
# rounded toward zero).
tc_median() {
	_tm_n=$#
	_tm_s=$(printf '%s\n' "$@" | sort -n)
	_tm_a=$(printf '%s\n' "$_tm_s" | sed -n "$(((_tm_n + 1) / 2))p")
	_tm_b=$(printf '%s\n' "$_tm_s" | sed -n "$((_tm_n / 2 + 1))p")
	echo $(((_tm_a + _tm_b) / 2))
}

# tc_decide NOW CLOCK VA VU OFFSET...: whether to set the clock (CLOCK
# its reading in seconds, VA and VU the consensus's valid-after and
# valid-until, OFFSET the pools' answers). Prints "set MEDIAN SPREAD"
# (return 0), "keep REASON..." (return 1: the clock stays) or "wait
# REASON" (return 2: decide again later). In this order: few N (fewer than
# TC_MIN answers), disagree SPREAD (answers more than TC_AGREE apart), close
# MEDIAN (TC_STEP or less), consensus (VA or VU unknown), early (before VA
# - TC_PAST), late (after VU + TC_FUTURE); then call_wait's holds. Pure
# but for the cell radio's watch state that call_wait reads.
tc_decide() {
	_td_now=$1 _td_clock=$2 _td_va=$3 _td_vu=$4
	shift 4
	if [ $# -lt "$TC_MIN" ]; then
		echo "keep few $#"
		return 1
	fi
	_td_lo=$(printf '%s\n' "$@" | sort -n | head -n 1)
	_td_hi=$(printf '%s\n' "$@" | sort -n | tail -n 1)
	_td_spread=$((_td_hi - _td_lo))
	if [ "$_td_spread" -gt "$TC_AGREE" ]; then
		echo "keep disagree $_td_spread"
		return 1
	fi
	_td_m=$(tc_median "$@")
	if [ "${_td_m#-}" -le "$TC_STEP" ]; then
		echo "keep close $_td_m $_td_spread"
		return 1
	fi
	case $_td_va:$_td_vu:$_td_clock in *[!0-9:]* | :* | *::* | *:) echo "keep consensus"; return 1 ;; esac
	_td_new=$((_td_clock + _td_m))
	if [ "$_td_new" -lt $((_td_va - TC_PAST)) ]; then
		echo "keep early $_td_m"
		return 1
	fi
	if [ "$_td_new" -gt $((_td_vu + TC_FUTURE)) ]; then
		echo "keep late $_td_m"
		return 1
	fi
	if _td_h=$(call_wait "$_td_now" "$TC_FRESH"); then
		echo "wait $_td_h"
		return 2
	fi
	echo "set $_td_m $_td_spread"
}

# tc_hold_text REASON: a hold in words, for the module's log.
tc_hold_text() {
	case $1 in
	emergency) echo "an emergency sign in the last calls" ;;
	doubt) echo "a doubt about the last calls" ;;
	stale) echo "no fresh look at the call state" ;;
	*) cell_hold_text "$1" ;;
	esac
}

# tc_clock: the clock, in seconds since 1970.
tc_clock() { $TB date +%s; }

# tc_set SECONDS: set the clock through AlarmManager, as Settings does
# (AlarmManagerService's shell command, android16-release and
# android17-release alike: SET_TIME, SystemClockTime.setTimeAndConfidence).
tc_set() { $TB timeout 10 /system/bin/cmd alarm set-time "${1}000" >/dev/null 2>&1; }

# tc_consensus: "VALID_AFTER VALID_UNTIL" of the consensus tor uses, in
# seconds (GETINFO consensus/valid-after and consensus/valid-until, tor
# 0.4.9's control port, as uid 2950 like every control command).
tc_consensus() {
	_tc_out=$(printf 'GETINFO consensus/valid-after consensus/valid-until\r\n' | torctl)
	torctl_ok "$_tc_out" 1 || return 1
	_tc_va=$(printf '%s\n' "$_tc_out" | tr -d '\r' | sed -n 's/^250-consensus\/valid-after=//p' | head -n 1)
	_tc_vu=$(printf '%s\n' "$_tc_out" | tr -d '\r' | sed -n 's/^250-consensus\/valid-until=//p' | head -n 1)
	_tc_va=$(tc_epoch "$_tc_va") && _tc_vu=$(tc_epoch "$_tc_vu") || return 1
	echo "$_tc_va $_tc_vu"
}

# tc_fetch_start: the fetch, in the background, as TIME_UID; its output in
# PRIV (root's), and a mark when it has ended.
tc_fetch_start() {
	rm -f "$PRIV/timecheck.out" "$PRIV/timecheck.done"
	(
		$TB timeout "$TC_TIMEOUT" "$BIN/antumbra-run" -u "$TIME_UID" -g "$TIME_UID" -G "$INET_GID" -- \
			"$BIN/antumbra-dnsfilter" -timecheck "$TC_SOURCES" \
			</dev/null >"$PRIV/timecheck.out" 2>"$LOGDIR/timecheck.log"
		: >"$PRIV/timecheck.done"
	) &
}

# tc_fetch_done: true once the fetch has ended; its output on standard
# output, and the files removed.
tc_fetch_done() {
	[ -f "$PRIV/timecheck.done" ] || return 1
	cat "$PRIV/timecheck.out" 2>/dev/null
	rm -f "$PRIV/timecheck.out" "$PRIV/timecheck.done"
}

# tc_failed NOW TEXT: a check that failed or was refused: logged, tried
# again after TC_RETRY seconds, given up after TC_TRIES for this tor.
tc_failed() {
	TC_OFFS=
	TC_HELD=
	TC_N=$((TC_N + 1))
	TC_NEXT=$(($1 + TC_RETRY))
	if [ "$TC_N" -ge "$TC_TRIES" ]; then
		log "time: not changed: $2; given up for this connection after $TC_N tries"
		TC_FOR=$TC_PID
	else
		log "time: not changed: $2; tried again in $((TC_RETRY / 60)) minutes"
	fi
}

# tc_count WORD...: how many.
tc_count() { echo $#; }

# tc_step NOW READY TORPID: one turn of the time check (READY 1: tor at
# 100% with its network on, and Android not shutting down; TORPID tor's
# process). Sets TC_TURN when it asked tor or Android. Always returns 0.
tc_step() {
	_ts_now=$1
	_ts_ready=$2
	TC_PID=$3
	# A new tor process: a new check (a fetch still running for the old
	# one is waited for and used: the clock is the same).
	if [ -n "$TC_FOR" ] && [ "$TC_FOR" != "$TC_PID" ]; then
		TC_FOR=
		TC_N=0
		TC_NEXT=0
	fi
	if [ -n "$TC_RUN" ]; then
		if _ts_out=$(tc_fetch_done); then
			TC_RUN=
			# shellcheck disable=SC2046 # the words on purpose
			set -- $(printf '%s\n' "$_ts_out" | tc_parse)
			TC_NFAIL=$2
			shift 2
			TC_OFFS=$*
			TC_AT=$_ts_now
			TC_BASE=$(($(tc_clock) - _ts_now))
			TC_VA=
			TC_VU=
			if [ -z "$TC_OFFS" ]; then
				tc_failed "$_ts_now" "no pool answered ($TC_NFAIL failed)"
				return 0
			fi
		elif [ $((_ts_now - TC_RUN)) -gt $((TC_TIMEOUT + 30)) ]; then
			TC_RUN=
			tc_failed "$_ts_now" "the check did not end"
			return 0
		else
			return 0
		fi
	fi
	[ "$_ts_ready" = 1 ] && [ -n "$TC_PID" ] && [ "$TC_FOR" != "$TC_PID" ] || return 0
	if [ -z "$TC_OFFS" ]; then
		[ "$_ts_now" -ge "$TC_NEXT" ] || return 0
		TC_RUN=$_ts_now
		TC_HELD=
		tc_fetch_start
		return 0
	fi
	# Offsets measured too long ago, or with the clock moved since (by
	# hand, by Android): measured again.
	_ts_base=$(($(tc_clock) - _ts_now))
	if [ $((_ts_now - TC_AT)) -gt "$TC_KEEP" ] || [ $((_ts_base - TC_BASE)) -gt 5 ] || [ $((TC_BASE - _ts_base)) -gt 5 ]; then
		TC_OFFS=
		return 0
	fi
	if [ -z "$TC_VA" ]; then
		# shellcheck disable=SC2034 # read by service.sh
		TC_TURN=$_ts_now
		if _ts_c=$(tc_consensus); then
			TC_VA=${_ts_c% *}
			TC_VU=${_ts_c#* }
		fi
	fi
	# shellcheck disable=SC2086 # the offsets, one word each
	_ts_pools=$(tc_count $TC_OFFS)
	# shellcheck disable=SC2086
	_ts_d=$(tc_decide "$_ts_now" "$(tc_clock)" "$TC_VA" "$TC_VU" $TC_OFFS)
	# shellcheck disable=SC2086 # the decision's words
	set -- $_ts_d
	case $1:${2-} in
	set:*)
		# shellcheck disable=SC2034 # read by service.sh
		TC_TURN=$_ts_now
		_ts_new=$(($(tc_clock) + $2))
		if tc_set "$_ts_new"; then
			if [ "$2" -gt 0 ]; then _ts_dir=forward; else _ts_dir=back; fi
			log "time: clock set $_ts_dir by ${2#-} s over Tor ($_ts_pools pools agree within $3 s)"
			TC_FOR=$TC_PID
			TC_OFFS=
			TC_HELD=
		else
			tc_failed "$_ts_now" "Android refused to set the clock"
		fi
		;;
	keep:close)
		log "time: checked over Tor: $_ts_pools pools agree within $4 s, the clock is $3 s off; not changed"
		TC_FOR=$TC_PID
		TC_OFFS=
		TC_HELD=
		;;
	keep:few) tc_failed "$_ts_now" "only $3 pools answered ($TC_NFAIL failed), $TC_MIN needed" ;;
	keep:disagree) tc_failed "$_ts_now" "the pools disagree by $3 s" ;;
	keep:consensus) tc_failed "$_ts_now" "tor's consensus times could not be read" ;;
	keep:early) tc_failed "$_ts_now" "a correction of $3 s would put the clock before tor's consensus" ;;
	keep:late) tc_failed "$_ts_now" "a correction of $3 s would put the clock a day past tor's consensus" ;;
	wait:stale)
		# The watch is asked for a fresh look, and the decision made again
		# at the next turn; logged once while no look comes.
		CELL_LOOK_NEXT=0
		if [ "$TC_HELD" = stale ]; then
			TC_HELD='stale call state'
			# shellcheck disable=SC2086
			log "time: a correction of $(tc_median $TC_OFFS) s waits: $(tc_hold_text stale)"
		elif [ "$TC_HELD" != 'stale call state' ]; then
			TC_HELD=stale
		fi
		;;
	wait:*)
		if [ "$2" != "$TC_HELD" ]; then
			TC_HELD=$2
			# shellcheck disable=SC2086
			log "time: a correction of $(tc_median $TC_OFFS) s waits: $(tc_hold_text "$2")"
		fi
		;;
	*) tc_failed "$_ts_now" "no decision" ;;
	esac
	return 0
}

# --- IPv6 off, per interface ----------------------------------------------------------

# ipv6_sweep: switch IPv6 off and router advertisements off on every
# interface except loopback (Android needs ::1). Android's NetworkStack
# switches IPv6 back on for each network it brings up, so this runs again
# whenever an interface or address changes (ipv6_guard). With MOD9's
# switch on (IMS_IPV6=1, service.sh only) and the connectivity dump read
# (IMS_IF_OK=1), the interfaces in IMS_IF are left as Android sets them
# (no disable_ipv6, accept_ra or autoconf write), and "all" is not
# written, since writing it switches IPv6 off on every interface; "default"
# and every other interface are switched off as before. Otherwise (the
# switch off, as installed, or the dump unreadable) every interface and
# "all" are. (IPV6_CONF: the unit tests' stand-in for /proc's tree.)
IPV6_CONF=/proc/sys/net/ipv6/conf
ipv6_sweep() {
	_is_keep=
	_is_all=1
	if [ "${IMS_IPV6:-0}" = 1 ] && [ "${IMS_IF_OK:-0}" = 1 ]; then
		_is_all=0
		_is_keep=" ${IMS_IF-} "
	fi
	for _is_d in "$IPV6_CONF"/*; do
		_is_i=${_is_d##*/}
		[ "$_is_i" = lo ] && continue
		[ "$_is_i" = all ] && [ "$_is_all" = 0 ] && continue
		case $_is_keep in *" $_is_i "*) continue ;; esac
		[ -w "$_is_d/disable_ipv6" ] || continue
		_is_v=$(read_value "$_is_d/accept_ra")
		[ "$_is_v" = 0 ] || write_value "$_is_d/accept_ra" 0
		_is_v=$(read_value "$_is_d/autoconf")
		[ "$_is_v" = 0 ] || write_value "$_is_d/autoconf" 0
		_is_v=$(read_value "$_is_d/disable_ipv6")
		if [ "$_is_v" != 1 ]; then
			write_value "$_is_d/disable_ipv6" 1
			[ "$_is_i" = all ] || [ "$_is_i" = default ] || log "ipv6: switched off again on $_is_i"
		fi
	done
	# Writing 1 to "all" also switches loopback off; switch it back on.
	[ "$(read_value "$IPV6_CONF/lo/disable_ipv6")" = 0 ] ||
		write_value "$IPV6_CONF/lo/disable_ipv6" 0
	return 0
}

# --- MOD9: IPv6 left on for IMS, PH3's switch ---------------------------------------

# For PH3's measurement only (module README, "PH3's IMS switch"): the
# owner may write "on", by hand, into this root-only file; from the next
# start of service.sh the IPv6 sweep then leaves alone the interfaces of
# the networks with the IMS or EIMS capability and without INTERNET, as
# 'dumpsys connectivity' shows them. It changes no firewall rule: the
# firewall refuses IMS traffic as before (FW6 is a later step). As
# installed there is no file and the sweep is as before.
IMS_IPV6_FILE=/data/adb/antumbra-ims-ipv6

# ims_ipv6_switch: 1 when IMS_IPV6_FILE is a regular file of root's that
# neither its group nor others may write (cell_gate_owner_ok), not a link,
# whose first line is exactly "on"; 0 otherwise. service.sh reads it once,
# at its start (IMS_IPV6).
ims_ipv6_switch() {
	if [ -f "$IMS_IPV6_FILE" ] && [ ! -L "$IMS_IPV6_FILE" ] && cell_gate_owner_ok "$IMS_IPV6_FILE" &&
		[ "$(read_value "$IMS_IPV6_FILE")" = on ]; then
		echo 1
	else
		echo 0
	fi
}

# conn_dump: 'dumpsys connectivity networks' (one line per network,
# NetworkAgentInfo{...}), bounded as cell_dump is.
conn_dump() { $TB timeout 4 /system/bin/dumpsys -t 3 connectivity networks 2>/dev/null; }

# ims_ifaces: read 'dumpsys connectivity networks' on standard input and
# print, on one line and separated by spaces, the interfaces (InterfaceName,
# stacked links too) of the networks whose Capabilities include IMS or EIMS
# and not INTERNET. An interface of a network with INTERNET is never
# printed, nor lo, all, default or wlan*, nor a name other than
# [A-Za-z0-9_.-] (and . and ..). Only whole lines count: a network's line
# that starts with NetworkAgentInfo{ and whose capability list ends in a
# space (a line cut short is skipped). Returns 1, printing nothing, when no
# such line was read (the dump empty, cut short or not the right one): the
# sweep then leaves nothing alone.
ims_ifaces() {
	_ii_n=0
	_ii_keep=
	_ii_net=
	while IFS= read -r _ii_l; do
		case $_ii_l in *'NetworkAgentInfo{'*) ;; *) continue ;; esac
		_ii_h=${_ii_l%%NetworkAgentInfo\{*}
		case $_ii_h in *[!' ']*) continue ;; esac
		case $_ii_l in *'Capabilities: '*) ;; *) continue ;; esac
		_ii_c=${_ii_l#*Capabilities: }
		_ii_r=${_ii_c%%[!ABCDEFGHIJKLMNOPQRSTUVWXYZ_\&]*}
		case ${_ii_c#"$_ii_r"} in ' '*) ;; *) continue ;; esac
		_ii_n=$((_ii_n + 1))
		case "&$_ii_r&" in
		*'&INTERNET&'*) _ii_k=net ;;
		*'&IMS&'* | *'&EIMS&'*) _ii_k=ims ;;
		*) continue ;;
		esac
		_ii_s=$_ii_l
		while :; do
			case $_ii_s in *'InterfaceName: '*) ;; *) break ;; esac
			_ii_s=${_ii_s#*InterfaceName: }
			_ii_i=${_ii_s%%[' 	']*}
			case $_ii_i in
			'' | . | .. | *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-]*) continue ;;
			esac
			if [ "$_ii_k" = net ]; then
				_ii_net="$_ii_net $_ii_i"
			else
				_ii_keep="$_ii_keep $_ii_i"
			fi
		done
	done
	[ "$_ii_n" -gt 0 ] || return 1
	_ii_o=
	for _ii_i in $_ii_keep; do
		case $_ii_i in lo | all | default | wlan*) continue ;; esac
		case "$_ii_net " in *" $_ii_i "*) continue ;; esac
		case "$_ii_o " in *" $_ii_i "*) continue ;; esac
		_ii_o="$_ii_o $_ii_i"
	done
	printf '%s\n' "${_ii_o# }"
}

# ims_ipv6_refresh NOW AGE [log]: with the switch on (IMS_IPV6=1), read the
# interfaces to leave alone again (IMS_IF, and IMS_IF_OK: 1 when the dump
# was read, 0 when not: then nothing is left alone) unless the last reading
# is younger than AGE seconds (then returns 1). With "log", a reading that
# differs from the last one is logged (one line per change; the 10-second
# loop alone logs, so that each change is logged once). Does nothing with
# the switch off.
ims_ipv6_refresh() {
	[ "${IMS_IPV6:-0}" = 1 ] || return 0
	if [ -n "${IMS_IF_AT-}" ] && [ "$1" -ge "$IMS_IF_AT" ] && [ $(($1 - IMS_IF_AT)) -lt "$2" ]; then
		return 1
	fi
	IMS_IF_AT=$1
	if _ir_d=$(conn_dump) && _ir_s=$(printf '%s\n' "$_ir_d" | ims_ifaces); then
		_ir_ok=1
	else
		_ir_ok=0
		_ir_s=
	fi
	if [ "${3-}" = log ] && { [ "$_ir_ok" != "${IMS_IF_OK-}" ] || [ "$_ir_s" != "${IMS_IF-}" ]; }; then
		if [ "$_ir_ok" = 1 ]; then
			log "ipv6: IMS switch (MOD9): IPv6 left as Android sets it on: ${_ir_s:-no interface}"
		else
			log "ipv6: IMS switch (MOD9): the connectivity dump could not be read; IPv6 off on every interface"
		fi
	fi
	IMS_IF_OK=$_ir_ok
	IMS_IF=$_ir_s
}

# ipv6_pending: true when the sweep would switch IPv6 off on an interface
# now: one not left alone (IMS_IF) reads other than 1. Only Android's
# NetworkStack switches IPv6 on; the sweep itself only switches it off.
ipv6_pending() {
	for _pe_d in "$IPV6_CONF"/*; do
		_pe_i=${_pe_d##*/}
		case $_pe_i in lo | all) continue ;; esac
		case " ${IMS_IF-} " in *" $_pe_i "*) continue ;; esac
		[ -w "$_pe_d/disable_ipv6" ] || continue
		[ "$(read_value "$_pe_d/disable_ipv6")" = 1 ] || return 0
	done
	return 1
}

# --- Runtime directory ------------------------------------------------------------------

# runtime_ready: true if post-fs-data.sh has set up the runtime tmpfs.
runtime_ready() {
	[ -f "$PRIV/prepared" ] && $TB mountpoint -q "$ANTUMBRA_DIR" 2>/dev/null
}

# make_dir PATH UID GID MODE: create a directory with that owner and mode.
make_dir() {
	mkdir -p "$1" && chown "$2:$3" "$1" && chmod "$4" "$1"
}

# runtime_setup: mount a fresh tmpfs over ANTUMBRA_DIR and lay it out.
# Nothing in it ever reaches flash: tor's state, logs, the session record
# and status all disappear at power-off.
runtime_setup() {
	mkdir -p "$ANTUMBRA_DIR" || return 1
	if ! $TB mountpoint -q "$ANTUMBRA_DIR" 2>/dev/null; then
		mount -t tmpfs -o mode=0711,uid=0,gid=0,nosuid,nodev,noexec,size=128m \
			antumbra "$ANTUMBRA_DIR" || return 1
	fi
	chown 0:0 "$ANTUMBRA_DIR" && chmod 0711 "$ANTUMBRA_DIR" &&
		make_dir "$RUN" "$TOR_UID" "$TOR_UID" 0751 &&
		make_dir "$STATE" 0 0 0711 &&
		make_dir "$STATE/tor" "$TOR_UID" "$TOR_UID" 0700 &&
		make_dir "$PRIV" 0 0 0700 &&
		make_dir "$FWDIR" 0 0 0700 &&
		make_dir "$LISTS" 0 0 0755 &&
		make_dir "$LOGDIR" 0 0 0755 || return 1
	: >"$PRIV/prepared"
}

# --- Status ---------------------------------------------------------------------------------

# json_str VALUE: VALUE as a JSON string, or null when empty. Values are
# checked or reduced to safe characters before they get here; this also
# drops anything else.
json_str() {
	if [ -z "$1" ]; then
		printf 'null'
	else
		printf '"%s"' "$(printf '%s' "$1" | tr -cd 'A-Za-z0-9 ._:;,()/=+-')"
	fi
}
json_bool() { if [ "$1" = 1 ]; then printf 'true'; else printf 'false'; fi; }
json_int() {
	case $1 in '' | *[!0-9]*) printf 'null' ;; *) printf '%s' "$1" ;; esac
}

# status_write: write run/status.json from the S_* variables (service.sh
# keeps them). The filter serves it on 127.0.0.1:5380/status under
# "module", and Welcome shows firewall.state, firewall.hash, tor.bootstrap,
# tor.summary, tor.network and tor.error. It is display only: tor's uid can
# write the file too, so nothing may trust it for a decision (the
# firewall's word is the property antumbra.fw.armed, which only root can
# set). Every app can read the status page, so the file holds nothing
# Welcome does not show: not the session ID, not whether the session uses
# bridges (tor.error can say so, when bridges were refused), and nothing
# about calls, callback mode or IMS registration (the cell radio's holds
# and the module's word to Welcome stay out of it).
# module.problem joins the boot's problems (S_PROBLEM) and the current ones
# (S_NOW_PROBLEM).
status_write() {
	_sw_problem=$S_PROBLEM
	[ -z "${S_NOW_PROBLEM-}" ] || _sw_problem=${_sw_problem:+$_sw_problem; }$S_NOW_PROBLEM
	_sw_body=$(
		printf '"problem":%s},' "$(json_str "$_sw_problem")"
		printf '"firewall":{"state":%s,"hash":%s},' "$(json_str "$S_FW_STATE")" "$(json_str "$S_FW_HASH")"
		printf '"tor":{"running":%s,"network":%s,"bootstrap":%s,"summary":%s,"error":%s},' \
			"$(json_bool "$S_TOR_RUNNING")" "$(json_str "$S_TOR_NETWORK")" \
			"$(json_int "$S_TOR_BOOTSTRAP")" "$(json_str "$S_TOR_SUMMARY")" "$(json_str "$S_TOR_ERROR")"
		printf '"dnsfilter":{"running":%s},' "$(json_bool "$S_DNS_RUNNING")"
		printf '"welcome":{"started":%s}}' "$(json_bool "$S_STARTED")"
	)
	_sw_now=$(uptime_s)
	# Written when something changed, and at least once a minute, so that
	# "updated" shows whether service.sh is still running.
	if [ "$_sw_body" = "${S_LAST_BODY-}" ] && [ $((_sw_now - ${S_LAST_WRITE:-0})) -lt 60 ]; then
		return 0
	fi
	_sw_json=$(
		printf '{"schema":1,'
		printf '"module":{"version":%s,"updated":%s,' \
			"$(json_str "$S_VERSION")" "$(json_str "$(date -u '+%Y-%m-%dT%H:%M:%SZ')")"
		printf '%s' "$_sw_body"
	)
	# The writer runs as uid 2950: it creates a new file next to the old
	# one and renames it over, so the filter never reads half a file.
	# shellcheck disable=SC2016 # expanded by the writer's shell
	printf '%s\n' "$_sw_json" | as_user "$TOR_UID" -- /system/bin/sh -c \
		'umask 022; t=$1/.status.json.new; cat >"$t" && mv -f "$t" "$1/status.json"' \
		sh "$RUN" 2>>"$LOGDIR/module.log" || return 1
	S_LAST_BODY=$_sw_body
	S_LAST_WRITE=$_sw_now
	# UI5: when Tor's part changed, Welcome's Tor widget reads the page
	# again. In the background, so a slow framework never holds the loop;
	# the broadcast carries nothing, and fails quietly before the
	# framework is up or without Welcome.
	_sw_tor="$S_TOR_RUNNING/$S_TOR_NETWORK/$S_TOR_BOOTSTRAP/$S_TOR_ERROR"
	if [ "$_sw_tor" != "${S_LAST_TOR-}" ]; then
		S_LAST_TOR=$_sw_tor
		tor_widget_poke
	fi
}

# tor_widget_poke: ask Welcome's Tor widget (UI5) to read the status page
# again: an explicit broadcast to its provider, for the user in front.
TOR_WIDGET=org.antumbra.welcome/.TorWidget
TOR_WIDGET_ACTION=org.antumbra.welcome.action.TOR_STATUS
tor_widget_poke() {
	[ -x /system/bin/am ] || return 0
	$TB timeout 10 /system/bin/am broadcast --user current -a "$TOR_WIDGET_ACTION" -n "$TOR_WIDGET" >/dev/null 2>&1 &
}
