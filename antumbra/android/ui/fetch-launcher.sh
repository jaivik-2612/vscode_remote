#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Antumbra (UI4): fetch the launcher's APKs pinned in ui/launcher.txt and
# keep each one only when its SHA-256 and its signer's certificate SHA-256
# are the pinned ones. build-module.sh --launcher DIR then puts them in the
# module as system apps.
#
# Usage: fetch-launcher.sh --out DIR [--list FILE] [--apksigner PATH]
#   --out DIR         where PACKAGE.apk goes, one per line of the list (DIR
#                     is made; an APK already there is checked again, not
#                     fetched again)
#   --list FILE       default: launcher.txt next to this script
#   --apksigner PATH  default: $ANDROID_HOME/build-tools/36.0.0/apksigner
#
# Exits 0 only when every listed APK is in DIR and verified; a file that
# fails a check is removed, never kept.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
LIST=$HERE/launcher.txt
OUT=''
APKSIGNER=${ANDROID_HOME:-/opt/android-sdk}/build-tools/36.0.0/apksigner

say() { printf '[fetch-launcher] %s\n' "$*" >&2; }
die() {
	printf '[fetch-launcher] error: %s\n' "$*" >&2
	exit 1
}
while [ $# -gt 0 ]; do
	case $1 in
	--out) OUT=${2:?}; shift 2 ;;
	--list) LIST=${2:?}; shift 2 ;;
	--apksigner) APKSIGNER=${2:?}; shift 2 ;;
	-h | --help) sed -n '3,/^set -eu/{/^set -eu/d;s/^# \{0,1\}//;p;}' "$0"; exit 0 ;;
	*) die "unknown argument: $1" ;;
	esac
done
[ -n "$OUT" ] || die "--out DIR is required"
[ -f "$LIST" ] || die "no list at $LIST"
[ -x "$APKSIGNER" ] || command -v "$APKSIGNER" >/dev/null 2>&1 || die "no apksigner at $APKSIGNER"
command -v curl >/dev/null 2>&1 || die "curl is needed"
mkdir -p "$OUT"

# signer APK: the SHA-256 of the first signer's certificate, lower case.
signer() {
	"$APKSIGNER" verify --print-certs "$1" 2>/dev/null |
		sed -n 's/^Signer #1 certificate SHA-256 digest: //p' | head -n 1 | tr 'A-F' 'a-f'
}

tab=$(printf '\t')
n=0
while IFS=$tab read -r pkg ver url sha cert; do
	case $pkg in '' | '#'*) continue ;; esac
	case $pkg in *[!A-Za-z0-9._]*) die "bad package name in $LIST: $pkg" ;; esac
	[ -n "$cert" ] || die "$pkg: the list line has no signer"
	apk=$OUT/$pkg.apk
	if [ ! -f "$apk" ]; then
		say "$pkg $ver: fetching"
		curl -fsSL --proto '=https,file' --retry 3 --retry-delay 5 --max-time 600 -o "$apk.part" "$url" ||
			{ rm -f "$apk.part"; die "$pkg: download failed"; }
		mv "$apk.part" "$apk"
	fi
	got=$(sha256sum "$apk" | cut -d ' ' -f 1)
	[ "$got" = "$sha" ] || { rm -f "$apk"; die "$pkg: SHA-256 $got, not the pinned $sha"; }
	who=$(signer "$apk")
	[ "$who" = "$cert" ] || { rm -f "$apk"; die "$pkg: signer ${who:-unread}, not the pinned $cert"; }
	say "$pkg $ver: verified (SHA-256 and signer)"
	n=$((n + 1))
done <"$LIST"
[ "$n" -gt 0 ] || die "$LIST lists no APK"
say "$n APK(s) in $OUT"
