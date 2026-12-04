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
