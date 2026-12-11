#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Antumbra: install the module and Welcome from the computer, once
# LineageOS and Magisk are on the phone (install.md, sections 7 and 8;
# queue item REL5). Runs on Linux, macOS (its bash 3.2 too) and Windows
# (Git Bash or WSL), with Android's platform-tools.
#
# Usage:
#   install-phone.sh --module antumbra-module-<version>.zip --welcome WELCOME.apk [options]
#
# Files and their checks (before anything reaches the phone):
#   --module ZIP            the module zip
#   --welcome APK           Welcome's APK, the build decision D9 chose
#   --sums FILE             a SHA256SUMS list (sha256sum format: the stage's
#                           files/SHA256SUMS, a preview's or a release's);
#                           may be given more than once
#   --stage-md FILE         STAGE.md of a stage run (REL6)
#                           Every file must be listed in at least one list
#                           and every list that names it must give its
#                           SHA-256. With neither option, SHA256SUMS next
#                           to each file is used. A list with SHA256SUMS.sig
#                           next to it is checked against the committed
#                           module key (keys/public/module-ed25519.pub.pem,
#                           OpenSSL 3); once that key is committed, a list
#                           without a signature is refused.
#   --allow-unsigned        accept unsigned lists although the module key
#                           is committed (a preview of a later build)
#
# The phone:
#   --welcome-build release|testonly
#                           decision D9 for this run (default: WELCOME_BUILD
#                           below)
#   --serial SERIAL         the adb device (default: the only one attached)
#   --only module|welcome   one part only (after a stop, to go on)
#   --emulator              the CI emulator (Google's image, no Magisk):
#                           the module goes in as CI installs it
#                           (../module/build-module.sh --emulator --zip)
#   --adb PATH              adb (default: $ADB, else adb on PATH)
#   --dry-run               check the files, then print every step, its
#                           command and its expected result; adb is not run
#   -h, --help
#
# Each step prints what it runs and what it expects, then the result. The
# first step that fails stops the script (exit 1) and says what was done
# so far; a wrong option exits 2.
#
# What it never does: unlock, lock or touch the bootloader, flash anything,
# use fastboot, send anything over the network, or change an emergency
# setting. Its only changes on the phone: the module zip copied to
# /data/local/tmp (deleted after), Magisk's module installer run as root
# (Magisk asks on the phone), one restart, Welcome installed, the test
# hook debug.antumbra.keep_adb set (1 for testonly, 0 for release), and
# 'dpm set-device-owner'.
set -u
export LC_ALL=C
# Git Bash: never turn /data/... into a Windows path.
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

# ======================================================================
# DECISION D9 (decided 2026-12-09: testonly; queue.md, "Gates and
# decisions"): which Welcome build the phone gets. Change this line, or use
# --welcome-build for one run.
#   testonly  the owner's choice, the default. Removable over adb;
#             installed with 'adb install -t' and the test hook
#             debug.antumbra.keep_adb=1, which keeps USB debugging on for
#             section 9's consensus copy, until it is switched off.
#   release   removed only by a factory reset, updated only with the same
#             key; USB debugging goes off for good when Welcome becomes the
#             device owner.
WELCOME_BUILD=testonly
# ======================================================================

HERE=$(cd "$(dirname "$0")" && pwd)
PKG=org.antumbra.welcome
ADMIN=$PKG/.AdminReceiver
DEVICE_ZIP=/data/local/tmp/antumbra-module.zip
MAGISK_VER=31.0
MAGISK_VER_CODE=31000
PUBKEY=${ANTUMBRA_PUBLIC_KEYS:-$HERE/keys/public}/module-ed25519.pub.pem
BUILD_MODULE=${ANTUMBRA_BUILD_MODULE:-$HERE/../module/build-module.sh}
OPENSSL=${OPENSSL:-openssl}
# Seconds between polls (the tests set 0).
POLL=${ANTUMBRA_POLL_SECONDS:-3}

usage() { sed -n '3,/^set -u/{/^set -u/d;s/^# \{0,1\}//;p;}' "$0"; }
die_usage() {
	printf 'install-phone: %s (see --help)\n' "$1" >&2
	exit 2
}

