#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck source-path=SCRIPTDIR
#
# Antumbra CI: one rehearsal of the install script (REL5) on a freshly
# booted emulator, for .github/workflows/antumbra-rehearsal.yml. Runs
# inside reactivecircus/android-emulator-runner's script, after the boot.
#
#   rehearse-install.sh N
#
# 1. The emulator is up and its framework stays up (lib/common.sh:
#    wait_system_ready, framework_steady, as emulator-antumbra.sh does it).
# 2. release/install-phone.sh --emulator, with the files and the D9 mode
#    the workflow gives (ANTUMBRA_MODULE_ZIP, ANTUMBRA_WELCOME_APK,
#    ANTUMBRA_SUMS, ANTUMBRA_WELCOME_BUILD), its output kept in
#    logs/rehearsal-N-install.txt.
# 3. Checked independently of the script, as root: the firewall is live
#    and antumbra.fw.armed is the first 16 hex digits of its rule set's
#    hash (fw_live_matches), and Welcome is the device owner
#    ('dpm list-owners').
#
# Results: $ANTUMBRA_CI_OUT/rehearsal-N/checks.tsv; exit 0 only when all
# three passed.
set -uo pipefail

N=${1:?usage: rehearse-install.sh N}
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"

scenario_init "rehearsal-$N"
: "${ANTUMBRA_MODULE_ZIP:?}" "${ANTUMBRA_WELCOME_APK:?}" "${ANTUMBRA_SUMS:?}"
D9=${ANTUMBRA_WELCOME_BUILD:-testonly}

wait_system_ready 300 || abort system_ready "the system did not answer within 5 minutes of boot"
framework_steady || exit 1
check boot ok "rehearsal $N: a fresh emulator (-wipe-data), framework steady"

rc=0
bash "$ANDROID_DIR/release/install-phone.sh" --emulator --serial "$ANTUMBRA_SERIAL" \
	--welcome-build "$D9" --module "$ANTUMBRA_MODULE_ZIP" --welcome "$ANTUMBRA_WELCOME_APK" \
	--sums "$ANTUMBRA_SUMS" >"$LOGS/$SCEN-install.txt" 2>&1 || rc=$?
cat "$LOGS/$SCEN-install.txt"
if [ "$rc" = 0 ]; then
	check install_script ok "install-phone.sh --emulator --welcome-build $D9: every step passed"
else
	check install_script fail "install-phone.sh exited $rc ($(grep -m 1 'FAILED' "$LOGS/$SCEN-install.txt"))"
fi

# Independent checks, as root (build-module.sh switched adb to root; the
# testOnly build's test hook keeps adb).
timeout 60 adb -s "$ANTUMBRA_SERIAL" root >/dev/null 2>&1
wait_device 60
if fw_live_matches; then
	check firewall_armed ok "$FW_DETAIL"
else
	check firewall_armed fail "$FW_DETAIL"
fi
owners=$(ash 'dpm list-owners')
if printf '%s\n' "$owners" | grep -q "admin=$PKG/.AdminReceiver,DeviceOwner"; then
	check device_owner ok "$(printf '%s' "$owners" | tr '\n' ' ')"
else
	check device_owner fail "$(printf '%s' "$owners" | tr '\n' ' ')"
fi
collect_logcat

printf '%s\n' "$FAILED" >"$SDIR/result"
say "rehearsal $N: $([ "$FAILED" = 0 ] && echo passed || echo FAILED)"
exit "$FAILED"
