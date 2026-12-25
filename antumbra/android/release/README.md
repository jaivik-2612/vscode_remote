# Releases

This directory holds the release tooling of Antumbra for Android:

- [The LineageOS check (REL1)](#the-lineageos-check-rel1): `lineage-check.py`.
- [Signing keys (REL3)](#signing-keys-rel3): `keys/generate-keys.sh`, the
  public keys in `keys/public/`, and `sign.sh`, which signs in CI.
- [The weekly preview (REL2)](#the-weekly-preview-rel2): the workflow
  `antumbra-preview.yml` and `preview.sh`.
- [The install script (REL5)](#the-install-script-rel5): `install-phone.sh`,
  rehearsed by the workflow `antumbra-rehearsal.yml`.
- [The release candidate (REL5, RC1)](#the-release-candidate-rel5-rc1): the
  workflow `antumbra-rc.yml` and `rc.sh`.

# The LineageOS check (REL1)

`lineage-check.py` mirrors the newest official LineageOS build for the
phone (`hotdog`, the OnePlus 7T Pro) and checks it statically: nothing is
flashed. The workflow `.github/workflows/antumbra-lineage.yml` runs it every
Saturday at 03:41 UTC, when started by hand, and on pushes that change this
directory. It is a separate workflow and never blocks `antumbra-android`.

A build that passes is "statically checked", never "tested on the phone".

## What it checks

| Step | What | Fails when |
|---|---|---|
| Sources | Download API v2 (`/api/v2/devices/hotdog/builds`: every file of a build with its SHA-256 and size); updater API v1 (the zips the phone's Updater sees: used when v2 cannot be reached, and cross-checked against v2); the wiki's device data (`current_branch`; a second source, reported) | any entry is malformed (a hash that is not 64 lowercase hex digits, a URL that is not HTTPS or names another file, a zip name of another device or date, a file listed twice); v1 and v2 disagree on a zip. Malformed v2 data never falls back to v1 |
| Pick | The newest build of `--version` (24.0, or a major version such as 24) by its build time | no build of that version: reported plainly ("no build yet"), exit 0 |
| Mirror | The zip and `build-manifest.xml`, each streamed over HTTPS (redirects too) and checked against the API's size and SHA-256; with `--with-images` also `boot.img`, `dtbo.img`, `vbmeta.img`, `recovery.img`, `super_empty.img`; `mirror/SHA256SUMS` | a size or hash differs: the file is deleted |
| Zip | `META-INF/com/android/metadata`: an A/B OTA (`ota-type=AB`, what Updater installs through update_engine); its SDK level accepted by the module's installer (`antumbra_api_gate` in `module/customize.sh`, read from the source: 36 or 37); SDK level, patch level and timestamp equal to the API's; `payload.bin` stored where the API's `ota_property_files` says; its SHA-256 and its metadata's equal to `payload_properties.txt` | any differs |
| Payload | The manifest (protobuf, parsed by the script): boot, dtbo, vbmeta, recovery, system, system_ext, product and vendor present; only full-OTA operations; the Tethering APEX (`com.android.tethering`, the Connectivity overlay's target) listed; the patch level | any missing |
| Images | system, system_ext, product and vendor rebuilt from the payload (REPLACE, REPLACE_BZ, REPLACE_XZ, ZERO, DISCARD; ZSTD with the `zstd` tool), each operation's and each image's SHA-256 checked, then read without mounting and without root: ext4 with `debugfs -c` (e2fsprogs), erofs with `fsck.erofs --extract` (erofs-utils) | a hash differs; an image is neither ext4 nor erofs |
| Module assumptions | `/system/bin/`: `iptables`, `ip6tables`, `iptables-restore`, `ip6tables-restore` (the firewall), `awk`, `toybox`, `sh`, `ip`, `settings`, `cmd`, `content`, `dumpsys`, `getprop`, each a file or a link that ends at one; `init.rc` runs `load_persist_props` in its own `on post-fs-data`; `netd.rc` starts `/system/bin/netd`; `/system/apex` holds the Tethering APEX; the product partition has `overlay/`; `ro.lineage.version` is set and `ro.product.device`, `ro.lineage.device` or `ro.product.vendor.device` is `hotdog` (the installer's tests) | any missing |
| AOSP (`--compare-aosp`) | From `build-manifest.xml`: `system/netd`, `packages/modules/Connectivity`, `packages/modules/NetworkStack`, `external/iptables`, `system/core` against the AOSP tag the same manifest names (`android-17.0.0_r1` for 24.0): LineageOS's own commits (subjects only) and the files they change, with git partial clones over HTTPS | git cannot fetch a project |

`--no-download` reads only metadata: the APIs, the wiki, `build-manifest.xml`
(checked), and by HTTP range the zip's OTA metadata, `payload_properties.txt`
and the payload's manifest, checked against `METADATA_HASH`. The zip's own
SHA-256 and the images are then not checked, and the report says so.

Exit status: 0 passed, or no build of that version yet; 1 a check failed;
2 a source unreachable or malformed (nothing from it is used).

### Why the script parses the payload itself

A full OTA's `payload.bin` is a short header, a protobuf manifest and
compressed blocks. Reading it takes about 200 lines of standard-library
Python (varints, `lzma`, `bz2`) that check every operation's and every
image's SHA-256 and refuse delta operations, with each result in the
report. A pinned `payload-dumper-go` release would be a second binary to
download, verify by SHA-256 and keep current, for the same work; REL6
stages it only for people who extract images by hand.

## Running it

```sh
# metadata only, a few seconds:
python3 -I antumbra/android/release/lineage-check.py --no-download --out /tmp/lineage
# the full check (about 1.2 GB downloaded; needs e2fsprogs, and erofs-utils
# for an erofs image; about 3 GB free for the largest image):
python3 -I antumbra/android/release/lineage-check.py --compare-aosp --out /tmp/lineage
# a zip already downloaded (checked against the API's SHA-256 first):
python3 -I antumbra/android/release/lineage-check.py --zip lineage-24.0-...-hotdog-signed.zip --out /tmp/lineage
```

Output in `--out`: `report.json` (every source, the latest build per
version, the files and their SHA-256, each check, the payload's partitions
and APEXes, the build properties, the AOSP comparison), `summary.md`,
`system-files.txt` (the system image's file list) and `mirror/`.

Tests (no network; the end-to-end cases build a small OTA zip with
`mke2fs -d` and `mkfs.erofs`, and skip without them):

```sh
cd antumbra/android/release/tests && python3 -B -m unittest -v test_lineage_check
```

## Where the mirrored build is

Each run of *Antumbra LineageOS check* keeps an artifact
`antumbra-lineage-<run number>` for 90 days: `report.json`, `summary.md`,
`system-files.txt`, `build-manifest.xml` and `SHA256SUMS`. The weekly run
(or a manual run with *mirror*) also keeps `antumbra-lineage-mirror-<run
number>`: the zip, the boot, dtbo, vbmeta, recovery and super_empty images,
`build-manifest.xml` and `SHA256SUMS`, uploaded only when every check
passed. The zip's SHA-256 is the one LineageOS's download API lists, and
`sha256sum -c SHA256SUMS` checks the files after download.

Limits: 90 days is GitHub's longest retention, so REL6 re-stages the files
the install needs. The mirror is about 1.5 GB and counts against the
account's Actions storage; when GitHub refuses the upload, the job warns
and the checks stand. LineageOS keeps only the last few builds on its
servers.

# The install files (REL6)

`stage.py` stages every file the install runbook (`../docs/install.md`)
needs, each with its SHA-256, so that none of them depends on an artifact
that has expired or a build that LineageOS no longer serves. The workflow
`.github/workflows/antumbra-stage.yml` (*Antumbra install files*) runs it on
the 3rd of each month at 05:23 UTC, by hand, and on pushes that change
`stage.py`, `stage.json`, their tests or the workflow. GitHub runs schedules
and *Run workflow* only for a workflow on the default branch; until the file
is there, a push that changes the stage (a new pin, say) is what re-stages
the files. It is a separate workflow and never blocks anything.

| Files | Version | Source | SHA-256 | Mirrored |
|---|---|---|---|---|
| LineageOS zip, `boot.img`, `dtbo.img`, `vbmeta.img`, `recovery.img`, `build-manifest.xml` | the build of the newest REL1 report that passed a full check | LineageOS's download API v2 | the API's, through REL1's report | yes |
| `antumbra-module-<version>.zip`, Welcome (`antumbra-welcome-debug.apk`) | the newest successful `antumbra-android.yml` run on the branch | that run's artifacts (kept 5 days) | computed when staged | yes |
| `Magisk-v31.0.apk` | v31.0 | its GitHub release | pinned in `stage.json`: the release publishes none, so it was computed from the release download on 2026-12-07 | yes (GPL-3.0; source: the v31.0 tag) |
| `payload-dumper-go_2.1.0_{windows_amd64,linux_amd64,darwin_arm64}.tar.gz` | 2.1.0 | its GitHub release | pinned, and compared with the release's own checksums file at every stage | yes (Apache-2.0) |
| `platform-tools_r37.0.3-{win,linux,darwin}.zip` | r37.0.3 | `dl.google.com` | pinned: computed from Google's download, whose size and SHA-1 equal Google's SDK repository listing | **no** (Android SDK licence) |
| The latest OxygenOS 12 full package (11.F.22), for HD1911, the model installed (no other model's packages, and no OxygenOS 11 rollback: OxygenOS 12 is the base) | | OnePlus's OTA download server | URL, size, MD5 and SHA-256 recorded (2026-12-11) | **no** (proprietary firmware) |

The rule: the project never redistributes proprietary firmware or files
under a licence that forbids it. `stage.json` marks each row
`redistributable` and `mirror`, and a row with `mirror: true` that is not
redistributable makes the whole manifest malformed. OnePlus's and Google's
files are listed with their official URL, size and SHA-256 only; the
runbook tells the owner to download them from there and compare.

What a stage does:

- *mirror: true*: streamed over HTTPS (redirects too, never away from
  HTTPS) into `OUT/files/`, kept only when the size and SHA-256 equal the
  pinned ones; otherwise the file is deleted and the stage fails. Where a
  publisher has a checksums file (`checksums_url`), its line for the file
  must give the same SHA-256.
- *mirror: false*: a one-byte range request checks that the URL answers
  with the pinned size; nothing more is read. `--verify-all` downloads it to
  a temporary directory, checks its SHA-256 (and the SHA-1 Google lists),
  and deletes it.
- *todo*: a row whose URL or hash is not known. It carries no URL and no
  hash (a manifest that gives one fails), and the stage is then
  `incomplete`. A hash is never guessed or copied from a third party: an
  OxygenOS package's SHA-256 is to be computed from OnePlus's own download
  and recorded with the MD5 OnePlus publishes.
- the LineageOS rows come from REL1's `report.json`, used only when its
  status is `pass` from a full check (the zip was downloaded and checked);
  otherwise, or with no report, they are `missing` and the stage is
  `incomplete`. A malformed report fails closed.

Output in `--out`: `STAGE.md` (the table the runbook points to),
`stage-report.json`, `SHA256SUMS-official` (the listed-only files) and
`files/` with the mirrored files and their `SHA256SUMS`. Exit status: 0
pass; 1 a check failed; 2 the manifest, the report or the arguments are
malformed (nothing fetched); 3 incomplete. The workflow fails on 1 and 2
and warns on 3; it uploads `antumbra-stage-<run number>` (everything, about
1.5 GB, only verified files) and `antumbra-stage-report-<run number>` (the
same without `files/`), both for 90 days. When GitHub refuses the large
upload (storage quota), the job warns and the checks stand.

```sh
# metadata only: every URL checked, nothing downloaded (exit 3, incomplete):
python3 -I antumbra/android/release/stage.py --no-download \
    --lineage-report /tmp/lineage/report.json --out /tmp/stage
# the small files only (Magisk, payload-dumper-go, vbmeta, the manifest):
python3 -I antumbra/android/release/stage.py --max-size 20000000 \
    --lineage-report /tmp/lineage/report.json --out /tmp/stage
# the whole stage, as the workflow runs it:
python3 -I antumbra/android/release/stage.py --lineage-report report.json \
    --module antumbra-module-0.1.0.zip --welcome app-debug.apk \
    --build-run 61 --build-commit <commit> --out /tmp/stage
```

Tests (no network; fixtures in `tests/fixtures/stage/`):

```sh
cd antumbra/android/release/tests && python3 -B -m unittest -v test_stage
```

Updating a pin: download the new version from its official URL, compute
its SHA-256 (and compare it with any checksum the publisher gives), and
change `stage.json`'s row and `install.md`'s file table in the same commit.
Filling an OxygenOS row: replace its `todo` with `name`, `url` (OnePlus's
HTTPS download), `size`, `sha256` and `md5`, all from OnePlus's own page
and download.

# Signing keys (REL3)

Decision D5: Antumbra has four keys of its own. They are made once, by the
owner, on the owner's own computer; the private halves go into GitHub
secrets and into one encrypted backup that the owner keeps outside GitHub.
Nobody else, and no assistant, ever sees them.

| Key | Kind | Signs | GitHub secrets |
|---|---|---|---|
| app | PKCS#12 keystore, alias `antumbra`, RSA 4096, 30 years, `CN=Antumbra app` | Welcome and the module's connectivity overlay (APK Signature Scheme v2 and v3) | `ANTUMBRA_APP_KEYSTORE` (base64), `ANTUMBRA_APP_KEYSTORE_PASSWORD` |
| index | PKCS#12 keystore, alias `antumbra-index`, RSA 4096, 30 years, `CN=Antumbra repository` | the app repository's index, F-Droid style (APP items) | `ANTUMBRA_INDEX_KEYSTORE` (base64), `ANTUMBRA_INDEX_KEYSTORE_PASSWORD` |
| blocklist | Ed25519 | the DNS filter's block list (DNS2), checked on the phone with Go's `crypto/ed25519` | `ANTUMBRA_BLOCKLIST_KEY` (PEM) |
| module | Ed25519 | each release's `SHA256SUMS` (`SHA256SUMS.sig`, checked with `openssl pkeyutl -verify -rawin`) | `ANTUMBRA_MODULE_KEY` (PEM) |

Why RSA 4096 for the two keystores: apksigner and Android accept RSA and
EC (P-256 and up) for v2 and v3 signatures, and F-Droid's index signing
uses RSA by default. RSA signatures (PKCS#1 v1.5) are deterministic, so the
same key gives the same signed APK and the module zip stays reproducible
(`build-module.sh` relies on this); ECDSA signatures are randomised. 4096
bits gives a margin for a key that can never be replaced: a device-owner
app can only be updated with the key it was installed with.

## Making the keys (the owner, once)

On your own computer (Linux, WSL or macOS), with OpenSSL 3 and a JDK
(for `keytool`), outside any git repository:

```sh
sh antumbra/android/release/keys/generate-keys.sh ~/antumbra-keys
```

It asks twice for a backup passphrase (nothing shows as you type; 12
characters or more, a few random words are best) and makes everything in
`~/antumbra-keys`. On macOS, whose own `openssl` is LibreSSL, install
OpenSSL 3 (`brew install openssl@3`) and put
`OPENSSL="$(brew --prefix openssl@3)/bin/openssl"` before the command. It
refuses a folder that already holds something, or one inside a git
repository, and never prints a private key or password. Then:

1. **Add the six secrets.** On GitHub, in the repository: *Settings >
   Secrets and variables > Actions > New repository secret*, once per file
   in `~/antumbra-keys/secrets/`: the file's name is the secret's name and
   its whole content the secret's value (or `gh secret set NAME --repo
   <owner>/<repository> < secrets/NAME`).
2. **Commit the public keys.** Copy `~/antumbra-keys/public/` over
   `antumbra/android/release/keys/public/` and commit it (or send it to be
   committed). It holds certificates, public keys and fingerprints only.
3. **Keep the backup offline.** `antumbra-keys-backup-<date>.tar.enc` (and
   its `.sha256`) on two drives kept apart; the passphrase written down and
   kept apart from them. The script has already decrypted it once and
   compared every file.
4. **Delete `~/antumbra-keys/secrets/`** once the six secrets are in
   GitHub.

`NEXT-STEPS.txt` in the folder repeats these steps. To restore from the
backup (it asks for the passphrase):

```sh
openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 \
  -in antumbra-keys-backup-<date>.tar.enc -out keys.tar
tar -xf keys.tar && cd antumbra-keys-<date> && sha256sum -c MANIFEST.sha256
```

`keys/.gitignore` keeps keystores, private PEM files, password files and
the backup out of the repository as a second guard.

## Making the keys on GitHub (option B: no computer needed)

The owner chose this on 12 Dec 2026. `.github/workflows/antumbra-keys.yml`
runs `generate-keys.sh` once on a GitHub runner, stores the six secrets
itself and keeps the encrypted backup as an artifact for one day. Nobody
sees a private key. All of it is done from a phone's browser:

1. **The passphrase.** Make a passphrase of 20 characters or more (six
   random words from a password manager's generator are best) and save it
   in the password manager: it is the only way to open the backup. Add it
   as the repository secret `ANTUMBRA_KEY_BACKUP_PASSPHRASE`.
2. **The token.** *Settings > Developer settings > Personal access tokens >
   Fine-grained tokens > Generate new token*: expiry the next day (Custom),
   repository access *Only select repositories*, this repository only,
   repository permission *Secrets: Read and write* (Metadata: read-only is
   added by itself), nothing else. Add it as the repository secret
   `ANTUMBRA_SECRETS_TOKEN`.
3. **Go.** `keys/start` set to `go=yes` and committed starts the job. It
   refuses if a key secret already exists (keys are never replaced).
4. **Afterwards.** From the run's page: download *antumbra-keys-backup*
   and keep it in two places outside GitHub, then delete the artifact;
   delete the token; delete the two secrets `ANTUMBRA_SECRETS_TOKEN` and
   `ANTUMBRA_KEY_BACKUP_PASSPHRASE`. The public bundle
   (*antumbra-keys-public*, kept 7 days) is committed to `keys/public/`,
   and `keys/start` goes back to `go=no`.

The repository is public: so are the run's logs and, for that day, its
artifacts. The logs show only public values; the backup is encrypted
(AES-256, PBKDF2 with 600000 iterations), which is why the passphrase
must be long and random, and why the artifact is deleted once downloaded.

## Signing in CI: `sign.sh`

Workflows run `sign.sh` with the app keystore, its password and the module
key in the environment of the signing steps only (never on a command line
or in a log). It writes the keys to a private temporary folder, removes
them on exit, and checks every key against the committed public bundle
before using it:

| Command | What it does |
|---|---|
| `sign.sh apk IN.apk OUT/` | Welcome: `antumbra-welcome-<version>.apk`, signed with the app key (v2 and v3), then checked: one signer, whose certificate's SHA-256 is `APP_CERT_SHA256` |
| `sign.sh module IN.zip OUT/` | The module: its overlay APK signed again with the app key instead of the build's one-off key, the module's own `SHA256SUMS` updated and checked, the zip written again as `build-module.sh` writes it (reproducible) |
| `sign.sh sums OUT/` | `SHA256SUMS` over every file, signed with the module key (`SHA256SUMS.sig`) |
| `sign.sh verify OUT/ [--require-signed]` | Every checksum and signature against `keys/public/`; every file must be listed |
| `sign.sh mode` | `signed` or `unsigned preview` |

**Without the secrets** everything is still built, and labelled: each file
is named `...-unsigned-preview...`, `UNSIGNED-PREVIEW.txt` says what that
means, `SHA256SUMS` is not signed, and `verify` reports "unsigned
preview" (with `--require-signed`, the release gate's setting, it fails).
Welcome's unsigned APK cannot be installed as it is. With only some of the
three secrets, or keys that do not match the committed public keys, it
stops: a half-configured release passes as neither.

Welcome can also be signed by Gradle (`assembleRelease`) with
`ANTUMBRA_RELEASE_KEYSTORE` (a path) and `ANTUMBRA_RELEASE_KEYSTORE_PASSWORD`
in the environment; without them the release APK is unsigned, as before,
and the debug build never changes.

Tests (throwaway keys made in the test; openssl, keytool, zip and the
Android build-tools 36.0.0):

```sh
cd antumbra/android/release/tests && python3 -B -m unittest -v test_keys test_sign
```

# The weekly preview (REL2)

Once a week the workflow *Antumbra preview*
(`.github/workflows/antumbra-preview.yml`) puts together the files a person
would install, from the newest build that passed: the module zip and the
Welcome APK, with checksums and a record of where they came from. It is a
separate workflow and never blocks *Antumbra Android*.

It runs on Wednesdays at 02:37 UTC, when started by hand (*Actions >
Antumbra preview > Run workflow*), and on pushes to the branch that change
this directory or the workflow. GitHub starts scheduled runs, and offers
*Run workflow*, only for workflows on the repository's default branch, so
the weekly run begins once the file is there; until then a push here
starts it.

What a run does:

1. Finds the newest successful *Antumbra Android* run on the branch, of a
   commit still on it, as the test bench does (`preview.sh find-build`),
   and downloads its module zip. Those files are kept for 5 days: when the
   newest build is older, there is no preview that week and the summary
   says why (any change under `antumbra/android/` starts a new build).
2. Builds Welcome's release APK (unsigned) from that same commit.
3. Runs the release tooling's tests and shellcheck.
4. Writes `PROVENANCE.txt`: the commits, both runs, the inputs' SHA-256,
   the tool versions, and whether it is signed.
5. Signs with `sign.sh` when the three signing secrets are set (Welcome and
   the overlay with the app key, `SHA256SUMS` with the module key);
   otherwise labels every file "unsigned preview". The secrets are only in
   that step's environment. Then checks everything again with the public
   keys alone.
6. Asks GitHub for a build attestation of every file
   (`actions/attest-build-provenance`, pinned by commit); when that fails
   the preview still stands and the summary says so.
7. Uploads the artifact **`antumbra-preview-<date>`**, kept 90 days, and
   writes the summary: signed or **UNSIGNED PREVIEW**, the source run, each
   file with its size and SHA-256, and the checks.

The artifact holds `antumbra-welcome-<version>.apk`,
`antumbra-module-<version>.zip`, `PROVENANCE.txt`, `SHA256SUMS` and
`SHA256SUMS.sig` (signed), or the same names with `-unsigned-preview` and
`UNSIGNED-PREVIEW.txt` (unsigned). After download:

```sh
sha256sum -c SHA256SUMS
openssl pkeyutl -verify -pubin -inkey antumbra/android/release/keys/public/module-ed25519.pub.pem \
  -rawin -in SHA256SUMS -sigfile SHA256SUMS.sig        # signed previews
gh attestation verify antumbra-welcome-*.apk --repo <owner>/<repository>   # when attested
```

A preview is "tested on the Android 16 emulator" through the build it came
from, never "tested on the phone". Until the keys exist (REL3) every
preview is unsigned and says so; an unsigned Welcome APK cannot be
installed as it is (the *Antumbra Android* run's debug APK is the one for
testing).

Tests: `cd antumbra/android/release/tests && python3 -B -m unittest -v test_preview`
(a stand-in `gh` and jq; no network).

# The install script (REL5)

`install-phone.sh` does the install runbook's sections 7 and 8
(`../docs/install.md`) from the owner's computer, once LineageOS and Magisk
are on the phone: it checks the module zip and the Welcome APK against
`SHA256SUMS` and/or `STAGE.md` (and `SHA256SUMS.sig` against
`keys/public/module-ed25519.pub.pem` when there is one), checks the phone
(`hotdog`, API 36 or 37, Magisk v31.0, no SIM, no account), installs the
module with `magisk --install-module`, restarts, checks
`antumbra.fw.armed`, installs Welcome and makes it the device owner. Each
step prints its command and its expected result; the first failed check
stops it. It never uses fastboot, never touches the bootloader and sends
nothing over the network.

```sh
bash antumbra/android/release/install-phone.sh --dry-run \
    --module antumbra-module-<version>.zip --welcome <Welcome APK> --sums SHA256SUMS
```

Decision D9 (release or testOnly Welcome) is decided: testOnly
(2026-12-09). The script's switch is the line `WELCOME_BUILD=testonly`
under `DECISION D9` at its top, or `--welcome-build` for one run.
`--emulator` installs on the CI emulator the way CI does
(`build-module.sh --emulator --zip`).

The workflow *Antumbra install rehearsal* (`antumbra-rehearsal.yml`) runs
the script three times, each on a freshly booted Android 17 emulator (as
*Antumbra Android*'s Android 17 job boots it), with the newest successful
build's module and Welcome, and checks after each that the firewall is
live with a matching `antumbra.fw.armed` and Welcome is the device owner
(`../ci/rehearse-install.sh`). CI's Welcome is the debug build, which is
testOnly, so the rehearsal runs `--welcome-build testonly`; the release
path is covered by the tests. It never blocks *Antumbra Android*.

Tests (a fake adb; OpenSSL 3 for the signature cases):

```sh
cd antumbra/android/release/tests && python3 -B -m unittest -v test_install_phone
```

# The release candidate (REL5, RC1)

Antumbra for the OnePlus 7T Pro is official LineageOS 24.0, Magisk, the
Antumbra module and Welcome as device owner; there is no Antumbra system
image (that is Stage 2, `../docs/design.md`, section 10). The release
candidate is one folder with Antumbra's part of the install:

| File | What it is |
|---|---|
| `antumbra-module-<version>.zip` | the module, from the newest successful *Antumbra Android* run |
| `antumbra-welcome-<version>-testonly.apk` | Welcome's `phone` build: the release build (minified, signed with the app key) marked testOnly, decision D9 |
| `install-phone.sh`, `install.md` | the install, from the same commit |
| `stage.json` | the other files the install needs, checked by the stage (REL6), never copied here |
| `READ-ME-FIRST.txt` | what to check first and the command for sections 7 and 8 |
| `SHA256SUMS`, `SHA256SUMS.sig` | every file, signed with the module key |
| `PROVENANCE.txt` | commits, runs, inputs' SHA-256 and tool versions |

The workflow *Antumbra release candidate* (`antumbra-rc.yml`) builds it:
by hand, or on a push that changes `rc.sh`, `module/module.prop` or the
workflow. The version is `module.prop`'s, which must equal Welcome's
`versionName` and look like `1.2.3` or `1.2.3-rc.4` (`rc.sh version`); the
module zip must carry it too. Signing is `sign.sh`'s, as in the preview:
without the secrets every file is labelled "unsigned preview" and the
summary says that it is **not yet a release candidate** (Welcome cannot be
installed unsigned). The summary names the newest passing install
rehearsal. Artifact `antumbra-rc-<version>-<run number>`, kept 90 days.
Nothing here flashes, tags or publishes a GitHub release (decision D6).

The install script reads the module key from the person's own checkout
(`ANTUMBRA_PUBLIC_KEYS=<checkout>/antumbra/android/release/keys/public`),
never from the folder it checks, so a removed `SHA256SUMS.sig` is refused
once the key is committed.

Welcome's `phone` build on its own:

```sh
cd antumbra/android/welcome && ./gradlew assemblePhone
# app/build/outputs/apk/phone/app-phone-unsigned.apk, versionName <version>-testonly
```

Tests:

```sh
cd antumbra/android/release/tests && python3 -B -m unittest -v test_rc
```
