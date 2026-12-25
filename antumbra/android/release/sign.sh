#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Antumbra: sign a release's files with the project keys (REL3), or label
# them plainly as an unsigned preview when the keys are not there.
#
# Usage:
#   sign.sh mode                     prints "signed" or "unsigned preview"
#   sign.sh apk IN.apk OUTDIR        Welcome: OUTDIR/antumbra-welcome-<version>.apk
#   sign.sh module IN.zip OUTDIR     the module: OUTDIR/antumbra-module-<version>.zip,
#                                    its overlay APK signed again with the app key
#   sign.sh sums DIR                 DIR/SHA256SUMS over every file in DIR, and
#                                    SHA256SUMS.sig (Ed25519, the module key)
#   sign.sh verify DIR [--require-signed]
#                                    check every checksum and signature in DIR
#                                    against the committed public keys
#
# The keys, from the environment only (GitHub secrets; never arguments):
#   ANTUMBRA_APP_KEYSTORE            the app keystore, PKCS#12, base64
#   ANTUMBRA_APP_KEYSTORE_PASSWORD   its password
#   ANTUMBRA_MODULE_KEY              the module's Ed25519 private key, PEM
# All three set: signed. None set: an unsigned preview, every output named
# "...-unsigned-preview..." and DIR/UNSIGNED-PREVIEW.txt saying so. Some
# set: an error (a half-configured release never passes as either).
# The keys are written to a private temporary directory, removed on exit,
# and the variables are unset before any tool runs.
#
# Other settings:
#   ANTUMBRA_PUBLIC_KEYS   the committed public bundle (default: keys/public
#                          next to this script; generate-keys.sh makes it)
#   ANTUMBRA_BUILD_TOOLS   Android build-tools (default:
#                          $ANDROID_HOME/build-tools/36.0.0): apksigner,
#                          zipalign, aapt2
#
# Exit status: 0 done; 1 a check failed or the keys are incomplete or do not
# match the committed public keys; 2 wrong usage.
set -euo pipefail
umask 077
export LC_ALL=C TZ=UTC

HERE=$(cd "$(dirname "$0")" && pwd)
PUB=${ANTUMBRA_PUBLIC_KEYS:-$HERE/keys/public}
SDK=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/usr/local/lib/android/sdk}}
BT=${ANTUMBRA_BUILD_TOOLS:-$SDK/build-tools/36.0.0}
OVERLAY=system/product/overlay/AntumbraConnectivity.apk
UNSIGNED=unsigned-preview

say() { printf '[sign] %s\n' "$*" >&2; }
die() {
	printf '[sign] error: %s\n' "$*" >&2
	exit 1
}
usage() { sed -n '3,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "$0"; }

# --- the keys ---------------------------------------------------------------------

# Read once, at start, then removed from the environment.
APP_KS_B64=${ANTUMBRA_APP_KEYSTORE:-}
APP_KS_PASS=${ANTUMBRA_APP_KEYSTORE_PASSWORD:-}
MODULE_KEY=${ANTUMBRA_MODULE_KEY:-}
unset ANTUMBRA_APP_KEYSTORE ANTUMBRA_APP_KEYSTORE_PASSWORD ANTUMBRA_MODULE_KEY \
	ANTUMBRA_INDEX_KEYSTORE ANTUMBRA_INDEX_KEYSTORE_PASSWORD ANTUMBRA_BLOCKLIST_KEY

MODE=
mode() {
	local n=0
	[ -z "$APP_KS_B64" ] || n=$((n + 1))
	[ -z "$APP_KS_PASS" ] || n=$((n + 1))
	[ -z "$MODULE_KEY" ] || n=$((n + 1))
	case $n in
	0) MODE=unsigned ;;
	3) MODE=signed ;;
	*) die "only $n of the 3 signing secrets are set (ANTUMBRA_APP_KEYSTORE, ANTUMBRA_APP_KEYSTORE_PASSWORD, ANTUMBRA_MODULE_KEY): set all three, or none for an unsigned preview" ;;
	esac
}

fp() { sed -n "s/^$1=//p" "$PUB/fingerprints.txt" | head -n 1; }

