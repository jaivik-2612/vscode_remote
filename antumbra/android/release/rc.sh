#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Antumbra: the release candidate's helpers (REL5, RC1), for
# .github/workflows/antumbra-rc.yml. The candidate is one folder: what the
# install needs from Antumbra, on top of the official LineageOS files that
# the stage (REL6, stage.json) lists and checks.
#
# Usage:
#   rc.sh version                    the candidate's version: module.prop's
#                                    version, which must equal Welcome's
#                                    versionName (build.gradle.kts) and look
#                                    like 1.2.3 or 1.2.3-rc.4; printed alone
#   rc.sh extras OUT/ VERSION        copies the install script, install.md and
#                                    stage.json into OUT/, and writes
#                                    OUT/READ-ME-FIRST.txt
#   rc.sh rehearsal                  the newest successful install rehearsal
#                                    (antumbra-rehearsal.yml) on the branch:
#                                    number=, sha=, created=, or number=none
#   rc.sh summary OUT/ VERIFY.txt    the job summary (Markdown) on stdout
#
# rehearsal needs GH_REPO, RC_BRANCH and gh (GH_TOKEN). summary reads
# RC_VERSION, SOURCE_RUN_NUMBER, SOURCE_SHA, SOURCE_CREATED, REHEARSAL
# (rehearsal's output, one line), ATTESTATION and ARTIFACT_NAME. Nothing
# here sees a key; signing is release/sign.sh's.
#
# The workflow takes the newest passing Android build (antumbra-android.yml)
# that already has this file; it runs on a push of this file, module.prop or
# the workflow, and from the Actions tab once the workflow is on main.
set -euo pipefail
export LC_ALL=C TZ=UTC

HERE=$(cd "$(dirname "$0")" && pwd)
ANDROID=$(cd "$HERE/.." && pwd)

say() { printf '[rc] %s\n' "$*" >&2; }
die() {
	printf '[rc] error: %s\n' "$*" >&2
	exit 1
}

# --- version -------------------------------------------------------------------------