MODULE='' WELCOME='' SUMS='' STAGE_MD='' ALLOW_UNSIGNED=0 SERIAL='' ONLY=all EMULATOR=0 DRY=0
ADB=${ADB:-adb}
while [ $# -gt 0 ]; do
	case $1 in
	--module) MODULE=${2:-}; shift 2 || die_usage "--module needs a file" ;;
	--welcome) WELCOME=${2:-}; shift 2 || die_usage "--welcome needs a file" ;;
	--sums)
		[ -n "${2:-}" ] || die_usage "--sums needs a file"
		SUMS="$SUMS$2
"
		shift 2
		;;
	--stage-md) STAGE_MD=${2:-}; shift 2 || die_usage "--stage-md needs a file" ;;
	--allow-unsigned) ALLOW_UNSIGNED=1; shift ;;
	--welcome-build) WELCOME_BUILD=${2:-}; shift 2 || die_usage "--welcome-build needs release or testonly" ;;
	--serial) SERIAL=${2:-}; shift 2 || die_usage "--serial needs a serial" ;;
	--only) ONLY=${2:-}; shift 2 || die_usage "--only needs module or welcome" ;;
	--emulator) EMULATOR=1; shift ;;
	--adb) ADB=${2:-}; shift 2 || die_usage "--adb needs a path" ;;
	--dry-run) DRY=1; shift ;;
	-h | --help) usage; exit 0 ;;
	*) die_usage "unknown argument: $1" ;;
	esac
done
case $WELCOME_BUILD in
release | testonly) ;;
*) die_usage "--welcome-build must be release or testonly, not '$WELCOME_BUILD'" ;;
esac
case $ONLY in
all | module | welcome) ;;
*) die_usage "--only must be module or welcome" ;;
esac
DO_MODULE=0 DO_WELCOME=0
[ "$ONLY" = welcome ] || DO_MODULE=1
[ "$ONLY" = module ] || DO_WELCOME=1
[ "$DO_MODULE" = 0 ] || [ -n "$MODULE" ] || die_usage "--module is required"
[ "$DO_WELCOME" = 0 ] || [ -n "$WELCOME" ] || die_usage "--welcome is required"
[ -n "$STAGE_MD" ] && [ ! -f "$STAGE_MD" ] && die_usage "no STAGE.md at $STAGE_MD"

# --- Output ---------------------------------------------------------------------

N=0
DONE_SO_FAR='nothing on the phone'
step() {
	N=$((N + 1))
	printf '\n[%d] %s\n' "$N" "$1"
}
runs() { printf '    run:      %s\n' "$*"; }
# expect LINE...: one expected line each.
expect() {
	printf '    expected: %s\n' "$1"
	shift
	while [ $# -gt 0 ]; do
		printf '              %s\n' "$1"
		shift
	done
}
ok() { printf '    result:   ok%s\n' "${1:+, $1}"; }
note() { printf '    note:     %s\n' "$1"; }
# fail MESSAGE: stop here.
fail() {
	printf '    result:   FAILED: %s\n' "$1"
	printf '\ninstall-phone: stopped at step %d. Done so far: %s.\n' "$N" "$DONE_SO_FAR"
	printf 'install-phone: install.md, section 7 or 8, says what to do next; do not go on by hand past a failed check.\n'
	exit 1
}
# dry: in a dry run, say the step is not run and return 0 (the caller skips it).
dry() {
	if [ "$DRY" = 1 ]; then
		printf '    result:   (dry run: not run)\n'
		return 0
	fi
	return 1
}
# indent TEXT: the device's answer, indented, at most 40 lines.
indent() { printf '%s\n' "$1" | sed -n '1,40s/^/      | /p'; }

# --- Files ------------------------------------------------------------------------

sha256_of() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | awk '{print $1}'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$1" | awk '{print $1}'
	else
		"$OPENSSL" dgst -sha256 -r "$1" | awk '{print $1}'
	fi
}

