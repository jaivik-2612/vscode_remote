#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The Antumbra test bench (TB1): the phone's side. Runs inside
# reactivecircus/android-emulator-runner (antumbra-testbench.yml), after the
# emulator has booted with its window on the virtual display that
# testbench.sh serves.
#
# module=yes: the phone set up exactly as the CI's ANTUMBRA scenario and
# Antumbra Live set it up, with ci/lib/common.sh's own steps: adb root
# (session_root); airplane mode while the module goes in (quiet_network);
# the module zip installed with build-module.sh --emulator --zip, the
# framework restarted and the firewall live (install_module); the network
# back on with mobile data off (network_on); Welcome installed with the
# debug build's test hook debug.antumbra.keep_adb, made device owner and
# home app (install_welcome). Then the phone is the owner's: nothing is
# pressed on it. When Welcome's provider says a session has started with
# the network, the emulator's Wi-Fi is joined as the CI joins it
# (wifi_join), since the virtual phone has no SIM and Wi-Fi has no saved
# network. A restart of the phone ends the session: the emulator has no
# Magisk, so the module would not come back and the phone would run as
# plain Android.
#
# module=no: plain Android, as the image boots it.
#
# The session ends TB_MINUTES after the phone is ready, or earlier when the
# step's own time limit (TB_PHONE_TIMEOUT minutes from the start of this
# script) would otherwise cut it, or when the phone stops answering for 2
# minutes. The emulator runner then shuts the emulator down.
#
# Environment:
#   TB_MODULE               yes or no
#   TB_MINUTES              the session's minutes once the phone is ready
#   TB_PHONE_TIMEOUT        the step's timeout-minutes
#   ANTUMBRA_CI_OUT         a private directory for common.sh's logs (never
#                           uploaded: the bench keeps no artifact)
#   ANTUMBRA_MODULE_ZIP     the module zip (module=yes)
#   ANTUMBRA_WELCOME_APK    Welcome's APK (module=yes)
#   ANTUMBRA_SERIAL         default emulator-5554
set -uo pipefail

T0=$(date +%s)
# shellcheck source=../ci/lib/common.sh
. "$(dirname "$0")/../ci/lib/common.sh"

MODULE=${TB_MODULE:-yes}
MINUTES=${TB_MINUTES:-60}
PHONE_TIMEOUT=${TB_PHONE_TIMEOUT:-$((MINUTES + 35))}
ZIP=${ANTUMBRA_MODULE_ZIP:-}
# shellcheck disable=SC2034 # read by common.sh's install_module
TREE=
APK=${ANTUMBRA_WELCOME_APK:-}
READY_AT=
END_REASON=

# note LINE: a line in the job summary (public: times and reasons only).
note() {
	if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then printf '%s\n' "$1" >>"$GITHUB_STEP_SUMMARY"; fi
	say "$1"
}

hm() { date -u -d "@$1" '+%H:%M UTC'; }

on_exit() {
	local rc=$?
	trap - EXIT INT TERM
	if [ -z "$READY_AT" ]; then
		note "**The phone did not get ready** (exit $rc): see the step's log, 'check ... fail'."
	else
		note "The session ended at $(hm "$(date +%s)"): ${END_REASON:-stopped}."
	fi
	exit "$rc"
}

boot_id() {
	ASH_TIMEOUT=20 ash 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null | head -n 1
}

# provider_started: "1 MODE" when Welcome's provider says a session has
# started (MODE: tor_mode), else "0 -".
provider_started() {
	local row mode
	row=$(ASH_TIMEOUT=20 ash "content query --uri $URI --projection started:tor_mode" 2>/dev/null)
	case $row in
	*started=1*)
		mode=$(printf '%s' "$row" | sed -n 's/.*tor_mode=\([a-z]*\).*/\1/p')
		echo "1 ${mode:-?}"
		;;
	*) echo "0 -" ;;
	esac
}

hold() {
	local end=$1 now next_health=0 gone=0 id boot started=0 st mode
	boot=$(boot_id)
	while :; do
		now=$(date +%s)
		if [ "$now" -ge "$end" ]; then
			END_REASON="its time was up"
			return 0
		fi
		if [ "$now" -ge "$next_health" ]; then
			next_health=$((now + 15))
			if [ "$(timeout 20 adb -s "$ANTUMBRA_SERIAL" get-state 2>/dev/null)" = device ]; then
				gone=0
				id=$(boot_id)
				if [ -n "$id" ] && [ -n "$boot" ] && [ "$id" != "$boot" ]; then
					if [ "$MODULE" = yes ]; then
						END_REASON="the phone restarted; without Magisk the emulator does not start the module again, so the bench ended rather than run plain Android"
						return 0
					fi
					boot=$id
					say "the phone restarted"
				fi
			else
				gone=$((gone + 1))
				if [ "$gone" -ge 8 ]; then
					END_REASON="the phone stopped answering"
					return 0
				fi
			fi
		fi
		if [ "$MODULE" = yes ] && [ "$gone" = 0 ]; then
			read -r st mode < <(provider_started)
			if [ "$st" = 1 ] && [ "$started" = 0 ]; then
				event bench_started "tor_mode=$mode"
				case $mode in
				direct | bridges) wifi_join ;;
				*) say "a session without the network: Wi-Fi stays off" ;;
				esac
			elif [ "$st" = 0 ] && [ "$started" = 1 ]; then
				event bench_session_ended
			fi
			started=$st
		fi
		sleep 10
	done
}

scenario_init bench
trap on_exit EXIT
trap 'END_REASON="the run was cancelled"; exit 130' INT TERM

case $MODULE in yes | no) ;; *) abort inputs "TB_MODULE must be yes or no" ;; esac
case $MINUTES$PHONE_TIMEOUT in *[!0-9]*) abort inputs "TB_MINUTES and TB_PHONE_TIMEOUT must be numbers" ;; esac

if [ "$MODULE" = yes ]; then
	if [ -z "$ZIP" ] || [ ! -f "$ZIP" ]; then abort inputs "no module zip (ANTUMBRA_MODULE_ZIP)"; fi
	if [ -z "$APK" ] || [ ! -f "$APK" ]; then abort inputs "no Welcome APK (ANTUMBRA_WELCOME_APK)"; fi
	session_root
	ash 'svc power stayon true; settings put system screen_off_timeout 1800000' >/dev/null 2>&1
	# shellcheck disable=SC2034 # read by common.sh's wifi_join
	WLAN_MAC_BEFORE=$(ash 'cat /sys/class/net/wlan0/address' 2>/dev/null)
	quiet_network
	install_module
	network_on
	install_welcome
else
	wait_system_ready 300 || abort system_ready "the system did not answer within 5 minutes of boot"
	ash 'svc power stayon true; settings put system screen_off_timeout 1800000' >/dev/null 2>&1
fi
# Keys typed in the browser reach Android through the emulator's hardware
# keyboard (the job's enable-hw-keyboard); Android's own keyboard should
# still come up on a text field, as in Antumbra Live.
ash 'settings put secure show_ime_with_hard_keyboard 1' >/dev/null 2>&1
wake_screen

READY_AT=$(date +%s)
END_AT=$((READY_AT + MINUTES * 60))
LIMIT=$((T0 + (PHONE_TIMEOUT - 3) * 60))
if [ "$END_AT" -gt "$LIMIT" ]; then END_AT=$LIMIT; fi
event bench_ready
note "The phone was ready at $(hm "$READY_AT") (module: $MODULE); the session ends at $(hm "$END_AT")."
hold "$END_AT"