cmd_version() {
	local m w
	m=$(sed -n 's/^version=//p' "$ANDROID/module/module.prop" | head -n 1)
	w=$(sed -n 's/^ *versionName = "\([^"]*\)".*/\1/p' "$ANDROID/welcome/app/build.gradle.kts" | head -n 1)
	[ -n "$m" ] || die "module.prop has no version"
	[ -n "$w" ] || die "Welcome's build.gradle.kts has no versionName"
	[ "$m" = "$w" ] || die "the module is $m but Welcome is $w: give both the same version"
	[[ $m =~ ^[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?$ ]] ||
		die "version '$m' is not a release or a release candidate (1.2.3 or 1.2.3-rc.4)"
	printf '%s\n' "$m"
}

# --- extras --------------------------------------------------------------------------

cmd_extras() { # OUT VERSION
	local out=${1:?usage: rc.sh extras OUT VERSION} v=${2:?usage: rc.sh extras OUT VERSION}
	[[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?$ ]] || die "bad version '$v'"
	mkdir -p "$out"
	# The names sign.sh gave the files already in OUT: an unsigned preview's
	# carry "-unsigned-preview", and READ-ME-FIRST.txt must name what is there.
	local sfx="" note=""
	if [ -e "$out/antumbra-module-$v-unsigned-preview.zip" ] || [ -e "$out/antumbra-welcome-$v-testonly-unsigned-preview.apk" ]; then
		sfx=-unsigned-preview
		note=$'\n\nUNSIGNED PREVIEW: these files are not signed (UNSIGNED-PREVIEW.txt), their\nnames end in "-unsigned-preview", and Welcome cannot be installed from them.'
	fi
	local mod="antumbra-module-$v$sfx.zip" wel="antumbra-welcome-$v-testonly$sfx.apk"
	install -m 755 "$HERE/install-phone.sh" "$out/install-phone.sh"
	install -m 644 "$ANDROID/docs/install.md" "$out/install.md"
	install -m 644 "$HERE/stage.json" "$out/stage.json"
	cat >"$out/READ-ME-FIRST.txt" <<-EOF
		Antumbra $v for the OnePlus 7T Pro (hotdog)$note

		A release candidate: for testing on a phone you can wipe, not for
		daily use yet. Antumbra is official LineageOS 24.0 with Magisk, the
		Antumbra module and the Welcome app as device owner. This folder holds
		Antumbra's own files; the LineageOS, Magisk, platform-tools and
		OxygenOS files come from their publishers and are listed, with their
		SHA-256, in stage.json and in the stage run's STAGE.md (REL6).

		Files
		  $mod
		      the Magisk module
		  $wel
		      Welcome, testOnly (decision D9)
		  install-phone.sh                   sections 7 and 8 of install.md
		  install.md                         the whole install, step by step
		  stage.json                         the other files the install needs
		  SHA256SUMS, SHA256SUMS.sig         checksums and their signature
		  PROVENANCE.txt                     how and from what this was built

		Before anything else
		  1. sha256sum -c SHA256SUMS
		  2. If SHA256SUMS.sig is here, check it with the module key from
		     antumbra/android/release/keys/public/ in the repository:
		       openssl pkeyutl -verify -pubin -inkey module-ed25519.pub.pem \\
		         -rawin -in SHA256SUMS -sigfile SHA256SUMS.sig
		     If UNSIGNED-PREVIEW.txt is here instead, this is not a release
		     candidate: Welcome cannot be installed from it.

		Then follow install.md from section 1. Sections 7 and 8 are this
		script, given the public keys from your own checkout of the
		repository (not from this folder: a key that travels with the files
		it checks proves nothing, and without a key the script cannot tell a
		removed SHA256SUMS.sig from an unsigned build):
		  ANTUMBRA_PUBLIC_KEYS=<checkout>/antumbra/android/release/keys/public \\
		  ./install-phone.sh --module $mod \\
		    --welcome $wel --sums SHA256SUMS
		(add --dry-run first to see every step without touching the phone).

		The install never dials an emergency number and changes no emergency
		setting. Unlocking the bootloader erases the phone.
	EOF
	chmod 644 "$out/READ-ME-FIRST.txt"
	say "added install-phone.sh, install.md, stage.json and READ-ME-FIRST.txt to $out"
}

# --- rehearsal -----------------------------------------------------------------------

cmd_rehearsal() {
	: "${GH_REPO:?set GH_REPO}" "${RC_BRANCH:?set RC_BRANCH}"
	local line
	line=$(gh api "repos/$GH_REPO/actions/workflows/antumbra-rehearsal.yml/runs?branch=$RC_BRANCH&status=success&per_page=1" \
		--jq '.workflow_runs[0] | select(. != null) | [.run_number, .head_sha, .created_at] | @tsv' 2>/dev/null) || line=''
	if [ -z "$line" ]; then
		echo number=none
		return 0
	fi
	local number sha created
	IFS=$'\t' read -r number sha created <<<"$line"
	[[ $number =~ ^[0-9]+$ && $sha =~ ^[0-9a-f]{40}$ ]] || die "the rehearsal run list is malformed"
	printf '%s\n' "number=$number" "sha=$sha" "created=${created%%T*}"
}

# --- summary -------------------------------------------------------------------------

cmd_summary() { # OUT VERIFY.txt
	local out=${1:?usage: rc.sh summary OUT VERIFY.txt} verify=${2:?} f r
	if [ -f "$out/SHA256SUMS.sig" ]; then
		echo "## Antumbra ${RC_VERSION:-?}: release candidate, signed"
	else
		echo "## Antumbra ${RC_VERSION:-?}: UNSIGNED PREVIEW, not yet a release candidate"
		echo
		echo "**The signing secrets are not set** (REL3: \`release/keys/generate-keys.sh\` on the owner's computer," \
			"then the secrets and the public keys; \`release/README.md\`). Welcome's APK is unsigned and cannot be" \
			"installed as it is. Everything else in the candidate is ready."
	fi
	echo
	echo "From Antumbra Android run #${SOURCE_RUN_NUMBER:-?} (commit \`${SOURCE_SHA:0:12}\`, ${SOURCE_CREATED:-?})." \
		"Artifact \`${ARTIFACT_NAME:-?}\`, kept 90 days."
	echo
	r=${REHEARSAL:-number=none}
	case $r in
	*number=none*) echo "- Install rehearsal (3 times on the Android 17 emulator): **none has passed yet** on the branch." ;;
	*) echo "- Install rehearsal (3 times on the Android 17 emulator): passed in run #$(sed -n 's/.*number=\([0-9]*\).*/\1/p' <<<"$r")" \
		"(commit \`$(sed -n 's/.*sha=\([0-9a-f]\{12\}\).*/\1/p' <<<"$r")\`, $(sed -n 's/.*created=\([0-9-]*\).*/\1/p' <<<"$r"))." ;;
	esac
	echo
	echo '| File | Bytes | SHA-256 |'
	echo '|---|---:|---|'
	for f in "$out"/*; do
		echo "| \`$(basename "$f")\` | $(stat -c %s "$f") | \`$(sha256sum "$f" | cut -d ' ' -f 1)\` |"
	done
	echo
	echo '### Checks'
	echo
	cat "$verify"
	echo
	case ${ATTESTATION:-skipped} in
	success) echo "- GitHub build attestation: made for every file (\`gh attestation verify FILE --repo ${GITHUB_REPOSITORY:-}\`)." ;;
	failure) echo "- GitHub build attestation: **failed**; the files and their signatures above stand without it." ;;
	*) echo "- GitHub build attestation: not made in this run." ;;
	esac
	echo
	echo "Start with \`READ-ME-FIRST.txt\` in the artifact."
}

case ${1:-} in
version) cmd_version ;;
extras) shift; cmd_extras "$@" ;;
rehearsal) cmd_rehearsal ;;
summary) shift; cmd_summary "$@" ;;
*) sed -n '3,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "$0" >&2; exit 2 ;;
esac