# The committed public bundle, checked against itself.
APP_FP='' MODULE_HEX='' APP_ALIAS=antumbra
load_public() {
	local f
	for f in fingerprints.txt app-cert.pem module-ed25519.pub.pem; do
		[ -s "$PUB/$f" ] || die "no $f in $PUB: the public keys are not committed yet (release/keys/generate-keys.sh, then commit its public/ folder)"
	done
	APP_FP=$(fp APP_CERT_SHA256)
	MODULE_HEX=$(fp MODULE_ED25519_PUBLIC_HEX)
	APP_ALIAS=$(fp APP_KEY_ALIAS)
	[[ $APP_FP =~ ^[0-9a-f]{64}$ ]] || die "fingerprints.txt: APP_CERT_SHA256 is not a SHA-256"
	[[ $MODULE_HEX =~ ^[0-9a-f]{64}$ ]] || die "fingerprints.txt: MODULE_ED25519_PUBLIC_HEX is not 32 bytes in hex"
	[[ $APP_ALIAS =~ ^[A-Za-z0-9._-]+$ ]] || die "fingerprints.txt: APP_KEY_ALIAS is missing"
	[ "$(openssl x509 -in "$PUB/app-cert.pem" -outform DER | sha256sum | cut -d ' ' -f 1)" = "$APP_FP" ] ||
		die "app-cert.pem does not match APP_CERT_SHA256 in fingerprints.txt"
	[ "$(edhex -pubin -in "$PUB/module-ed25519.pub.pem")" = "$MODULE_HEX" ] ||
		die "module-ed25519.pub.pem does not match MODULE_ED25519_PUBLIC_HEX in fingerprints.txt"
}

# An Ed25519 public key as 64 hex digits (the last 32 bytes of its DER form).
edhex() { openssl pkey "$@" -pubout -outform DER 2>/dev/null | tail -c 32 | od -An -tx1 | tr -d ' \n'; }

KEYDIR=''
cleanup() { [ -z "$KEYDIR" ] || rm -rf "$KEYDIR"; }
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# One private temporary directory for keys and work, removed on exit.
workdir() {
	[ -z "$KEYDIR" ] || return 0
	KEYDIR=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/antumbra-sign.XXXXXX")
	chmod 700 "$KEYDIR"
}

# Writes the keys to private files and checks them against the public bundle.
KEYS_LOADED=0
load_keys() {
	[ "$KEYS_LOADED" = 0 ] || return 0
	workdir
	KEYS_LOADED=1
	printf '%s' "$APP_KS_B64" | tr -d ' \t\r\n' | base64 -d >"$KEYDIR/app.p12" 2>/dev/null ||
		die "ANTUMBRA_APP_KEYSTORE is not base64"
	printf '%s' "$APP_KS_PASS" | tr -d '\r\n' >"$KEYDIR/app.pass"
	printf '%s\n' "$MODULE_KEY" | tr -d '\r' >"$KEYDIR/module.pem"
	APP_KS_B64='' APP_KS_PASS='' MODULE_KEY=''
	openssl pkey -in "$KEYDIR/module.pem" -noout 2>/dev/null || die "ANTUMBRA_MODULE_KEY is not a PEM private key"
	[ "$(edhex -in "$KEYDIR/module.pem")" = "$MODULE_HEX" ] ||
		die "ANTUMBRA_MODULE_KEY does not match the committed module-ed25519.pub.pem"
}

tools() {
	local t
	for t in apksigner zipalign aapt2; do
		[ -x "$BT/$t" ] || die "no $t in $BT (set ANTUMBRA_BUILD_TOOLS)"
	done
}

# --- APK checks --------------------------------------------------------------------

# The APK is signed by exactly one signer, the app key, with schemes v2 and v3.
check_apk() { # FILE
	local out n digest
	# --min-sdk-version 24: check the v2 signature too (apksigner otherwise
	# skips it for an APK whose minSdk is 28 or more).
	out=$("$BT/apksigner" verify --min-sdk-version 24 --verbose --print-certs "$1" 2>/dev/null) || die "$(basename "$1"): apksigner verify failed"
	grep -qx 'Verified using v2 scheme (APK Signature Scheme v2): true' <<<"$out" ||
		die "$(basename "$1"): not signed with scheme v2"
	grep -qx 'Verified using v3 scheme (APK Signature Scheme v3): true' <<<"$out" ||
		die "$(basename "$1"): not signed with scheme v3"
	n=$(grep -c '^Signer #[0-9]* certificate SHA-256 digest: ' <<<"$out" || true)
	[ "$n" = 1 ] || die "$(basename "$1"): $n signers, not 1"
	digest=$(sed -n 's/^Signer #1 certificate SHA-256 digest: //p' <<<"$out")
	[ "$digest" = "$APP_FP" ] || die "$(basename "$1"): signed by $digest, not by the app key ($APP_FP)"
}