# The lists to read, one per line: given ones, or SHA256SUMS next to each file.
lists() {
	if [ -n "$SUMS" ] || [ -n "$STAGE_MD" ]; then
		printf '%s' "$SUMS"
	else
		for f in "$MODULE" "$WELCOME"; do
			[ -n "$f" ] && [ -f "$(dirname "$f")/SHA256SUMS" ] && printf '%s\n' "$(dirname "$f")/SHA256SUMS"
		done | sort -u
	fi
}

# hashes_for NAME: "LIST<TAB>HASH" for every list that names NAME.
hashes_for() {
	local name=$1 l h
	while IFS= read -r l; do
		[ -n "$l" ] || continue
		h=$(tr -d '\r' <"$l" | awk -v n="$name" '{f=$2; sub(/^\*/, "", f); sub(/^.*\//, "", f)} f == n {print $1}')
		for x in $h; do printf '%s\t%s\n' "$l" "$x"; done
	done <<EOF
$(lists)
EOF
	if [ -n "$STAGE_MD" ]; then
		# A STAGE.md row: | `NAME` (platform) | version | source | size | `SHA-256` ... |
		# shellcheck disable=SC2016 # the backticks are Markdown's
		tr -d '\r' <"$STAGE_MD" | grep -F "| \`$name\`" |
			sed -n 's/^.*`\([0-9a-f]\{64\}\)`.*$/\1/p' | while IFS= read -r h; do
			printf '%s\t%s\n' "$STAGE_MD" "$h"
		done
	fi
}

check_lists_signed() {
	local l sig any=0 have_key=0
	[ -f "$PUBKEY" ] && have_key=1
	while IFS= read -r l; do
		[ -n "$l" ] || continue
		any=1
		[ -f "$l" ] || fail "no list at $l"
		sig=$(dirname "$l")/SHA256SUMS.sig
		[ "$(basename "$l")" = SHA256SUMS ] || sig=$l.sig
		if [ -f "$sig" ]; then
			[ "$have_key" = 1 ] || fail "$l is signed ($sig) but the module key is not in this checkout ($PUBKEY): update the checkout to the release's commit"
			"$OPENSSL" pkeyutl -verify -pubin -inkey "$PUBKEY" -rawin -in "$l" -sigfile "$sig" >/dev/null 2>&1 ||
				fail "$sig is not a valid signature of $l by the module key (OpenSSL 3 is needed; on macOS set OPENSSL to Homebrew's openssl@3)"
			note "$l: signature checked with $PUBKEY"
		elif [ "$have_key" = 1 ] && [ "$ALLOW_UNSIGNED" = 0 ]; then
			fail "$l has no signature ($sig) although the module key is committed: refusing an unsigned list (--allow-unsigned accepts it)"
		elif [ "$have_key" = 1 ]; then
			note "$l: unsigned, accepted with --allow-unsigned"
		else
			note "$l: unsigned (the project's keys do not exist yet, REL3): an unsigned preview"
		fi
	done <<EOF
$(lists)
EOF
	if [ -n "$STAGE_MD" ]; then
		any=1
		note "$STAGE_MD: a stage table (not signed; it is as trustworthy as the run it came from)"
	fi
	[ "$any" = 1 ] || fail "no SHA256SUMS or STAGE.md to check the files against (--sums, --stage-md, or SHA256SUMS next to the files)"
}

check_file() { # FILE
	local f=$1 name want got lines bad=''
	[ -f "$f" ] || fail "no file at $f"
	name=$(basename "$f")
	got=$(sha256_of "$f")
	lines=$(hashes_for "$name")
	[ -n "$lines" ] || fail "$name is in none of the lists: refusing a file that cannot be checked"
	while IFS="$(printf '\t')" read -r l want; do
		[ "$want" = "$got" ] || bad="$bad $l"
	done <<EOF
$lines
EOF
	[ -z "$bad" ] || fail "$name: SHA-256 $got differs from$bad: download it again"
	ok "$name $got ($(printf '%s\n' "$lines" | wc -l | tr -d ' ') list(s))"
}

# --- adb --------------------------------------------------------------------------------

