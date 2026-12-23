#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Antumbra: the weekly preview's helpers (REL2), for
# .github/workflows/antumbra-preview.yml.
#
# Usage:
#   preview.sh find-build              the newest successful antumbra-android.yml
#                                      run on the branch whose module zip is
#                                      still kept; prints id=, number=, sha=,
#                                      created= (for $GITHUB_OUTPUT)
#   preview.sh provenance OUT/ MODULE.zip WELCOME.apk
#                                      OUT/PROVENANCE.txt: commits, runs, inputs'
#                                      SHA-256, tool versions, signing mode
#   preview.sh summary OUT/ VERIFY.txt the job summary (Markdown) on stdout
#
# find-build needs GH_REPO, PREVIEW_BRANCH and gh (GH_TOKEN). provenance
# reads SOURCE_RUN_ID, SOURCE_RUN_NUMBER, SOURCE_SHA, SOURCE_CREATED,
# PREVIEW_SIGNED (true or false), WELCOME_SHA, PROVENANCE_TITLE and
# WELCOME_TASK (optional; rc.sh's candidate sets them) and the GITHUB_* variables;
# summary also reads ATTESTATION (success, failure or skipped) and
# ARTIFACT_NAME. Nothing here sees a key.
set -euo pipefail
export LC_ALL=C TZ=UTC

say() { printf '[preview] %s\n' "$*" >&2; }
die() {
	printf '[preview] error: %s\n' "$*" >&2
	exit 1
}

# Writes the reason to the job summary as well, for the owner.
fail_summary() {
	if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
		printf '## Antumbra preview: none this time\n\n%s\n' "$1" >>"$GITHUB_STEP_SUMMARY"
	fi
	die "$1"
}

# --- find-build ---------------------------------------------------------------------

# As the test bench chooses its build (testbench.sh find-build): this
# repository's own push or by-hand runs, of a commit still on the branch.
cmd_find_build() {
	: "${GH_REPO:?set GH_REPO}" "${PREVIEW_BRANCH:?set PREVIEW_BRANCH}"
	local runs run='' id number sha created st expired
	runs=$(gh api "repos/$GH_REPO/actions/workflows/antumbra-android.yml/runs?branch=$PREVIEW_BRANCH&status=success&per_page=30" \
		--jq '.workflow_runs[] | select(.head_repository.full_name == env.GH_REPO and .repository.full_name == env.GH_REPO
			and (.event == "push" or .event == "workflow_dispatch") and .head_branch == env.PREVIEW_BRANCH)
			| [.id, .run_number, .head_sha, .created_at] | @tsv') ||
		fail_summary "The list of Antumbra Android runs could not be read."
	while IFS=$'\t' read -r id number sha created; do
		[ -n "$id" ] || continue
		st=$(gh api "repos/$GH_REPO/compare/$sha...$PREVIEW_BRANCH" --jq .status 2>/dev/null) || continue
		if [ "$st" = identical ] || [ "$st" = ahead ]; then
			run=$(printf '%s\t%s\t%s\t%s' "$id" "$number" "$sha" "$created")
			break
		fi
		say "run #$number ($sha) is not on $PREVIEW_BRANCH any more ($st): skipped"
	done <<<"$runs"
	[ -n "$run" ] || fail_summary "Antumbra Android has no successful run on $PREVIEW_BRANCH: nothing to preview."
	IFS=$'\t' read -r id number sha created <<<"$run"
	[[ $id =~ ^[0-9]+$ && $number =~ ^[0-9]+$ && $sha =~ ^[0-9a-f]{40}$ ]] || fail_summary "The run list is malformed."
	expired=$(gh api "repos/$GH_REPO/actions/runs/$id/artifacts?per_page=100" \
		--jq ".artifacts[] | select(.name == \"antumbra-android-module-$number\") | .expired | tostring") ||
		fail_summary "The files of Antumbra Android run #$number could not be listed."
	if [ "$expired" != false ]; then
		fail_summary "The newest successful build (Antumbra Android run #$number, ${created%%T*}) is older than the 5 days its module zip is kept, so there is nothing to preview. A new Antumbra Android run is needed first: any change under antumbra/android/ on the branch starts one, or start it by hand."
	fi
	say "Antumbra Android run #$number ($id), commit $sha, $created"
	printf '%s\n' "id=$id" "number=$number" "sha=$sha" "created=${created%%T*}"
}

# --- provenance -----------------------------------------------------------------------

first_line() { "$@" 2>&1 | grep -v '^Picked up' | head -n 1 || true; }

