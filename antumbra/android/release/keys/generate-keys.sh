#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Antumbra: make the four signing keys (REL3, decision D5), on the owner's
# own computer. Nothing here talks to the network.
#
# Usage: generate-keys.sh OUTDIR
#
# OUTDIR must not exist yet, or be empty, and must not be inside a git
# working tree (so nothing private can be committed by mistake). Needs only
# OpenSSL 3 (openssl) and a JDK's keytool; runs on Linux, WSL and macOS
# (macOS's own openssl is LibreSSL: install OpenSSL 3, for example with
# 'brew install openssl@3', and run with
# OPENSSL="$(brew --prefix openssl@3)/bin/openssl" sh generate-keys.sh OUTDIR).
#
# It asks twice, without echo, for a backup passphrase (12 characters or
# more; a few random words are best), then makes:
#
#   app        PKCS#12 keystore, alias "antumbra", RSA 4096, SHA256withRSA,
#              30 years, CN=Antumbra app: signs Welcome and the module's
#              overlay APK. A device-owner app can only ever be updated with
#              the same key.
#   index      PKCS#12 keystore, alias "antumbra-index", RSA 4096, 30 years,
#              CN=Antumbra repository: signs the app repository's index.
#   blocklist  Ed25519 key pair: signs the DNS filter's block list.
#   module     Ed25519 key pair: signs the release's SHA256SUMS.
#
# and writes, in OUTDIR:
#
#   public/          commit this to antumbra/android/release/keys/public/
#                    (or send it to be committed): certificates, public keys,
#                    fingerprints.txt and README.md. Nothing private.
#   secrets/         one file per GitHub secret, named as the secret. Add
#                    each in GitHub, then delete this folder.
#   antumbra-keys-backup-<date>.tar.enc   every private file, encrypted with
#                    the passphrase (AES-256-CBC, PBKDF2-SHA256, 600000
#                    iterations); checked by decrypting it again here.
#   antumbra-keys-backup-<date>.tar.enc.sha256
#   NEXT-STEPS.txt   what to do now.
#
# Private material is never printed. Keystore passwords are random (openssl
# rand), not the passphrase. On any failure everything it wrote is removed.
#
# ANTUMBRA_KEYGEN_PASSPHRASE_FILE, when set, names a file whose first line is
# the passphrase, instead of asking: the one-time key job on GitHub
# (.github/workflows/antumbra-keys.yml) uses it.
#
# Tests only: ANTUMBRA_KEYGEN_TEST_PASSPHRASE, when set, is used as the
# passphrase instead of asking (release/tests/test_keys.py). Never set it
# for the real keys.
set -eu
umask 077
export LC_ALL=C

OPENSSL=${OPENSSL:-openssl}
KEYTOOL=${KEYTOOL:-keytool}
VALIDITY_DAYS=10958 # 30 years
ITER=600000
APP_ALIAS=antumbra
INDEX_ALIAS=antumbra-index

say() { printf '%s\n' "$*"; }
die() {
	printf 'generate-keys: error: %s\n' "$*" >&2
	exit 1
}
usage() { sed -n '3,/^set -eu/{/^set -eu/d;s/^# \{0,1\}//;p;}' "$0"; }

