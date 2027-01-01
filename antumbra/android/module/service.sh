#!/system/bin/sh
# shellcheck source-path=SCRIPTDIR
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Antumbra module: the late_start service stage.
#
# Magisk (and KernelSU) start this script without waiting for it, while
# Android finishes booting. It keeps running until shutdown and looks
# after tor, the DNS filter and the firewall.
#
# Order (shared contract):
#   1. the DNS filter as uid 2951 (first, so that it holds 127.0.0.1:5335
#      before an app can take the port);
#   2. tor as uid 2950, with the network off (DisableNetwork 1);
#   3. 'antumbra-fw apply', checked with 'status' and with who holds the
#      service ports; only then 'resetprop -n antumbra.fw.armed <hash
#      prefix>';
#   4. run/status.json;
#   5. IPv6 off on every interface, again whenever NetworkStack switches it
#      on (with PH3's IMS switch, MOD9, written by hand, not on those of
#      IMS and EIMS networks without INTERNET); Wi-Fi calling and video
#      calling kept off (MOD7: their force-on
#      properties read every 30 seconds from the first turn and set to 0
#      again if something wrote another value, but not during a call,
#      callback mode or the 5 minutes after a call);
#   6. once boot has completed: the fail-safe Settings, mobile data off;
#      then, at every turn, the cell radio's watch (lib/antumbra.sh, "The
#      cell radio"): enable_cellular_on_boot and mobile_data_always_on 0,
#      airplane mode's radio list narrowed to the cell radio once airplane
#      mode has read off for 30 seconds, and the cell radio switched off
#      (airplane mode) whenever something switched it on, unless a call,
#      emergency callback mode or a call in the last 5 minutes holds it
#      (enable_cellular_on_boot is kept at 1 while that hold lasts); after
#      each look, the module's word on the calls of the last 5 minutes
#      (emergency, ordinary, unknown or none) to Welcome alone, through its
#      provider as root, while Welcome is the device owner (MOD11); and the
#      module's word on the cell radio (this phone's Phone-mode gate, what
#      the module carries out, the radio as it read it; WEL8's module_cell),
#      so that Welcome offers only what the gate allows; and the apps with
#      carrier privileges, from the telephony registry's dump every 5
#      minutes and soon after the SIM or the installed apps change, to
#      Welcome when they change (MOD10's live list, method module_carrier),
#      which refuses those WEL9 may refuse; and the look (UI2): Antumbra's
#      Material You palette for the user in the foreground, once per user
#      (lib/antumbra.sh, "The look"); and the launcher (UI4): Lawnchair's
#      first settings and the home app, once per user, before Lawnchair
#      first starts for it (lib/antumbra.sh, "The launcher"); and, while
#      tor is connected, its built circuits to Welcome alone for its Tor
#      page (UI5, method module_circuits), never into status.json; on
#      LineageOS, its own lock-screen switches (UI5 part 4): USB data off
#      while locked, once per boot, and the scrambled PIN pad, once per
#      user; and the auto reboot: a restart once the phone has stayed
#      locked for 18 hours (/data/adb/antumbra-reboot: other hours, or 0
#      for never), never during a call, callback mode or the 5 minutes
#      after a call; and, once tor has connected, the time over Tor (MOD2):
#      the Date headers of HTTPS servers from independent pools, fetched
#      through Tor as uid 2952, and the clock set through AlarmManager
#      only when they agree, never during a call, callback mode or the 5
#      minutes after a call (automatic time stays off);
#   7. wait for the Welcome screen's Start (started=1 in its provider, and
#      Welcome the device owner): offline keeps tor's network off; direct
#      and bridges set the bridges, if any, and DisableNetwork 0 over tor's
#      control socket, once the firewall is live and no other uid holds a
#      service port; a session that chose Phone (cell=phone) or mobile data
#      (cell=data) has the cell radio switched on at Start, mobile data off
#      first, as far as the gate in /data/adb/antumbra-cell allows (none
#      allows it as installed); in a mobile-data session mobile data then
#      comes on over the live firewall; in every other session it is kept
#      off;
#   8. then, until shutdown: at every turn, check who holds 9040, 9053,
#      5335 and 5380 and go back to the armed state while another uid
#      does; restart tor or the filter if they stop; check the firewall
#      every 30 seconds and reload it if it is not live; keep status.json
#      up to date; after any radio switch-on, mobile data off again, and
#      enable_cellular_on_boot 0 again once no hold lasts; at shutdown, put
#      the fail-safe Settings back and store airplane mode off for the next
#      start (unless a call holds it).
#
# Schedules use the time since boot (/proc/uptime), never the clock.