# The SHA-256 of the signer's certificate, or "none".
apk_signer() { # FILE
	"$BT/apksigner" verify --print-certs "$1" 2>/dev/null |
		sed -n 's/^Signer #1 certificate SHA-256 digest: //p' | grep . || echo none
}

sign_apk() { # IN OUT
	local in=$1
	if ! "$BT/zipalign" -c -p 4 "$in" >/dev/null 2>&1; then
		"$BT/zipalign" -p -f 4 "$in" "$KEYDIR/aligned.apk"
		in=$KEYDIR/aligned.apk
	fi
	# apksigner leaves v2 out when the APK's minSdk is 28 or more (v3 covers
	# those Android versions); --min-sdk-version 24 keeps both, for tools
	# that read only v2. v1 (JAR signing) stays off.
	"$BT/apksigner" sign --ks "$KEYDIR/app.p12" --ks-type PKCS12 --ks-key-alias "$APP_ALIAS" \
		--ks-pass "file:$KEYDIR/app.pass" --min-sdk-version 24 --v1-signing-enabled false --v2-signing-enabled true \
		--v3-signing-enabled true --v4-signing-enabled false --out "$2" "$in" >/dev/null 2>&1 ||
		die "apksigner could not sign $(basename "$1") (wrong keystore password or alias?)"
	rm -f "$KEYDIR/aligned.apk"
	(check_apk "$2") || { rm -f "$2"; exit 1; }
}

safe_name() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || die "unusable version '$1'"; }

# --- apk -----------------------------------------------------------------------------

cmd_apk() { # IN OUTDIR
	local in=${1:?usage: sign.sh apk IN.apk OUTDIR} dir=${2:?usage: sign.sh apk IN.apk OUTDIR} v out
	[ -f "$in" ] || die "no APK at $in"
	tools
	mode
	v=$("$BT/aapt2" dump badging "$in" 2>/dev/null | sed -n "s/^package: .* versionName='\([^']*\)'.*/\1/p" | head -n 1)
	safe_name "$v"
	mkdir -p "$dir"
	if [ "$MODE" = signed ]; then
		load_public
		load_keys
		out=$dir/antumbra-welcome-$v.apk
		sign_apk "$in" "$out"
		say "signed $(basename "$out") with the app key ($APP_FP)"
	else
		out=$dir/antumbra-welcome-$v-$UNSIGNED.apk
		cp "$in" "$out"
		say "UNSIGNED PREVIEW: $(basename "$out") (no signing secrets; it cannot be installed as it is)"
	fi
	chmod 644 "$out"
	printf '%s\n' "$out"
}

# --- module ----------------------------------------------------------------------------

# The tree's own SHA256SUMS (customize.sh checks it on the phone) must hold.
check_tree() { # DIR
	(cd "$1" && sha256sum --quiet --strict -c SHA256SUMS) >/dev/null 2>&1 ||
		die "the module's own SHA256SUMS does not match its files"
}

unpack() { # ZIP DIR
	rm -rf "$2"
	mkdir -p "$2"
	unzip -q "$1" -d "$2" || die "cannot unpack $(basename "$1")"
	check_tree "$2"
}