adbs() { "$ADB" -s "$SERIAL" "$@"; }
# sh_ ARGS: 'adb shell ARGS', carriage returns stripped; sets RC.
RC=0
sh_() {
	local o
	o=$(adbs shell "$@" 2>&1)
	RC=$?
	printf '%s' "$o" | tr -d '\r'
}
prop() { adbs shell getprop "$1" 2>/dev/null | tr -d '\r'; }
state() { "$ADB" -s "$SERIAL" get-state 2>/dev/null | tr -d '\r'; }

user0_unlocked() {
	adbs shell am get-started-user-state 0 2>/dev/null | grep -q RUNNING_UNLOCKED ||
		adbs shell dumpsys user 2>/dev/null | grep -q 'State: RUNNING_UNLOCKED'
}

# wait_ready SECONDS: adb answers, Android has booted and user 0 is unlocked.
wait_ready() {
	local i=0 n=$(($1 / 3))
	while [ "$i" -lt "$n" ]; do
		if [ "$(state)" = device ] && [ "$(prop sys.boot_completed)" = 1 ] && user0_unlocked; then
			return 0
		fi
		sleep "$POLL"
		i=$((i + 1))
	done
	return 1
}

# wait_gone SECONDS: adb no longer sees the device.
wait_gone() {
	local i=0 n=$(($1 / 3))
	while [ "$i" -lt "$n" ]; do
		[ "$(state)" = device ] || return 0
		sleep "$POLL"
		i=$((i + 1))
	done
	return 1
}

is_emulator() {
	[ "$(prop ro.boot.qemu)" = 1 ] || [ "$(prop ro.kernel.qemu)" = 1 ] || [ "$(prop ro.hardware)" = ranchu ]
}

# --- The steps ------------------------------------------------------------------------------

if [ "$EMULATOR" = 1 ]; then WHERE='the CI emulator'; else WHERE='the phone (OnePlus 7T Pro, hotdog)'; fi
printf 'Antumbra install: the module and Welcome on %s\n' "$WHERE"
printf 'Welcome build (decision D9): %s%s\n' "$WELCOME_BUILD" \
	"$([ "$WELCOME_BUILD" = release ] && echo ' (removed only by a factory reset)' || echo ' (the D9 default: removable; adb kept on by the test hook)')"
printf 'Parts: %s%s\n' "$ONLY" "$([ "$DRY" = 1 ] && echo '; DRY RUN: nothing is run on the phone')"

step "The lists of checksums, and their signatures"
runs "$OPENSSL pkeyutl -verify -pubin -inkey $PUBKEY -rawin -in SHA256SUMS -sigfile SHA256SUMS.sig   (when signed)"
expect "Signature Verified Successfully (signed); before REL3's keys: an unsigned preview"
check_lists_signed
ok

if [ "$DO_MODULE" = 1 ]; then
	step "The module zip against the lists"
	runs "sha256sum $(basename "$MODULE")"
	expect "the SHA-256 every list gives for $(basename "$MODULE")"
	check_file "$MODULE"
fi
if [ "$DO_WELCOME" = 1 ]; then
	step "Welcome's APK against the lists"
	runs "sha256sum $(basename "$WELCOME")"
	expect "the SHA-256 every list gives for $(basename "$WELCOME")"
	check_file "$WELCOME"
fi

step "adb on the computer"
runs "$ADB version"
expect "Android Debug Bridge version 1.0.41 (platform-tools r37.0.3 or newer)"
if [ "$DRY" = 1 ]; then
	printf '    result:   (dry run: not run)\n'
else
	v=$("$ADB" version 2>/dev/null | tr -d '\r' | head -n 2) || fail "adb not found: install Google's platform-tools (install.md, Requirements) or give --adb"
	[ -n "$v" ] || fail "adb not found: install Google's platform-tools (install.md, Requirements) or give --adb"
	ok "$(printf '%s' "$v" | tr '\n' ' ')"
fi