cmd_provenance() { # OUT MODULE WELCOME
	local out=${1:?usage: preview.sh provenance OUT MODULE.zip WELCOME.apk} module=${2:?} welcome=${3:?}
	local sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/usr/local/lib/android/sdk}} bt mode
	bt=${ANTUMBRA_BUILD_TOOLS:-$sdk/build-tools/36.0.0}
	[ -f "$module" ] || die "no module zip at $module"
	[ -f "$welcome" ] || die "no Welcome APK at $welcome"
	case ${PREVIEW_SIGNED:-} in
	true) mode="signed with Antumbra's keys (release/keys/public/)" ;;
	false) mode="UNSIGNED PREVIEW (the signing secrets are not set)" ;;
	*) die "PREVIEW_SIGNED must be true or false" ;;
	esac
	mkdir -p "$out"
	{
		echo "${PROVENANCE_TITLE:-Antumbra preview}: provenance"
		echo
		echo "signing: $mode"
		echo "built: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
		echo "repository: ${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}"
		echo "preview run: ${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-} (#${GITHUB_RUN_NUMBER:-}, attempt ${GITHUB_RUN_ATTEMPT:-}, event ${GITHUB_EVENT_NAME:-})"
		echo "preview workflow commit (sign.sh, this file): ${PREVIEW_SHA:-${GITHUB_SHA:-}}"
		echo "workflow: ${GITHUB_WORKFLOW_REF:-}"
		echo
		echo "source build: Antumbra Android run #${SOURCE_RUN_NUMBER:-} (${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${SOURCE_RUN_ID:-}), ${SOURCE_CREATED:-}"
		echo "source commit: ${SOURCE_SHA:-}"
		echo "module zip: artifact antumbra-android-module-${SOURCE_RUN_NUMBER:-} of that run, $(basename "$module")"
		echo "  sha256 as downloaded: $(sha256sum "$module" | cut -d ' ' -f 1)"
		echo "Welcome: built in this run from the source commit (${WELCOME_TASK:-assembleRelease}, unsigned), $(basename "$welcome")"
		echo "  sha256 before signing: $(sha256sum "$welcome" | cut -d ' ' -f 1)"
		[ -z "${WELCOME_SHA:-}" ] || echo "  checked-out commit: $WELCOME_SHA"
		echo
		echo "tools:"
		echo "  runner: ${ImageOS:-unknown} ${ImageVersion:-}, $(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
		echo "  java: $(first_line java -version)"
		echo "  gradle wrapper: ${GRADLE_DIST:-unknown}"
		echo "  build-tools: $(sed -n 's/^Pkg.Revision=//p' "$bt/source.properties" 2>/dev/null || echo unknown)"
		echo "  apksigner: $(first_line "$bt/apksigner" --version)"
		echo "  aapt2: $(first_line "$bt/aapt2" version)"
		echo "  openssl: $(first_line openssl version)"
		echo "  zip: $(zip -v 2>/dev/null | sed -n 's/^This is \(Zip [^ ]*\).*/\1/p' | head -n 1)"
		echo "  sha256sum: $(first_line sha256sum --version)"
		echo
		echo "Every file of the preview is in SHA256SUMS; SHA256SUMS.sig (when signed) is its Ed25519"
		echo "signature by the module key. GitHub's own build attestation, when the run made one, is"
		echo "checked with: gh attestation verify FILE --repo ${GITHUB_REPOSITORY:-<owner>/<repository>}"
	} >"$out/PROVENANCE.txt"
	say "wrote $out/PROVENANCE.txt"
}

# --- summary -------------------------------------------------------------------------------

cmd_summary() { # OUT VERIFY.txt
	local out=${1:?usage: preview.sh summary OUT VERIFY.txt} verify=${2:?} f
	if [ -f "$out/SHA256SUMS.sig" ]; then
		echo "## Antumbra preview: signed"
	else
		echo "## Antumbra preview: UNSIGNED PREVIEW"
		echo
		echo "**Unsigned preview.** The signing secrets are not set (REL3: \`release/keys/generate-keys.sh\`," \
			"then the six secrets and the public keys; \`release/README.md\`). Welcome's APK is unsigned and cannot be" \
			"installed as it is; the module's overlay has a one-off key. SHA256SUMS is not signed."
	fi
	echo
	echo "From Antumbra Android run #${SOURCE_RUN_NUMBER:-?} (commit \`${SOURCE_SHA:0:12}\`, ${SOURCE_CREATED:-?})." \
		"Artifact \`${ARTIFACT_NAME:-?}\`, kept 90 days."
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
	cat <<-'EOF'
		Check after download: `sha256sum -c SHA256SUMS`, and for a signed preview
		`openssl pkeyutl -verify -pubin -inkey module-ed25519.pub.pem -rawin -in SHA256SUMS -sigfile SHA256SUMS.sig`
		with the key from `release/keys/public/`.
	EOF
}

case ${1:-} in
find-build) cmd_find_build ;;
provenance) shift; cmd_provenance "$@" ;;
summary) shift; cmd_summary "$@" ;;
*) sed -n '3,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "$0" >&2; exit 2 ;;
esac