umask 022
MODDIR=${0%/*}
LOG_TAG=service
# shellcheck source=lib/antumbra.sh
. "$MODDIR/lib/antumbra.sh"

# Status shown in run/status.json (status_write).
S_VERSION=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null)
S_PROBLEM=
S_NOW_PROBLEM=
S_FW_STATE=armed
S_FW_HASH=
S_TOR_RUNNING=0
S_TOR_NETWORK=disabled
S_TOR_BOOTSTRAP=
S_TOR_SUMMARY=
S_TOR_ERROR=
S_DNS_RUNNING=0
S_STARTED=0

# The session, once read from Welcome (session_read).
SES_MODE=
SES_MAC=
SES_KIND=
# The session's choice for the cell radio: off, phone (calls and texts: the
# radio on after Start, mobile data off) or data (also mobile data on);
# session_cell reads it. The gate in force at Start (SES_GATE) and the gate
# now cap what is carried out (lib/antumbra.sh, cell_effective).
SES_CELL=off
SES_GATE=off
# 1 once a row showed that this Welcome has no cell column (an older one),
# and that Welcome process's session_id (session_row): a new one before
# Start has its row read with the cell column again.
WELCOME_OLD=0
WELCOME_OLD_SID=
# pending: the network is to be opened when tor and the firewall are ready;
# open: opened (or nothing to do: offline); failed: this session's bridges
# cannot work.
SES_NET=
# Current problems, joined into S_NOW_PROBLEM for status.json (with
# P_CELL, which cell_step keeps).
P_PORTS=
P_WELCOME=
# wanted: the firewall could not even be armed, so Wi-Fi and mobile data
# off as soon as the framework answers; waiting: done, and the cell radio
# and Bluetooth go off as soon as no call holds them; switched: all done.
RADIOS=

# --- 0. The runtime directory and a single copy of this script --------------

if ! runtime_ready; then
	# post-fs-data.sh did not run (it timed out, or the module was enabled
	# without a reboot). Close the network now and carry on, but say so:
	# saved Wi-Fi networks and the DHCP memory are not protected this boot.
	mkdir -p "$ARMDIR"
	ANTUMBRA_DIR=$ARMDIR "$BIN/antumbra-fw" arm >/dev/null 2>&1
	runtime_setup || {
		echo "antumbra: cannot set up $ANTUMBRA_DIR" >&2
		exit 1
	}
	chmod 0711 /data/adb
	S_PROBLEM="post-fs-data did not run in this boot"
	log "PROBLEM: $S_PROBLEM"
fi
_p=$(read_value "$PRIV/problem")
[ -n "$_p" ] && S_PROBLEM=${S_PROBLEM:+$S_PROBLEM; }$_p

if ! mkdir "$PRIV/service.lock" 2>/dev/null; then
	_other=$(read_value "$PRIV/service.lock/pid")
	if [ -n "$_other" ] && kill -0 "$_other" 2>/dev/null; then
		log "already running (pid $_other)"
		exit 0
	fi
fi
echo $$ >"$PRIV/service.lock/pid"
log "starting (module ${S_VERSION:-unknown})"

# --- Pieces of the loop below ----------------------------------------------------

# refresh_tor [ask]: update S_TOR_RUNNING; with "ask", also ask tor for
# its bootstrap progress (S_TOR_BOOTSTRAP, S_TOR_SUMMARY). Returns 1 if tor
# is not running.
refresh_tor() {
	if ! pid_alive "$PRIV/tor.pid" "$TOR_UID"; then
		S_TOR_RUNNING=0
		S_TOR_BOOTSTRAP=
		S_TOR_SUMMARY=
		return 1
	fi
	S_TOR_RUNNING=1
	if [ "${1-}" = ask ] && _rt=$(tor_bootstrap); then
		S_TOR_BOOTSTRAP=${_rt%%	*}
		S_TOR_SUMMARY=${_rt#*	}
	fi
	return 0
}

# firewall_closed: the full rule set is not live (taken back, or it could
# not be loaded). S_FW_STATE becomes "failed" if the arm set is in place
# (or a partial set: its egress gates let out nothing but what they mark).
# Otherwise one more 'flush' (back to armed); if even that leaves the
# network open, S_FW_STATE becomes "open" and Wi-Fi and mobile data go
# off as soon as the framework answers, the cell radio and Bluetooth when
# no call holds them (the second line of defence).
firewall_closed() {
	S_FW_HASH=
	case $(fw_state) in
	armed | partial)
		S_FW_STATE=failed
		return 0
		;;
	esac
	fw flush >/dev/null 2>>"$LOGDIR/firewall.log"
	case $(fw_state) in
	armed | partial)
		S_FW_STATE=failed
		return 0
		;;
	esac
	[ "$S_FW_STATE" = open ] ||
		log "firewall: OPEN: not even the arm set could be loaded; the radios go off"
	S_FW_STATE=open
	case $RADIOS in waiting | switched) ;; *) RADIOS=wanted ;; esac
	return 1
}

# firewall_up: load and publish the full rule set (fw_publish).
firewall_up() {
	if S_FW_HASH=$(fw_publish); then
		S_FW_STATE=live
		log "firewall: live, antumbra.fw.armed=$S_FW_HASH"
		return 0
	fi
	firewall_closed
	return 1
}

# apply_settings: the fail-safe Settings.Global values (lib/settings.conf,
# which gives the reason for each; among them the cell radio's
# enable_cellular_on_boot=0), mobile data off for every SIM, and Wi-Fi
# scanning for location off now, in Wi-Fi's own store (in RAM); the
# Settings value is what Wi-Fi copies at the next boot.
apply_settings() {
	_as_bad=$(settings_apply)
	mobile_data_off
	/system/bin/cmd wifi set-scan-always-available disabled >/dev/null 2>&1
	if [ -n "$_as_bad" ]; then
		log "settings: could not set:$_as_bad"
	else
		log "settings: fail-safe values set"
	fi
}

# shutdown_check: once Android has begun to shut down
# (sys.shutdown.requested, set by ShutdownThread before anything else),
# put the fail-safe Settings back, so that a start without the module
# finds them: a new MAC address for every connection even after a "keep"
# session, mobile data off even if it was switched on in this session, and
# the cell radio off at the next start (enable_cellular_on_boot=0, also
# when the watch kept it at 1 for a hold: a restart is a new power-on, the
# phone process is not restarted before it, and an emergency call still
# switches the radio on at the next start). Then,
# if airplane mode is on (the module's run-time switch-off), store it off
# and cell_on=1 without a broadcast, unless a call holds it (cell_shutdown):
# the next start then has the radio off and Wi-Fi under Welcome's control.
# Best effort: the framework may be gone before this runs, and a crash or
# a forced power-off skips it. Returns 0 if Android is shutting down.
SHUTDOWN_DONE=0
shutdown_check() {
	[ "$SHUTDOWN_DONE" = 0 ] || return 0
	[ -n "$(getprop sys.shutdown.requested 2>/dev/null)" ] || return 1
	SHUTDOWN_DONE=1
	settings_apply >/dev/null
	mobile_data_off
	log "shutdown: fail-safe Settings put back"
	[ "$SETTINGS_DONE" = 1 ] && cell_shutdown "$(uptime_s)"
	return 0
}

# nap SECONDS: sleep, a second at a time, watching for shutdown.
nap() {
	_np=$1
	while [ "$_np" -gt 0 ]; do
		sleep 1
		_np=$((_np - 1))
		[ "$SHUTDOWN_DONE" = 0 ] && shutdown_check && return 0
	done
}

# session_cell ROW: the session's choice for the cell radio, from the row's
# cell column (shared contract, design section 3): "off", "phone" (calls
# and texts: the radio on after Start, mobile data off) or "data" (also
# mobile data on, through Tor). Anything else, and "data" in an offline
# session (mobile data is an Internet), is refused (returns 1): the row is
# invalid and the module keeps waiting. This is the only place that reads
# it; the gate (cell_gate) decides how much of it is carried out.
session_cell() {
	_sc_c=$(row_get "$1" cell)
	case $_sc_c in off | phone | data) ;; *) return 1 ;; esac
	if [ "$_sc_c" = data ] && [ "$(row_get "$1" tor_mode)" = offline ]; then
		return 1
	fi
	echo "$_sc_c"
}

# session_row: Welcome's row into _sr_row (not in a subshell: it sets what
# it learns): with the cell column, or without it while this Welcome
# process has none (WELCOME_OLD, latched with its session_id in
# WELCOME_OLD_SID). Such a row with another session_id is a new Welcome
# process, perhaps an updated Welcome: its row is asked again with the
# column, in the same turn. Returns 1 when there is no row to read yet.
session_row() {
	if [ "$WELCOME_OLD" = 1 ]; then
		_sr_row=$(welcome_query started:tor_mode:mac:session_id) || return 1
		_sr_sid=$(row_get "$_sr_row" session_id)
		# Latched without a session ID (its first row could not be read):
		# this is that process's.
		[ -n "$WELCOME_OLD_SID" ] || WELCOME_OLD_SID=$_sr_sid
		if [ -z "$_sr_sid" ] || [ "$_sr_sid" = "$WELCOME_OLD_SID" ]; then
			return 0
		fi
		WELCOME_OLD=0
		log "welcome: Welcome started again (a new session); its row is read with the cell column again"
	fi
	_sr_row=$(welcome_row)
	case $? in
	0) return 0 ;;
	2)
		# Only Welcome's own answer (as the device owner) counts.
		welcome_is_owner || return 1
		WELCOME_OLD=1
		log "welcome: this Welcome has no cell column (an older one); its sessions keep the cell radio off"
		_sr_row=$(welcome_query started:tor_mode:mac:session_id) || return 1
		WELCOME_OLD_SID=$(row_get "$_sr_row" session_id)
		return 0
		;;
	esac
	return 1
}

# session_read: read Welcome's row. Returns 0 once started=1 has been read
# with valid values from Welcome as the device owner, and keeps that
# session (SES_*) for the rest of the boot: Welcome starts a new, unstarted
# session if its process dies, and that must not change what was chosen.
# A Welcome without the cell column (from before WEL8) answers "Unknown
# column: cell": its row is read without it, and its sessions keep the
# cell radio off. That holds for that Welcome process only: before Start, a
# new session_id (a new Welcome process, an updated Welcome perhaps) has
# its row read with the cell column again.
session_read() {
	session_row || return 1
	# Before Start a new session_id means a new Welcome process, which
	# holds no word from the module yet (cell_offer_tell).
	_sr_sid=$(row_get "$_sr_row" session_id)
	[ -z "$_sr_sid" ] || WELCOME_SID=$_sr_sid
	[ "$(row_get "$_sr_row" started)" = 1 ] || return 1
	_sr_mode=$(row_get "$_sr_row" tor_mode)
	_sr_mac=$(row_get "$_sr_row" mac)
	_sr_bad=
	case $_sr_mode in direct | bridges | offline) ;; *) _sr_bad=tor_mode ;; esac
	case $_sr_mac in new | keep) ;; *) _sr_bad=mac ;; esac
	case $_sr_sid in '' | *[!0-9a-f]*) _sr_bad=session_id ;; esac
	[ "${#_sr_sid}" -ge 8 ] && [ "${#_sr_sid}" -le 64 ] || _sr_bad=session_id
	if [ "$WELCOME_OLD" = 1 ]; then
		_sr_cell=off
	else
		_sr_cell=$(session_cell "$_sr_row") || _sr_bad=cell
	fi
	if [ -n "$_sr_bad" ]; then
		log "welcome: the row has an invalid $_sr_bad; still waiting"
		return 1
	fi
	# Only Welcome's answer counts, and Welcome's only while it is the
	# device owner (welcome_is_owner).
	if ! welcome_is_owner; then
		if [ -z "$P_WELCOME" ]; then
			P_WELCOME="$WELCOME_PKG is not the device owner: Start is not trusted"
			log "welcome: $P_WELCOME; still waiting"
		fi
		return 1
	fi
	P_WELCOME=
	SES_KIND=
	if [ "$_sr_mode" = bridges ]; then
		# One query for the bridges, with the session ID in front: the
		# bridge lines are the rest of the output, and the ID shows that
		# they belong to the session read above.
		welcome_query session_id:bridges >"$PRIV/bridges.raw" || return 1
		_sr_pre="Row: 0 session_id=$_sr_sid, bridges="
		if [ "$(head -n 1 "$PRIV/bridges.raw" | cut -c1-${#_sr_pre})" != "$_sr_pre" ]; then
			log "welcome: the bridges row is not for this session; still waiting"
			return 1
		fi
		sed "1s/^Row: 0 session_id=$_sr_sid, bridges=//" "$PRIV/bridges.raw" >"$PRIV/bridges"
		rm -f "$PRIV/bridges.raw"
		if ! SES_KIND=$(bridges_check "$PRIV/bridges"); then
			S_TOR_ERROR="bridges refused: $SES_KIND"
			log "welcome: $S_TOR_ERROR"
			SES_KIND=bad
		fi
	fi
	SES_MODE=$_sr_mode
	SES_MAC=$_sr_mac
	SES_CELL=$_sr_cell
	# The gate in force at Start is kept for the session, and can only go
	# down from here: a gate lowered later holds until the next start, a
	# gate raised later changes nothing until then (cell_gate_step,
	# cell_effective).
	SES_GATE=$(cell_gate)
	CELL_GATE=$SES_GATE
	S_STARTED=1
	# The session record stays in the root-only state directory; status.json,
	# which every app can read, says only that a session started.
	printf 'session_id=%s\ntor_mode=%s\nmac=%s\ncell=%s\ngate=%s\n' "$_sr_sid" "$SES_MODE" "$SES_MAC" "$SES_CELL" \
		"$SES_GATE" >"$PRIV/session"
	chmod 0600 "$PRIV/session"
	log "welcome: session started (tor $SES_MODE, MAC $SES_MAC, cell radio $SES_CELL, gate $SES_GATE)"
	if [ "$(cell_rank "$SES_CELL")" -gt "$(cell_rank "$SES_GATE")" ]; then
		log "cell: the session chose $SES_CELL; this phone's gate allows $SES_GATE, so the module carries out $(cell_effective)"
	fi
	return 0
}

# session_network: carry out the session's tor choice. Called when the
# session starts, and again at every turn while it is pending (tor
# restarted, the firewall not live, a service port taken).
session_network() {
	case $SES_MODE in
	offline)
		SES_NET=open
		S_TOR_NETWORK=disabled
		log "tor: offline session; the network stays off"
		return 0
		;;
	esac
	if [ "$SES_KIND" = bad ]; then
		SES_NET=failed
		return 1
	fi
	if [ "$SES_KIND" = pt ] && [ ! -x "$BIN/lyrebird" ]; then
		SES_NET=failed
		S_TOR_ERROR="these bridges need pluggable transports, which this module does not include"
		log "tor: $S_TOR_ERROR"
		return 1
	fi
	# Only over a live firewall, and only while no other uid holds tor's
	# ports (tor could not bind them, and the squatter would get the
	# traffic); until then tor keeps the network off.
	if [ "$S_FW_STATE" != live ] || ! listeners_ok || ! tor_ready; then
		SES_NET=pending
		return 1
	fi
	_sn_cmd='SETCONF'
	if [ "$SES_MODE" = bridges ]; then
		_sn_cmd="$_sn_cmd UseBridges=1"
		if [ "$SES_KIND" = pt ]; then
			_sn_cmd="$_sn_cmd ClientTransportPlugin=\"meek_lite,obfs4,webtunnel exec $BIN/lyrebird\""
		fi
		while IFS= read -r _sn_line || [ -n "$_sn_line" ]; do
			[ -n "$_sn_line" ] && _sn_cmd="$_sn_cmd Bridge=\"$_sn_line\""
		done <"$PRIV/bridges"
	fi
	_sn_cmd="$_sn_cmd DisableNetwork=0"
	_sn_out=$(printf '%s\r\n' "$_sn_cmd" | torctl)
	if torctl_ok "$_sn_out" 1; then
		SES_NET=open
		S_TOR_NETWORK=enabled
		S_TOR_ERROR=
		log "tor: network on ($SES_MODE)"
		return 0
	fi
	# tor refused the whole SETCONF (55x: an option or value it cannot
	# use): nothing changed, the network stays off, and sending the same
	# settings again cannot help, so this session's network has failed,
	# unless tor could not bind a listener port (553 "Failed to bind"),
	# which works once the port is free. Any other failure (no answer, the
	# control socket gone while tor restarts) is tried again. tor's reason
	# is shown without quoted values, so it names no bridge.
	_sn_err=$(printf '%s\n' "$_sn_out" | tr -d '\r' | sed -n 's/^5[0-9][0-9][ -]//p' | head -n 1 |
		sed 's/"[^"]*"//g' | cut -c1-100)
	if printf '%s\n' "$_sn_out" | tr -d '\r' | grep -q '^55[0-9][ -]' &&
		! printf '%s\n' "$_sn_out" | grep -q -i 'bind'; then
		SES_NET=failed
	else
		SES_NET=pending
	fi
	_sn_err=${_sn_err:-tor did not answer}
	if [ "$_sn_err" != "$S_TOR_ERROR" ]; then
		S_TOR_ERROR=$_sn_err
		log "tor: could not switch the network on: $S_TOR_ERROR"
	fi
	return 1
}

# ports_check: who holds the service ports. While another uid holds one,
# the property goes, the firewall goes back to armed (no redirect: the
# squatter is sent nothing), and tor's network is not switched on; once
# the ports are free, the full rule set is loaded again at once (FW_NEXT).
ports_check() {
	if listeners_ok; then
		if [ -n "$PORTS_LOGGED" ]; then
			log "ports: free again"
			PORTS_LOGGED=
			FW_NEXT=0
		fi
		P_PORTS=
	else
		P_PORTS="service port taken: $PORTS_BAD"
		if [ "$PORTS_BAD" != "$PORTS_LOGGED" ]; then
			log "ports: $PORTS_BAD"
			PORTS_LOGGED=$PORTS_BAD
		fi
		if [ "$S_FW_STATE" = live ]; then
			fw_unpublish "$PORTS_BAD"
			firewall_closed
		fi
	fi
}

# PH3's IMS switch (MOD9; lib/antumbra.sh, IMS_IPV6_FILE), read once, here:
# a change takes effect from the next start. Off as installed.
IMS_IPV6=$(ims_ipv6_switch)
IMS_IF=
IMS_IF_OK=
IMS_IF_AT=
[ "$IMS_IPV6" = 1 ] &&
	log "ipv6: IMS switch (MOD9) on: IPv6 left as Android sets it on the interfaces of IMS and EIMS networks without INTERNET"

# ipv6_guard: switch IPv6 off at once whenever an interface or address
# changes (ip monitor), and every 10 seconds in any case. With the IMS
# switch on, the interfaces to leave alone are read again from the
# connectivity dump before each sweep: every 10 seconds, and at a change
# unless that loop read it less than 2 seconds before (a burst of changes,
# most of them the sweep's own, reads it once); if Android has switched
# IPv6 on somewhere meanwhile (ipv6_pending), the sweep waits those 2
# seconds and reads it again, so that a network that has just come up is
# seen before its interface is switched off. Only the 10-second loop logs
# a new set.
ipv6_guard() {
	[ "$IMS_IPV6" = 1 ] && ims_ipv6_refresh "$(uptime_s)" 0 log
	ipv6_sweep
	if [ -x /system/bin/ip ]; then
		/system/bin/ip -o monitor link address 2>/dev/null | while read -r _ig_line; do
			if [ "$IMS_IPV6" = 1 ] && ! ims_ipv6_refresh "$(uptime_s)" 2 && ipv6_pending; then
				sleep 2
				ims_ipv6_refresh "$(uptime_s)" 2
			fi
			ipv6_sweep
		done &
	fi
	while :; do
		sleep 10
		[ "$IMS_IPV6" = 1 ] && ims_ipv6_refresh "$(uptime_s)" 0 log
		ipv6_sweep
	done
}

# --- 1-5. Filter, tor, firewall, status, IPv6 ---------------------------------------

# What post-fs-data.sh left: armed, unless arming failed.
_st=$(fw_state)
case $_st in
armed) S_FW_STATE=armed ;;
live | partial)
	S_FW_STATE=armed
	log "firewall: '$_st' at start; loading the full rule set again"
	;;
*)
	S_FW_STATE=open
	log "firewall: OPEN at start (state '$_st'): the arm set is not in place"
	;;
esac

start_dnsfilter
start_tor
firewall_up || log "firewall: the network stays closed; trying again every 30 seconds"
# A port taken already: the loop loads the rule set as soon as it is free.
PORTS_LOGGED=
listeners_ok || PORTS_LOGGED=$PORTS_BAD
sleep 1
pid_alive "$PRIV/dnsfilter.pid" "$DNS_UID" && S_DNS_RUNNING=1
refresh_tor
status_write
ipv6_guard </dev/null >/dev/null 2>&1 &

# --- 6-8. The loop ------------------------------------------------------------------------
#
# Every 2 seconds while something is changing (before Start, while tor's
# network waits to be switched on, while tor connects, while a program is
# down, while a port is taken), else every 5. Welcome's provider is asked
# every 2 seconds for the first 3 minutes after the framework answers,
# then every 5 ('content' starts a Java process each time).

# ims_guard NOW: Wi-Fi calling and video calling off (MOD7). post-fs-data.sh
# set their force-on properties to 0 in memory after Android had loaded
# its stored persistent properties; this covers a value written later: in
# the first turn and every 30 seconds (getprop only while they read 0) the
# 0 is set again, in memory only as before, and without a record (only
# post-fs-data.sh records, so uninstall.sh never puts back the module's own
# 0s). A write that is due waits while the cell radio's watch holds its
# steps (cell_hold: a call, callback mode, the 5 minutes after a call, or a
# state it cannot read), so that IMS is not reconfigured during or right
# after a call; it is tried again at every turn until the hold ends. The
# hold and the write are each logged the first time of the boot only.
IMS_NEXT=0
IMS_LOGGED=0
IMS_HOLD_LOGGED=0
ims_guard() {
	[ "$1" -ge "$IMS_NEXT" ] || return 0
	ims_off_due >/dev/null || {
		IMS_NEXT=$(($1 + 30))
		return 0
	}
	if _ig_why=$(cell_hold "$1"); then
		if [ "$IMS_HOLD_LOGGED" = 0 ]; then
			IMS_HOLD_LOGGED=1
			log "Wi-Fi calling: setting 0 again waits, held: $_ig_why ($(cell_hold_text "$_ig_why")); logged once per boot"
		fi
		return 0
	fi
	IMS_NEXT=$(($1 + 30))
	# shellcheck disable=SC2119 # no record: only post-fs-data.sh records
	_ig=$(ims_off)
	_ig_rc=$?
	[ -z "$_ig" ] && [ "$_ig_rc" = 0 ] && return 0
	[ "$IMS_LOGGED" = 0 ] || return 0
	IMS_LOGGED=1
	_ig=$(printf '%s' "$_ig" | tr '\n' ' ')
	if [ "$_ig_rc" = 0 ]; then
		log "Wi-Fi calling and video calling off again (set to 0: ${_ig% }); logged once per boot"
	else
		log "Wi-Fi calling or video calling could not be switched off (tried: ${_ig% }); logged once per boot"
	fi
}

SETTINGS_DONE=0
SETTINGS_AT=0
TOR_FAILS=0
DNS_FAILS=0
TOR_NEXT=0
DNS_NEXT=0
ASK_NEXT=0
WELCOME_NEXT=0
FW_NEXT=$(($(uptime_s) + 30))
while :; do
	NOW=$(uptime_s)
	shutdown_check

	# 8a. Who holds the service ports, at every turn (ports_check).
	ports_check
	ims_guard "$NOW"

	# 8b. The firewall, every 30 seconds (and at once when the ports are
	# free again). If it is no longer live, the property goes at once, then
	# the rule set is loaded again ('apply' arms first, so nothing leaves
	# meanwhile). If that fails, it stays armed and is tried again 30
	# seconds later. While a port is taken, only that it is still armed is
	# checked.
	if [ "$NOW" -ge "$FW_NEXT" ]; then
		FW_NEXT=$((NOW + 30))
		if [ -n "$P_PORTS" ]; then
			firewall_closed
		elif [ "$S_FW_STATE" = live ]; then
			_st=$(fw status 2>/dev/null)
			_rc=$?
			_live=$(printf '%s\n' "$_st" | sed -n 's/^hash=//p' | cut -c1-16)
			if [ "$_rc" -ne 0 ] || [ "$_live" != "$S_FW_HASH" ]; then
				prop_clear "$FW_PROP"
				log "firewall: no longer live (status $_rc); loading it again"
				firewall_up
			fi
		else
			firewall_up
		fi
	fi

	# 6. Settings, once the framework answers.
	if [ "$SETTINGS_DONE" = 0 ] && framework_ready; then
		apply_settings
		SETTINGS_DONE=1
		SETTINGS_AT=$NOW
	fi

	# 7. The Welcome screen, until Start.
	if [ "$SETTINGS_DONE" = 1 ] && [ "$S_STARTED" = 0 ]; then
		if [ "$NOW" -ge "$WELCOME_NEXT" ]; then
			if [ $((NOW - SETTINGS_AT)) -lt 180 ]; then
				WELCOME_NEXT=$((NOW + 2))
			else
				WELCOME_NEXT=$((NOW + 5))
			fi
			if session_read; then
				if [ "$SES_MAC" = keep ]; then
					settings_put non_persistent_mac_randomization_force_enabled 0
				fi
				session_network
			fi
		fi
	elif [ "$S_STARTED" = 1 ] && [ "$SES_NET" = pending ]; then
		session_network
	fi

	# 6 (continued). The cell radio's watch, and the radios if the firewall
	# is open: after Start has been read, so that a Phone-mode session's
	# switch-on follows it in the same turn. It ends when Android begins to
	# shut down (shutdown_check has stored what the next start needs). After
	# a look the module gives Welcome its word on the last calls (MOD11),
	# then, when it changed and every 5 minutes, its word on the cell radio
	# (WEL8), and, every 5 minutes and soon after the SIM or the installed
	# apps change, the apps with carrier privileges, which it tells Welcome
	# when they change (MOD10; nothing during a call or the 5 minutes
	# after). A turn in which it looked (two dumps, up to 8 s), read the
	# carrier list (one dump, up to 4 s) or told Welcome a word (up to 10 s
	# each) checks the ports again at once, so that none of it is added to
	# the next turn's wait (cell_tell tells only in a turn that looked).
	# Then the look (UI2; lib/antumbra.sh, "The look"): every 5 seconds the
	# user in the foreground, and Antumbra's Material You palette written
	# once for a user not yet handled; a turn that asked the settings
	# provider for it checks the ports again too. It changes nothing but
	# colours, and a failed write changes nothing at all. Then the launcher
	# (UI4; lib/antumbra.sh, "The launcher"): once per user in the
	# foreground, Lawnchair's first settings and the home app, only before
	# Lawnchair first starts for that user; a turn that did so checks the
	# ports again too.
	if [ "$SETTINGS_DONE" = 1 ] && [ "$SHUTDOWN_DONE" = 0 ]; then
		cell_step "$NOW"
		cell_tell "$NOW"
		cell_offer_tell "$NOW"
		priv_step "$NOW"
		look_step "$NOW"
		launcher_step "$NOW"
		{ [ "$CELL_LOOKED" = "$NOW" ] || [ "$CELL_OFFER_TOLD" = "$NOW" ] || [ "$PRIV_TURN" = "$NOW" ] || [ "$LOOK_TURN" = "$NOW" ] || [ "$LAUNCH_TURN" = "$NOW" ]; } && ports_check
	fi

	# 8c. The DNS filter, restarted after a pause that doubles from 2 to 64
	# seconds. DNS fails (closed) while it is down.
	if pid_alive "$PRIV/dnsfilter.pid" "$DNS_UID"; then
		S_DNS_RUNNING=1
		DNS_FAILS=0
	else
		S_DNS_RUNNING=0
		if [ "$NOW" -ge "$DNS_NEXT" ]; then
			[ "$DNS_FAILS" -lt 6 ] && DNS_FAILS=$((DNS_FAILS + 1))
			DNS_NEXT=$((NOW + (1 << DNS_FAILS)))
			log "dnsfilter: not running; restarting"
			start_dnsfilter
		fi
	fi

	# 8d. tor, restarted the same way. A new tor starts with the network
	# off, and the session's choice is applied to it again. Its progress is
	# asked at every turn while it connects, else every 30 seconds.
	_ask=
	if { [ "$S_TOR_NETWORK" = enabled ] && [ "${S_TOR_BOOTSTRAP:-0}" != 100 ]; } || [ "$NOW" -ge "$ASK_NEXT" ]; then
		_ask=ask
		ASK_NEXT=$((NOW + 30))
	fi
	if refresh_tor "$_ask"; then
		TOR_FAILS=0
	else
		S_TOR_NETWORK=disabled
		if [ "$NOW" -ge "$TOR_NEXT" ]; then
			[ "$TOR_FAILS" -lt 6 ] && TOR_FAILS=$((TOR_FAILS + 1))
			TOR_NEXT=$((NOW + (1 << TOR_FAILS)))
			log "tor: not running; restarting"
			start_tor
			[ "$S_STARTED" = 1 ] && [ "$SES_NET" != failed ] && SES_NET=pending
		fi
	fi

	# 8e. UI5: tor's built circuits for Welcome's Tor page, while tor is
	# connected and Welcome is the device owner: read at most every 30
	# seconds, told when they changed and every 2 minutes (lib/antumbra.sh,
	# "tor's circuits"); only to Welcome, never into status.json. A turn
	# that read them (up to 10 s, and 10 s more to tell) checks the ports
	# again at once.
	if [ "$SETTINGS_DONE" = 1 ] && [ "$SHUTDOWN_DONE" = 0 ]; then
		circ_step "$NOW"
		[ "$CIRC_TURN" != "$NOW" ] || ports_check
	fi

	# 8f. UI5 part 4 (lib/antumbra.sh, "LineageOS's lock-screen switches
	# and the auto reboot"): on LineageOS, USB data off while locked once
	# per boot and the scrambled PIN pad once per user in the foreground;
	# then, every 10 seconds, the lock state, and a restart once the phone
	# has stayed locked for the set time (18 hours; 0 in
	# /data/adb/antumbra-reboot: never), never during a call, callback
	# mode or the 5 minutes after a call. A turn that asked a system
	# service for either checks the ports again at once.
	if [ "$SETTINGS_DONE" = 1 ] && [ "$SHUTDOWN_DONE" = 0 ]; then
		lsw_step "$NOW"
		ar_step "$NOW"
		{ [ "$LSW_TURN" = "$NOW" ] || [ "$AR_TURN" = "$NOW" ]; } && ports_check
	fi

	# 8g. Time over Tor (MOD2; lib/antumbra.sh, "Time over Tor"): once tor
	# has reached 100% with its network on over the live firewall, once per
	# tor process, the Date headers of one HTTPS server per pool in
	# lib/time-sources.conf, fetched through Tor in the background as uid
	# 2952; the clock set through AlarmManager only when every pool
	# answered, the answers agree within 30 s, they are more than 60 s from
	# the clock and within the bounds of tor's consensus, and never during
	# a call, callback mode or the 5 minutes after a call. Automatic time
	# stays off. A turn that asked tor or Android checks the ports again.
	if [ "$SETTINGS_DONE" = 1 ] && [ "$SHUTDOWN_DONE" = 0 ]; then
		_tc_ready=0
		[ "$S_TOR_NETWORK" = enabled ] && [ "${S_TOR_BOOTSTRAP:-0}" = 100 ] && [ "$S_FW_STATE" = live ] && _tc_ready=1
		tc_step "$NOW" "$_tc_ready" "$(read_value "$PRIV/tor.pid")"
		[ "$TC_TURN" != "$NOW" ] || ports_check
	fi

	S_NOW_PROBLEM=$P_PORTS
	[ -z "$P_WELCOME" ] || S_NOW_PROBLEM=${S_NOW_PROBLEM:+$S_NOW_PROBLEM; }$P_WELCOME
	[ -z "$P_CELL" ] || S_NOW_PROBLEM=${S_NOW_PROBLEM:+$S_NOW_PROBLEM; }$P_CELL
	status_write
	if [ "$S_STARTED" = 0 ] || [ "$SES_NET" = pending ] || [ "$S_FW_STATE" != live ] ||
		[ "$S_TOR_RUNNING" = 0 ] || [ "$S_DNS_RUNNING" = 0 ] || [ -n "$P_PORTS" ] ||
		{ [ "$S_TOR_NETWORK" = enabled ] && [ "${S_TOR_BOOTSTRAP:-0}" != 100 ]; }; then
		nap 2
	else
		nap 5
	fi
done