cmd_module() { # IN OUTDIR
	local in=${1:?usage: sign.sh module IN.zip OUTDIR} dir=${2:?usage: sign.sh module IN.zip OUTDIR} v out t
	[ -f "$in" ] || die "no module zip at $in"
	mode
	v=$(unzip -p "$in" module.prop 2>/dev/null | sed -n 's/^version=//p' | head -n 1 | tr -d '\r')
	safe_name "$v"
	unzip -Z1 "$in" SHA256SUMS >/dev/null 2>&1 || die "$(basename "$in") has no SHA256SUMS: not a module zip"
	mkdir -p "$dir"
	workdir
	t=$KEYDIR/module
	unpack "$in" "$t"
	if [ "$MODE" = unsigned ]; then
		rm -rf "$t"
		out=$dir/antumbra-module-$v-$UNSIGNED.zip
		cp "$in" "$out"
		say "UNSIGNED PREVIEW: $(basename "$out") (its overlay keeps the build's one-off key)"
		chmod 644 "$out"
		printf '%s\n' "$out"
		return 0
	fi
	tools
	load_public
	load_keys
	command -v zip >/dev/null 2>&1 || die "zip is needed"
	out=$dir/antumbra-module-$v.zip
	if [ -f "$t/$OVERLAY" ]; then
		sign_apk "$t/$OVERLAY" "$KEYDIR/overlay.apk"
		touch -r "$t/$OVERLAY" "$KEYDIR/overlay.apk"
		chmod --reference="$t/$OVERLAY" "$KEYDIR/overlay.apk"
		mv "$KEYDIR/overlay.apk" "$t/$OVERLAY"
		local sum
		sum=$(sha256sum "$t/$OVERLAY" | cut -d ' ' -f 1)
		awk -v p="$OVERLAY" -v s="$sum" '$2 == p { $0 = s "  " p } { print }' "$t/SHA256SUMS" >"$KEYDIR/sums"
		touch -r "$t/SHA256SUMS" "$KEYDIR/sums"
		chmod --reference="$t/SHA256SUMS" "$KEYDIR/sums"
		mv "$KEYDIR/sums" "$t/SHA256SUMS"
		check_tree "$t"
		say "the overlay is signed with the app key ($APP_FP)"
	else
		say "the module has no overlay APK: only the zip's checksum is signed"
	fi
	# As build-module.sh writes it: sorted names, no extra attributes.
	rm -f "$out"
	(cd "$t" && find . -type f | sed 's|^\./||' | sort | zip -X -D -q -9 "$KEYDIR/module.zip" -@)
	mv "$KEYDIR/module.zip" "$out"
	chmod 644 "$out"
	rm -rf "$t"
	say "wrote $(basename "$out")"
	printf '%s\n' "$out"
}

# --- sums ---------------------------------------------------------------------------------