step "The device answers adb"
runs "$ADB devices"
expect "List of devices attached" "<serial>	device      (one device; 'unauthorized': accept the prompt on the phone; 'offline': reconnect)"
if ! dry; then
	list=$("$ADB" devices 2>&1 | tr -d '\r')
	devs=$(printf '%s\n' "$list" | awk -F'\t' 'NR > 1 && NF >= 2 {print $1 "\t" $2}')
	if [ -n "$SERIAL" ]; then
		st=$(printf '%s\n' "$devs" | awk -F'\t' -v s="$SERIAL" '$1 == s {print $2}')
		[ -n "$st" ] || fail "no device $SERIAL in 'adb devices'"
	else
		n=$(printf '%s\n' "$devs" | grep -c .)
		[ "$n" -ge 1 ] || fail "no device attached (check the cable, USB debugging, and on Windows the driver)"
		[ "$n" -eq 1 ] || fail "$n devices attached: give --serial"
		SERIAL=$(printf '%s\n' "$devs" | cut -f 1)
		st=$(printf '%s\n' "$devs" | cut -f 2)
	fi
	case $st in
	device) ok "$SERIAL" ;;
	unauthorized) fail "$SERIAL is unauthorized: unlock the phone and accept 'Allow USB debugging?'" ;;
	*) fail "$SERIAL is '$st', not 'device'" ;;
	esac
fi
[ -n "$SERIAL" ] || SERIAL='<serial>'

step "Which device it is"
if [ "$EMULATOR" = 1 ]; then
	runs "adb -s $SERIAL shell getprop ro.boot.qemu; getprop ro.build.version.sdk"
	expect "1 (the emulator)" "36 or 37 (Android 16 or 17)"
else
	runs "adb -s $SERIAL shell getprop ro.lineage.device; getprop ro.lineage.version; getprop ro.build.version.sdk; getprop ro.product.cpu.abi"
	expect "hotdog" "24.0-<date>-<type>-hotdog" "37 (Android 17; 36 is accepted too)" "arm64-v8a"
fi
if ! dry; then
	sdk=$(prop ro.build.version.sdk)
	if [ "$EMULATOR" = 1 ]; then
		is_emulator || fail "--emulator was given but this is not an emulator ($(prop ro.product.model))"
		dev="emulator, $(prop ro.product.model)"
	else
		is_emulator && fail "this is an emulator: use --emulator"
		d=$(prop ro.lineage.device)
		[ "$d" = hotdog ] || fail "ro.lineage.device is '${d:-unset}', not hotdog: this script is for the OnePlus 7T Pro with official LineageOS only"
		abi=$(prop ro.product.cpu.abi)
		[ "$abi" = arm64-v8a ] || fail "ro.product.cpu.abi is '$abi', not arm64-v8a"
		dev="hotdog, LineageOS $(prop ro.lineage.version)"
	fi
	case $sdk in
	36 | 37) ok "$dev, API $sdk" ;;
	*) fail "API '${sdk:-unset}': the module accepts Android 16 or 17 (API 36 or 37) only" ;;
	esac
fi

if [ "$EMULATOR" = 0 ]; then
	step "Magisk v$MAGISK_VER"
	runs "adb -s $SERIAL shell magisk -V; magisk -v"
	expect "$MAGISK_VER_CODE" "$MAGISK_VER:MAGISK:R"
	if ! dry; then
		code=$(sh_ magisk -V)
		case $code in
		"$MAGISK_VER_CODE") ;;
		*[!0-9]* | '') fail "Magisk does not answer ('$(printf '%s' "$code" | head -n 1)'): install Magisk v$MAGISK_VER first (section 6), and open its app once" ;;
		*) fail "Magisk's version code is $code, not $MAGISK_VER_CODE: Antumbra is checked with Magisk v$MAGISK_VER only (section 6)" ;;
		esac
		ver=$(sh_ magisk -v)
		[ "$ver" = "$MAGISK_VER:MAGISK:R" ] || fail "magisk -v says '$ver', not $MAGISK_VER:MAGISK:R"
		ok "$ver ($code)"
	fi

	step "No SIM card"
	runs "adb -s $SERIAL shell getprop gsm.sim.state"
	expect "ABSENT (one word per slot, such as ABSENT,ABSENT; NOT_READY or UNKNOWN also pass)"
	if ! dry; then
		sim=$(prop gsm.sim.state)
		for s in $(printf '%s' "$sim" | tr ',' ' '); do
			case $s in
			ABSENT | NOT_READY | UNKNOWN) ;;
			*) fail "gsm.sim.state is '$sim': power off and take the SIM card out (install.md, Requirements)" ;;
			esac
		done
		ok "${sim:-empty}"
	fi