case ${1:-} in
-h | --help) usage; exit 0 ;;
'') usage >&2; exit 2 ;;
esac
[ $# -eq 1 ] || { usage >&2; exit 2; }
OUT=$1

# --- the output directory -------------------------------------------------------

case $OUT in
/*) ;;
*) OUT=$(pwd)/$OUT ;;
esac
OUT=${OUT%/}
PARENT=$(dirname "$OUT")
[ -d "$PARENT" ] || die "$PARENT does not exist"
CREATED=0
if [ -e "$OUT" ]; then
	[ -d "$OUT" ] || die "$OUT exists and is not a directory"
	[ -z "$(ls -A "$OUT")" ] || die "$OUT is not empty: choose a new directory (keys are never overwritten)"
fi
if command -v git >/dev/null 2>&1 &&
	[ "$(git -C "$PARENT" rev-parse --is-inside-work-tree 2>/dev/null || true)" = true ]; then
	die "$OUT is inside a git working tree: choose a directory outside any repository"
fi

# --- the tools ------------------------------------------------------------------

command -v "$OPENSSL" >/dev/null 2>&1 || die "openssl not found (set OPENSSL=/path/to/openssl)"
command -v "$KEYTOOL" >/dev/null 2>&1 || die "keytool not found: install a JDK (17 or newer), or set KEYTOOL"
"$KEYTOOL" -help >/dev/null 2>&1 || die "$KEYTOOL does not run"

# --- the passphrase ---------------------------------------------------------------

STTY_OFF=0
restore_tty() { if [ "$STTY_OFF" = 1 ]; then stty echo </dev/tty 2>/dev/null || true; STTY_OFF=0; fi; }

read_secret() { # PROMPT: sets SECRET
	printf '%s' "$1" >/dev/tty
	STTY_OFF=1
	stty -echo </dev/tty
	SECRET=
	IFS= read -r SECRET </dev/tty || SECRET=
	restore_tty
	printf '\n' >/dev/tty
}

if [ -n "${ANTUMBRA_KEYGEN_PASSPHRASE_FILE:-}" ]; then
	# The one-time key job (antumbra-keys.yml): the passphrase is a GitHub
	# secret, written by the job to a file only it can read, never echoed.
	[ -f "$ANTUMBRA_KEYGEN_PASSPHRASE_FILE" ] || die "no passphrase file at $ANTUMBRA_KEYGEN_PASSPHRASE_FILE"
	IFS= read -r PASSPHRASE <"$ANTUMBRA_KEYGEN_PASSPHRASE_FILE" || [ -n "${PASSPHRASE:-}" ] || PASSPHRASE=
	unset ANTUMBRA_KEYGEN_PASSPHRASE_FILE
elif [ -n "${ANTUMBRA_KEYGEN_TEST_PASSPHRASE:-}" ]; then
	say "TEST MODE: the passphrase comes from ANTUMBRA_KEYGEN_TEST_PASSPHRASE. Never use these keys."
	PASSPHRASE=$ANTUMBRA_KEYGEN_TEST_PASSPHRASE
	unset ANTUMBRA_KEYGEN_TEST_PASSPHRASE
else
	(: </dev/tty) 2>/dev/null || die "no terminal to ask for the passphrase: run this in a terminal"
	trap 'restore_tty' EXIT
	trap 'restore_tty; exit 130' INT TERM HUP
	say "The backup passphrase protects every private key in the backup file."
	say "Use 12 characters or more (a few random words are best); it is not stored anywhere."
	read_secret 'Backup passphrase: '
	PASSPHRASE=$SECRET
	read_secret 'The same passphrase again: '
	[ "$SECRET" = "$PASSPHRASE" ] || die "the two passphrases differ: nothing was made"
	SECRET=
fi
[ "${#PASSPHRASE}" -ge 12 ] || die "the passphrase is shorter than 12 characters: nothing was made"

# --- from here on, a failure removes everything written ---------------------------

DONE=0
cleanup() {
	restore_tty
	rm -rf "$OUT/.work" "$OUT/.verify"
	if [ "$DONE" != 1 ]; then
		rm -rf "$OUT/public" "$OUT/secrets" "$OUT/NEXT-STEPS.txt" "$OUT"/antumbra-keys-backup-*
		[ "$CREATED" != 1 ] || rmdir "$OUT" 2>/dev/null || true
		printf 'generate-keys: failed; nothing was kept in %s\n' "$OUT" >&2
	fi
}
trap 'cleanup' EXIT
trap 'exit 130' INT TERM HUP

if [ ! -d "$OUT" ]; then
	mkdir "$OUT"
	CREATED=1
fi
chmod 700 "$OUT"
W=$OUT/.work
DATE=$(date -u +%Y%m%d)
PRIV=$W/antumbra-keys-$DATE
mkdir -p "$PRIV/private" "$OUT/public" "$OUT/secrets"

sha256() { "$OPENSSL" dgst -sha256 -r "$1" | cut -d ' ' -f 1; }

# OpenSSL must do Ed25519, raw-input signatures and PBKDF2 (OpenSSL 3 does).
printf probe >"$W/probe.txt"
if ! { "$OPENSSL" genpkey -algorithm ed25519 -out "$W/probe.pem" 2>/dev/null &&
	"$OPENSSL" pkeyutl -sign -inkey "$W/probe.pem" -rawin -in "$W/probe.txt" -out "$W/probe.sig" 2>/dev/null &&
	"$OPENSSL" pkeyutl -verify -inkey "$W/probe.pem" -rawin -in "$W/probe.txt" -sigfile "$W/probe.sig" >/dev/null 2>&1 &&
	printf '%s\n' probe-pass | "$OPENSSL" enc -aes-256-cbc -pbkdf2 -iter 1000 -md sha256 -salt \
		-in "$W/probe.txt" -out "$W/probe.enc" -pass stdin 2>/dev/null; }; then
	die "$("$OPENSSL" version 2>/dev/null || echo openssl) cannot do Ed25519 or PBKDF2: use OpenSSL 3 (see --help)"
fi
rm -f "$W"/probe.*
say "openssl: $("$OPENSSL" version)"

# --- 1. the two keystores ---------------------------------------------------------

keystore() { # NAME ALIAS CN
	_pw=$("$OPENSSL" rand -hex 32)
	printf '%s' "$_pw" >"$PRIV/private/$1.p12.password"
	ANTUMBRA_KEYGEN_KS_PASS=$_pw "$KEYTOOL" -genkeypair -keystore "$PRIV/private/$1.p12" -storetype PKCS12 \
		-storepass:env ANTUMBRA_KEYGEN_KS_PASS -alias "$2" -keyalg RSA -keysize 4096 -sigalg SHA256withRSA \
		-validity "$VALIDITY_DAYS" -dname "CN=$3" -noprompt </dev/null >/dev/null 2>&1 ||
		die "keytool could not make the $1 keystore"
	ANTUMBRA_KEYGEN_KS_PASS=$_pw "$KEYTOOL" -exportcert -rfc -keystore "$PRIV/private/$1.p12" -storetype PKCS12 \
		-storepass:env ANTUMBRA_KEYGEN_KS_PASS -alias "$2" -file "$OUT/public/$1-cert.pem" </dev/null >/dev/null 2>&1 ||
		die "keytool could not export the $1 certificate"
	_pw=
	"$OPENSSL" x509 -in "$OUT/public/$1-cert.pem" -outform DER -out "$W/$1-cert.der" ||
		die "the $1 certificate cannot be read"
	say "made the $1 keystore (RSA 4096, alias $2, CN=$3)"
}
keystore app "$APP_ALIAS" 'Antumbra app'
keystore index "$INDEX_ALIAS" 'Antumbra repository'

# --- 2. the two Ed25519 key pairs ---------------------------------------------------

edkey() { # NAME
	"$OPENSSL" genpkey -algorithm ed25519 -out "$PRIV/private/$1-ed25519.pem" 2>/dev/null ||
		die "openssl could not make the $1 key"
	"$OPENSSL" pkey -in "$PRIV/private/$1-ed25519.pem" -pubout -out "$OUT/public/$1-ed25519.pub.pem" 2>/dev/null ||
		die "openssl could not write the $1 public key"
	# A signature made with the private key must verify with the public file.
	printf 'Antumbra %s key check\n' "$1" >"$W/check.txt"
	if ! { "$OPENSSL" pkeyutl -sign -inkey "$PRIV/private/$1-ed25519.pem" -rawin -in "$W/check.txt" -out "$W/check.sig" &&
		"$OPENSSL" pkeyutl -verify -pubin -inkey "$OUT/public/$1-ed25519.pub.pem" -rawin -in "$W/check.txt" \
			-sigfile "$W/check.sig" >/dev/null; }; then
		die "the $1 key does not verify"
	fi
	rm -f "$W/check.txt" "$W/check.sig"
	say "made the $1 key (Ed25519)"
}
edkey blocklist
edkey module

# The 32-byte Ed25519 public key in hex: the last 32 bytes of its DER form.
edhex() { "$OPENSSL" pkey -pubin -in "$OUT/public/$1-ed25519.pub.pem" -outform DER | tail -c 32 | od -An -tx1 | tr -d ' \n'; }
# Android's provisioning checksum: SHA-256 of the certificate, URL-safe base64, no padding.
dpc() { "$OPENSSL" dgst -sha256 -binary "$W/$1-cert.der" | "$OPENSSL" base64 -A | tr '+/' '-_' | tr -d '='; }

# --- 3. the public bundle -------------------------------------------------------------

{
	printf '# Antumbra signing keys: public values (made by generate-keys.sh on %s).\n' "$(date -u +%Y-%m-%d)"
	printf '# SHA-256 values are of the DER certificate, lowercase hex without colons.\n'
	printf 'APP_CERT_SHA256=%s\n' "$(sha256 "$W/app-cert.der")"
	printf 'APP_CERT_PROVISIONING_CHECKSUM=%s\n' "$(dpc app)"
	printf 'APP_KEY_ALIAS=%s\n' "$APP_ALIAS"
	printf 'INDEX_CERT_SHA256=%s\n' "$(sha256 "$W/index-cert.der")"
	printf 'INDEX_KEY_ALIAS=%s\n' "$INDEX_ALIAS"
	printf 'BLOCKLIST_ED25519_PUBLIC_HEX=%s\n' "$(edhex blocklist)"
	printf 'MODULE_ED25519_PUBLIC_HEX=%s\n' "$(edhex module)"
} >"$OUT/public/fingerprints.txt"

cat >"$OUT/public/README.md" <<'EOF'
# Antumbra's public signing keys

Made by `../generate-keys.sh` on the owner's computer (queue item REL3,
decision D5). Only public values are here; the private keys exist only as
GitHub secrets and in the owner's encrypted backup, kept outside GitHub.

| File | What it is for |
|---|---|
| `app-cert.pem` | The certificate of the app key (RSA 4096, alias `antumbra`, `CN=Antumbra app`). Welcome and the module's connectivity overlay are signed with it (APK Signature Scheme v2 and v3). A device-owner app can only be updated with the same key, so this certificate is Welcome's identity for good. |
| `index-cert.pem` | The certificate of the repository key (RSA 4096, alias `antumbra-index`, `CN=Antumbra repository`). It signs the app repository's index, F-Droid style; its SHA-256 is the repository fingerprint a client pins. |
| `blocklist-ed25519.pub.pem` | The DNS filter's block-list key (Ed25519, SubjectPublicKeyInfo PEM). The filter checks the list's signature with Go's `crypto/ed25519`. |
| `module-ed25519.pub.pem` | The module key (Ed25519). It signs each release's `SHA256SUMS` (signature in `SHA256SUMS.sig`, 64 raw bytes). |
| `fingerprints.txt` | `NAME=value` lines: `APP_CERT_SHA256` and `INDEX_CERT_SHA256` (SHA-256 of each DER certificate, lowercase hex), `APP_CERT_PROVISIONING_CHECKSUM` (the same digest in URL-safe base64 without padding, as Android's device-owner provisioning asks for it), the two key aliases, and each Ed25519 public key as 64 hex digits. `release/sign.sh` reads it to check every signature. |

Checking a release by hand (OpenSSL 3):

```sh
sha256sum -c SHA256SUMS
openssl pkeyutl -verify -pubin -inkey module-ed25519.pub.pem -rawin \
  -in SHA256SUMS -sigfile SHA256SUMS.sig
apksigner verify --print-certs antumbra-welcome-*.apk   # SHA-256 digest = APP_CERT_SHA256
```
EOF

# Nothing private in public/.
for f in "$OUT"/public/*; do
	if grep -q 'PRIVATE' "$f"; then die "public/$(basename "$f") holds private material"; fi
done
[ "$(find "$OUT/public" -type f | wc -l | tr -d ' ')" = 6 ] || die "public/ does not hold exactly the 6 expected files"

# --- 4. the GitHub secrets, one file each ------------------------------------------

S=$OUT/secrets
"$OPENSSL" base64 -A -in "$PRIV/private/app.p12" >"$S/ANTUMBRA_APP_KEYSTORE"
cp "$PRIV/private/app.p12.password" "$S/ANTUMBRA_APP_KEYSTORE_PASSWORD"
"$OPENSSL" base64 -A -in "$PRIV/private/index.p12" >"$S/ANTUMBRA_INDEX_KEYSTORE"
cp "$PRIV/private/index.p12.password" "$S/ANTUMBRA_INDEX_KEYSTORE_PASSWORD"
cp "$PRIV/private/blocklist-ed25519.pem" "$S/ANTUMBRA_BLOCKLIST_KEY"
cp "$PRIV/private/module-ed25519.pem" "$S/ANTUMBRA_MODULE_KEY"
say "wrote the 6 secret files"

# --- 5. the encrypted backup, and its check -------------------------------------------

cp -R "$OUT/public" "$PRIV/public"
cat >"$PRIV/RESTORE.txt" <<EOF
Antumbra signing keys, made $(date -u +%Y-%m-%d) by generate-keys.sh.

private/app.p12, private/index.p12      PKCS#12 keystores (aliases $APP_ALIAS, $INDEX_ALIAS)
private/*.p12.password                  their passwords (also the key passwords)
private/blocklist-ed25519.pem           Ed25519 private key (PKCS#8 PEM)
private/module-ed25519.pem              Ed25519 private key (PKCS#8 PEM)
public/                                 the public bundle
MANIFEST.sha256                         SHA-256 of every file here

The GitHub secrets: ANTUMBRA_APP_KEYSTORE is 'openssl base64 -A -in private/app.p12',
ANTUMBRA_INDEX_KEYSTORE the same for index.p12, the *_PASSWORD secrets are the
.password files, ANTUMBRA_BLOCKLIST_KEY and ANTUMBRA_MODULE_KEY the two PEM files.

Restore (OpenSSL 3; asks for the passphrase):
  openssl enc -d -aes-256-cbc -pbkdf2 -iter $ITER -md sha256 -in antumbra-keys-backup-$DATE.tar.enc -out keys.tar
  tar -xf keys.tar
  cd antumbra-keys-$DATE && sha256sum -c MANIFEST.sha256
EOF
(
	cd "$PRIV"
	find . -type f | sed 's|^\./||' | sort | while IFS= read -r f; do
		printf '%s  %s\n' "$(sha256 "$f")" "$f"
	done >"$W/manifest"
)
mv "$W/manifest" "$PRIV/MANIFEST.sha256"
BACKUP=$OUT/antumbra-keys-backup-$DATE.tar.enc
COPYFILE_DISABLE=1 tar -cf "$W/backup.tar" -C "$W" "antumbra-keys-$DATE"
printf '%s\n' "$PASSPHRASE" | "$OPENSSL" enc -aes-256-cbc -pbkdf2 -iter "$ITER" -md sha256 -salt \
	-in "$W/backup.tar" -out "$BACKUP" -pass stdin || die "the backup could not be encrypted"
printf '%s  %s\n' "$(sha256 "$BACKUP")" "$(basename "$BACKUP")" >"$BACKUP.sha256"
say "wrote the encrypted backup; checking it by decrypting it again"

V=$OUT/.verify
mkdir -p "$V"
printf '%s\n' "$PASSPHRASE" | "$OPENSSL" enc -d -aes-256-cbc -pbkdf2 -iter "$ITER" -md sha256 \
	-in "$BACKUP" -out "$V/backup.tar" -pass stdin 2>/dev/null || die "the backup does not decrypt"
PASSPHRASE=
tar -xf "$V/backup.tar" -C "$V" || die "the decrypted backup is not a tar archive"
n=0
while IFS= read -r line; do
	want=${line%%  *}
	f=${line#*  }
	[ -f "$V/antumbra-keys-$DATE/$f" ] || die "the backup lacks $f"
	[ "$(sha256 "$V/antumbra-keys-$DATE/$f")" = "$want" ] || die "the backup's $f differs"
	[ "$(sha256 "$PRIV/$f")" = "$want" ] || die "$f changed while it was backed up"
	n=$((n + 1))
done <"$PRIV/MANIFEST.sha256"
[ "$n" -ge 12 ] || die "the backup holds only $n files"
for s in ANTUMBRA_APP_KEYSTORE ANTUMBRA_INDEX_KEYSTORE; do
	case $s in *APP*) k=app ;; *) k=index ;; esac
	"$OPENSSL" base64 -d -A -in "$S/$s" -out "$V/$k.p12"
	[ "$(sha256 "$V/$k.p12")" = "$(sha256 "$V/antumbra-keys-$DATE/private/$k.p12")" ] ||
		die "secrets/$s does not match the backup"
done
say "the backup decrypts and all $n files match"

rm -rf "$W" "$V"
DONE=1

# --- 6. next steps ------------------------------------------------------------------

cat >"$OUT/NEXT-STEPS.txt" <<EOF
Antumbra signing keys: next steps

1. Add the six GitHub secrets. In the repository on GitHub, open
   Settings > Secrets and variables > Actions > New repository secret,
   once for each file in secrets/: the Name is the file's name and the
   Secret is the file's whole content (open it in a text editor, select
   all, copy, paste):

     ANTUMBRA_APP_KEYSTORE
     ANTUMBRA_APP_KEYSTORE_PASSWORD
     ANTUMBRA_INDEX_KEYSTORE
     ANTUMBRA_INDEX_KEYSTORE_PASSWORD
     ANTUMBRA_BLOCKLIST_KEY
     ANTUMBRA_MODULE_KEY

   With the GitHub CLI instead, from this folder, for each NAME:
     gh secret set NAME --repo <owner>/<repository> < secrets/NAME

2. Commit the public bundle: copy everything in public/ to
   antumbra/android/release/keys/public/ in the repository and commit it,
   or send the folder to be committed. It holds nothing private.

3. Keep the backup offline: copy $(basename "$BACKUP")
   and $(basename "$BACKUP").sha256 to two places
   outside GitHub (for example two USB drives kept apart). Write the
   passphrase down and keep it apart from the backup. Without both, the keys
   cannot be recovered, and Welcome can never be updated on a phone that
   has it as device owner.

4. Once the six secrets are in GitHub, delete the secrets/ folder:
     rm -r secrets
   (on a disk without encryption, a secure delete tool is better).

The next Antumbra preview run then signs; its summary says "signed".
EOF

say ""
say "Done. In $OUT:"
say "  public/        commit this (antumbra/android/release/keys/public/)"
say "  secrets/       add each file as a GitHub secret, then delete the folder"
say "  $(basename "$BACKUP")  keep offline, with the passphrase kept apart"
say ""
cat "$OUT/NEXT-STEPS.txt"