cmd_sums() { # DIR
	local dir=${1:?usage: sign.sh sums DIR} f
	[ -d "$dir" ] || die "no directory $dir"
	mode
	[ -z "$(find "$dir" -mindepth 1 ! -type f -print -quit)" ] || die "$dir must hold files only"
	rm -f "$dir/SHA256SUMS" "$dir/SHA256SUMS.sig"
	if [ "$MODE" = unsigned ]; then
		cat >"$dir/UNSIGNED-PREVIEW.txt" <<-EOF
			UNSIGNED PREVIEW

			These files are not signed with Antumbra's keys: the signing secrets
			were not set when they were built. SHA256SUMS only says the files
			arrived as they were written; it does not say who wrote them.
			Welcome's APK is unsigned and cannot be installed as it is; the
			module's overlay carries a one-off key made for this build.
		EOF
		chmod 644 "$dir/UNSIGNED-PREVIEW.txt"
	else
		for f in "$dir"/*; do
			case $(basename "$f") in
			*"$UNSIGNED"* | UNSIGNED-PREVIEW.txt) die "$(basename "$f") is an unsigned preview's file: not in a signed release" ;;
			esac
		done
		load_public
		load_keys
	fi
	workdir
	(
		cd "$dir"
		find . -maxdepth 1 -type f ! -name SHA256SUMS ! -name SHA256SUMS.sig | sed 's|^\./||' | sort |
			while IFS= read -r f; do sha256sum -- "$f"; done
	) >"$KEYDIR/SHA256SUMS"
	chmod 644 "$KEYDIR/SHA256SUMS"
	mv "$KEYDIR/SHA256SUMS" "$dir/SHA256SUMS"
	[ -s "$dir/SHA256SUMS" ] || die "$dir is empty"
	if [ "$MODE" = signed ]; then
		openssl pkeyutl -sign -inkey "$KEYDIR/module.pem" -rawin -in "$dir/SHA256SUMS" -out "$dir/SHA256SUMS.sig" ||
			die "openssl could not sign SHA256SUMS"
		chmod 644 "$dir/SHA256SUMS.sig"
		say "SHA256SUMS signed with the module key (SHA256SUMS.sig)"
	else
		say "UNSIGNED PREVIEW: SHA256SUMS written, not signed"
	fi
}

# --- verify --------------------------------------------------------------------------------

cmd_verify() { # DIR [--require-signed]
	local dir=${1:?usage: sign.sh verify DIR [--require-signed]} require=0 f name listed
	[ "${2:-}" != --require-signed ] || require=1
	[ -d "$dir" ] || die "no directory $dir"
	[ -f "$dir/SHA256SUMS" ] || die "no SHA256SUMS in $dir"
	(cd "$dir" && sha256sum --quiet --strict -c SHA256SUMS) || die "a file differs from SHA256SUMS"
	# Every file is listed (only SHA256SUMS and its signature are not).
	listed=$(sed 's/^[0-9a-f]\{64\}  //' "$dir/SHA256SUMS")
	for f in "$dir"/*; do
		name=$(basename "$f")
		case $name in SHA256SUMS | SHA256SUMS.sig) continue ;; esac
		grep -qxF -- "$name" <<<"$listed" || die "$name is not in SHA256SUMS"
	done
	if [ -f "$dir/SHA256SUMS.sig" ]; then
		tools
		load_public
		openssl pkeyutl -verify -pubin -inkey "$PUB/module-ed25519.pub.pem" -rawin -in "$dir/SHA256SUMS" \
			-sigfile "$dir/SHA256SUMS.sig" >/dev/null 2>&1 ||
			die "SHA256SUMS.sig is not a valid signature by the module key"
		echo "- SHA256SUMS: signed by the module key (Ed25519 $MODULE_HEX)"
		for f in "$dir"/*; do
			name=$(basename "$f")
			case $name in
			*"$UNSIGNED"* | UNSIGNED-PREVIEW.txt) die "$name: an unsigned preview's file in a signed release" ;;
			*.apk)
				check_apk "$f"
				echo "- $name: signed by the app key (APK Signature Scheme v2 and v3)"
				;;
			*.zip)
				workdir
				unpack "$f" "$KEYDIR/verify"
				if [ -f "$KEYDIR/verify/$OVERLAY" ]; then
					check_apk "$KEYDIR/verify/$OVERLAY"
					echo "- $name: its own SHA256SUMS matches; its overlay is signed by the app key"
				else
					echo "- $name: its own SHA256SUMS matches; no overlay"
				fi
				rm -rf "$KEYDIR/verify"
				;;
			esac
		done
		echo "Result: signed. Every signature checked against the committed public keys."
		return 0
	fi
	[ -f "$dir/UNSIGNED-PREVIEW.txt" ] || die "SHA256SUMS is not signed and the files are not labelled as an unsigned preview"
	for f in "$dir"/*; do
		name=$(basename "$f")
		case $name in
		*.apk | *.zip) [[ $name == *"-$UNSIGNED."* ]] || die "$name: unsigned, but not named as an unsigned preview" ;;
		esac
		case $name in
		*.zip)
			workdir
			unpack "$f" "$KEYDIR/verify"
			rm -rf "$KEYDIR/verify"
			echo "- $name: its own SHA256SUMS matches"
			;;
		esac
	done
	echo "- SHA256SUMS: not signed (checksums only)"
	if [ "$require" = 1 ]; then
		die "an unsigned preview: a release needs the signing keys (--require-signed)"
	fi
	echo "Result: unsigned preview. Not signed with Antumbra's keys."
}

case ${1:-} in
mode)
	mode
	if [ "$MODE" = signed ]; then
		load_public
		load_keys
		echo signed
	else
		echo 'unsigned preview'
	fi
	;;
apk) shift; cmd_apk "$@" ;;
module) shift; cmd_module "$@" ;;
sums) shift; cmd_sums "$@" ;;
verify) shift; cmd_verify "$@" ;;
-h | --help) usage ;;
*) usage >&2; exit 2 ;;
esac