fi

if [ "$DO_WELCOME" = 1 ]; then
	step "Ready for a device owner: Welcome not installed, no owner, no account"
	runs "adb -s $SERIAL shell pm path $PKG; dpm list-owners; dumpsys account"
	expect "(nothing)" "no owners   (Android 17: nothing)" "Accounts: 0"
	if ! dry; then
		p=$(sh_ pm path "$PKG")
		[ -z "$p" ] || fail "Welcome is installed already ($p): this script installs it once, on a phone without it"
		# Android 16 prints 'no owners'; Android 17 prints nothing when there is no owner.
		o=$(sh_ dpm list-owners)
		case $o in
		"" | "no owners") ;;
		*admin=*) fail "the phone has an owner already: $(printf '%s' "$o" | tr '\n' ' ')" ;;
		*) fail "'dpm list-owners' answered something unexpected: $(printf '%s' "$o" | tr '\n' ' ')" ;;
		esac
		a=$(sh_ dumpsys account | grep 'Accounts: ')
		[ -n "$a" ] || fail "'dumpsys account' lists no 'Accounts:' line"
		if printf '%s\n' "$a" | grep -v 'Accounts: 0$' | grep -q .; then
			fail "the phone has an account ($(printf '%s' "$a" | tr '\n' ' ')): remove it, Settings, Passwords & accounts (dpm refuses otherwise)"
		fi
		ok
	fi
fi

# --- 7. The module ----------------------------------------------------------------------------

armed_check() {
	runs "adb -s $SERIAL shell getprop antumbra.fw.armed"
	expect "16 hex digits (the live firewall's rules); empty: not armed"
	if ! dry; then
		armed=$(prop antumbra.fw.armed)
		printf '%s' "$armed" | grep -Eq '^[0-9a-f]{16}$' ||
			fail "antumbra.fw.armed is '${armed:-empty}': the firewall is not live. Stop, and collect the module's log before any restart (install.md, section 7)"
		ok "$armed"
	fi
}

if [ "$DO_MODULE" = 1 ] && [ "$EMULATOR" = 1 ]; then
	step "The module, installed as CI installs it on the emulator"
	runs "sh $BUILD_MODULE --emulator --zip $(basename "$MODULE") --serial $SERIAL"
	expect "[build-module] emulator: antumbra.fw.armed=<16 hex digits>"
	if ! dry; then
		o=$(sh "$BUILD_MODULE" --emulator --zip "$MODULE" --serial "$SERIAL" 2>&1)
		rc=$?
		indent "$(printf '%s\n' "$o" | grep '^\[build-module\]')"
		[ "$rc" = 0 ] || fail "build-module.sh --emulator exited $rc"
		DONE_SO_FAR='the module installed on the emulator'
		ok
		wait_ready 300 || fail "Android did not come back within 5 minutes after the module"
	fi
	step "The firewall is armed"
	armed_check
elif [ "$DO_MODULE" = 1 ]; then
	step "Copy the module zip to the phone"
	runs "adb -s $SERIAL push $(basename "$MODULE") $DEVICE_ZIP"
	expect "$(basename "$MODULE"): 1 file pushed, 0 skipped. <rate> MB/s (<bytes> bytes in <time>s)"
	if ! dry; then
		o=$(adbs push "$MODULE" "$DEVICE_ZIP" 2>&1)
		rc=$?
		o=$(printf '%s' "$o" | tr -d '\r')
		indent "$o"
		if [ "$rc" != 0 ] || ! printf '%s' "$o" | grep -q '1 file pushed'; then fail "adb push failed"; fi
		ok
	fi

	step "Install the module with Magisk (Magisk asks on the phone: grant the shell root)"
	runs "adb -s $SERIAL shell \"su -c 'magisk --install-module $DEVICE_ZIP'\""
	expect "*************" " Antumbra " " by Antumbra " "*************" "*******************" " Powered by Magisk " "*******************" \
		"- Extracting module files" "- Antumbra <version>" "- Device: OnePlus 7T Pro (hotdog)" "- LineageOS 24.0-<date>-<type>-hotdog" \
		"- Files checked against SHA256SUMS" "... (the module's own lines)" "- Done"
	if ! dry; then
		o=$(sh_ "su -c 'if [ -e /data/adb/antumbra-force ]; then echo \"! /data/adb/antumbra-force exists: it would let the module install anywhere. Remove it first.\"; exit 3; fi; magisk --install-module $DEVICE_ZIP'")
		rc=$RC
		indent "$o"
		sh_ rm -f "$DEVICE_ZIP" >/dev/null
		if [ "$rc" != 0 ] || ! printf '%s\n' "$o" | grep -qx -- '- Done'; then
			fail "Magisk's installer did not finish (exit $rc). A refusal of root, 'Run this command with root' or 'Incomplete Magisk install': section 6; a line starting with '!': the module refused this phone or this zip"
		fi
		DONE_SO_FAR='the module installed (active from the next start)'
		ok
	fi

	step "Restart, so that Magisk starts the module"
	runs "adb -s $SERIAL reboot"
	expect "(no output); the phone restarts and adb answers again within 10 minutes"
	if ! dry; then
		adbs reboot >/dev/null 2>&1 || fail "adb reboot failed"
		wait_gone 120 || fail "the phone did not restart"
		wait_ready 600 || fail "the phone did not come back within 10 minutes (sys.boot_completed, user 0 unlocked): install.md, If something goes wrong"
		DONE_SO_FAR='the module installed and the phone restarted'
		ok
	fi

	step "The firewall is armed"
	armed_check
elif [ "$DO_WELCOME" = 1 ]; then
	step "The firewall is armed (the module is in from an earlier run)"
	armed_check
fi

# --- 8. Welcome as device owner ---------------------------------------------------------------

if [ "$DO_WELCOME" = 1 ]; then
	if [ "$WELCOME_BUILD" = testonly ]; then flag='-t '; else flag=''; fi
	step "Install Welcome ($WELCOME_BUILD build)"
	runs "adb -s $SERIAL install $flag$(basename "$WELCOME")"
	expect "Performing Streamed Install" "Success"
	if ! dry; then
		if [ "$WELCOME_BUILD" = testonly ]; then
			o=$(adbs install -t "$WELCOME" 2>&1 | tr -d '\r')
		else
			o=$(adbs install "$WELCOME" 2>&1 | tr -d '\r')
		fi
		indent "$o"
		printf '%s\n' "$o" | grep -qx Success ||
			fail "adb install failed. INSTALL_FAILED_TEST_ONLY: a testOnly build with --welcome-build release; INSTALL_PARSE_FAILED_NO_CERTIFICATES: an unsigned APK (an unsigned preview cannot be installed)"
		DONE_SO_FAR="$DONE_SO_FAR; Welcome installed, not yet the device owner"
		ok
	fi

	step "The APK is the build D9 chose"
	runs "adb -s $SERIAL shell dumpsys package $PKG   (its flags=[...] line)"
	if [ "$WELCOME_BUILD" = testonly ]; then
		expect "flags=[ ... TEST_ONLY ... ]"
	else
		expect "flags=[ ... ] without DEBUGGABLE and without TEST_ONLY"
	fi
	if ! dry; then
		flags=$(sh_ dumpsys package "$PKG" | grep -m 1 '^ *flags=\[')
		[ -n "$flags" ] || fail "dumpsys package shows no flags for $PKG"
		case "$WELCOME_BUILD:$flags" in
		testonly:*TEST_ONLY*) ok "$(printf '%s' "$flags" | sed 's/^ *//')" ;;
		release:*DEBUGGABLE* | release:*TEST_ONLY*)
			sh_ pm uninstall "$PKG" >/dev/null
			fail "this APK is a debug or testOnly build, not a release build: uninstalled again. Use the release APK, or --welcome-build testonly if D9 chose that"
			;;
		release:*) ok "$(printf '%s' "$flags" | sed 's/^ *//')" ;;
		*)
			sh_ pm uninstall "$PKG" >/dev/null
			fail "this APK is not a testOnly build: uninstalled again. Use the testOnly build, or --welcome-build release"
			;;
		esac
	fi

	step "The test hook"
	if [ "$WELCOME_BUILD" = testonly ]; then
		runs "adb -s $SERIAL shell setprop debug.antumbra.keep_adb 1; getprop debug.antumbra.keep_adb"
		expect "1   (USB debugging stays on until 'setprop debug.antumbra.keep_adb 0'; switch it off at the end of section 9)"
		hook=1
	else
		runs "adb -s $SERIAL shell setprop debug.antumbra.keep_adb 0; getprop debug.antumbra.keep_adb"
		expect "0   (a release build never reads it; 0 makes sure nothing is left from a test)"
		hook=0
	fi
	if ! dry; then
		sh_ setprop debug.antumbra.keep_adb "$hook" >/dev/null
		[ "$(prop debug.antumbra.keep_adb)" = "$hook" ] || fail "debug.antumbra.keep_adb did not take the value $hook"
		ok
	fi

	step "Welcome becomes the device owner$([ "$WELCOME_BUILD" = release ] && echo ' (adb goes away here)')"
	runs "adb -s $SERIAL shell dpm set-device-owner $ADMIN"
	expect "Success: Device owner set to package $ADMIN" "Active admin set to component $ADMIN"
	if ! dry; then
		for _ in 1 2; do
			wait_ready 120 || true
			o=$(sh_ dpm set-device-owner "$ADMIN")
			case $o in
			*"running and unlocked"*) sleep "$POLL" ;;
			*) break ;;
			esac
		done
		indent "$o"
		printf '%s\n' "$o" | grep -qF "Success: Device owner set to package $ADMIN" ||
			fail "dpm refused: $(printf '%s\n' "$o" | grep -m 1 -E 'Exception|Error|Not allowed|already' || printf '%s' "$o" | head -n 1)"
		DONE_SO_FAR="the module installed; Welcome installed and the device owner"
		ok
	fi

	if [ "$WELCOME_BUILD" = testonly ]; then
		step "Welcome is the device owner, and adb stays (the test hook)"
		runs "adb -s $SERIAL shell dpm list-owners"
		expect "1 owner:" "User  0: admin=$ADMIN,DeviceOwner[,...]"
		if ! dry; then
			sleep "$POLL"
			o=$(sh_ dpm list-owners)
			indent "$o"
			printf '%s\n' "$o" | grep -qE "admin=$ADMIN,DeviceOwner" || fail "Welcome is not listed as the device owner"
			[ "$(state)" = device ] || fail "adb went away: the test hook was not honoured"
			ok
		fi
	else
		step "Welcome switches USB debugging off"
		runs "$ADB -s $SERIAL get-state   (until it fails)"
		expect "error: device '$SERIAL' not found   (within a minute; the phone leaves 'adb devices' for good)"
		if ! dry; then
			if ! wait_gone 60; then
				o=$(sh_ dpm list-owners)
				fail "adb still answers a minute after Welcome became the device owner ($(printf '%s' "$o" | tr '\n' ' ')): Welcome did not switch USB debugging off; do not use the phone, report it"
			fi
			ok "adb is off for good"
		fi
	fi
fi

printf '\ninstall-phone: %s\n' "$([ "$DRY" = 1 ] && echo 'dry run finished: nothing was run on the phone.' || echo 'every step passed.')"
if [ "$DO_WELCOME" = 1 ] && [ "$EMULATOR" = 0 ]; then
	printf 'Next (install.md, section 8): restart the phone; the Welcome screen must show no red banner.\n'
	[ "$WELCOME_BUILD" = release ] || printf 'The test hook keeps USB debugging on: switch it off at the end of section 9 (setprop debug.antumbra.keep_adb 0).\n'
elif [ "$ONLY" = module ]; then
	printf 'Next: run again with --only welcome (section 8), or install Welcome by hand.\n'
fi
exit 0
