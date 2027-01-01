#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Antumbra: check the official LineageOS builds for the phone (queue item REL1).

Reads LineageOS's download API for a device (default hotdog, the OnePlus 7T
Pro), picks the newest build of one LineageOS version (default 24.0),
mirrors it with its build-manifest.xml and checks it statically, without
flashing anything:

  sources   the download API v2 (the build list with every file's SHA-256),
            the v1 updater API (the same zips, as the phone's Updater sees
            them; also the fallback when v2 is unavailable) and the wiki's
            device data (the current branch). v1 and v2 must agree on every
            zip both list. Malformed data from any source fails closed.
  mirror    the zip and build-manifest.xml (and, with --with-images, boot,
            dtbo, vbmeta, recovery and super_empty), each checked against
            the SHA-256 and size the API lists; a mismatch deletes the file
            and fails. Downloads are HTTPS only, redirects included.
  zip       the OTA metadata (A/B, SDK level, patch level, timestamp) against
            the API and the module's installer gate; payload.bin's hash
            against payload_properties.txt; the payload manifest (a small
            protobuf, parsed here) for its partitions and APEXes.
  images    system, system_ext, product and vendor are rebuilt from the
            payload (full OTA operations only: REPLACE, REPLACE_BZ,
            REPLACE_XZ, ZERO, DISCARD; ZSTD through the zstd tool), every
            operation's and every image's SHA-256 checked, then read without
            mounting: ext4 with e2fsprogs' debugfs, erofs with erofs-utils'
            fsck.erofs --extract. No root needed.
  checks    what the module and the firewall rely on: /system/bin's
            iptables, ip6tables, iptables-restore, ip6tables-restore, awk,
            toybox, sh, ip, settings, cmd, content, dumpsys, getprop; init.rc
            loading persistent properties in its own `on post-fs-data`;
            netd's init file; the Tethering APEX (the Connectivity overlay's
            target) and the product partition's overlay directory; the build
            properties the installer reads (ro.lineage.version, a device
            property that is hotdog, ro.build.version.sdk).
  aosp      with --compare-aosp, the build manifest's netd, Connectivity,
            NetworkStack, iptables and system/core against AOSP's tag that
            the same manifest names: LineageOS's own commits and the files
            they change (git, partial clones over HTTPS).

With --no-download only metadata is fetched: the APIs, the wiki data,
build-manifest.xml (checked) and the payload's metadata, read by HTTP range
from the zip and checked against payload_properties.txt's METADATA_HASH
(the zip's own SHA-256 cannot be checked without the whole zip, and the
report says so). Writes report.json and summary.md to --out.

Exit status: 0 the checks passed, or no build of that version exists yet
(the report says so plainly); 1 a check failed (a checksum, a missing
file, an assumption that no longer holds); 2 a source was malformed or
unreachable, or the arguments were wrong. Python 3 standard library only;
run it with python3 -I.
"""

import argparse
import base64
import bz2
import datetime
import hashlib
import json
import lzma
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
import zipfile

V2_URL = "https://download.lineageos.org/api/v2/devices/{device}/builds"
V1_URL = "https://download.lineageos.org/api/v1/{device}/nightly/0"
WIKI_URL = "https://raw.githubusercontent.com/LineageOS/lineage_wiki/main/_data/devices/{device}.yml"
AOSP_GIT = "https://android.googlesource.com/"
LINEAGE_GIT = "https://github.com/"

HERE = os.path.dirname(os.path.abspath(__file__))
MODULE_DIR = os.path.join(HERE, "..", "module")

API_LIMIT = 4 << 20          # an API answer above 4 MiB is not the build list
META_LIMIT = 16 << 20        # build-manifest.xml, payload metadata
CHUNK = 1 << 20
TIMEOUT = 60

# What the module and the firewall run from /system/bin (module/lib,
# module/*.sh, firewall/antumbra-fw). Each must be present on the image,
# as a file or as a link to one.
SYSTEM_BIN = [
    ("iptables", "the firewall's IPv4 rules (firewall/antumbra-fw)"),
    ("ip6tables", "the firewall's IPv6 rules"),
    ("iptables-restore", "the firewall's atomic IPv4 commit (iptables-restore --noflush)"),
    ("ip6tables-restore", "the firewall's atomic IPv6 commit"),
    ("awk", "the cell radio's call-log match (cell_match17)"),
    ("toybox", "nc -U to tor's control socket, pidof, timeout"),
    ("sh", "every boot script"),
    ("ip", "addresses and routes"),
    ("settings", "radio and network settings"),
    ("cmd", "Wi-Fi, connectivity and package commands"),
    ("content", "the call log (MOD15)"),
    ("dumpsys", "Telecom and telephony state"),
    ("getprop", "build and runtime properties"),
]
# Partitions rebuilt from the payload and read; build.prop's place in each.
PARTITIONS = {
    "system": "/system/build.prop",
    "system_ext": "/etc/build.prop",
    "product": "/etc/build.prop",
    "vendor": "/build.prop",
}
# Partitions an install and an update need in the payload.
PAYLOAD_REQUIRED = ["boot", "dtbo", "vbmeta", "recovery", "system", "system_ext", "product", "vendor"]
# Projects of the build manifest compared with AOSP: path -> AOSP project.
AOSP_PROJECTS = {
    "system/netd": "platform/system/netd",
    "packages/modules/Connectivity": "platform/packages/modules/Connectivity",
    "packages/modules/NetworkStack": "platform/packages/modules/NetworkStack",
    "external/iptables": "platform/external/iptables",
    "system/core": "platform/system/core",
}
PROPS = ["ro.lineage.version", "ro.lineage.device", "ro.lineage.build.version", "ro.product.device",
         "ro.product.system.device", "ro.product.vendor.device", "ro.product.product.device",
         "ro.build.version.sdk", "ro.build.version.release", "ro.build.version.security_patch", "ro.build.type"]

SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
SAFE_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,200}$")
VERSION_RE = re.compile(r"^\d{1,3}\.\d{1,3}$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")


class SourceError(Exception):
    """A source is unreachable or its data malformed: exit 2, nothing trusted."""


class CheckFailed(Exception):
    """A file or an assumption failed a check: exit 1."""


# --------------------------------------------------------------------------
# HTTPS only


class _HttpsOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urllib.parse.urlsplit(newurl).scheme != "https":
            raise SourceError(f"refused a redirect away from HTTPS: {newurl}")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


_OPENER = urllib.request.build_opener(_HttpsOnly())


def _https(url):
    if urllib.parse.urlsplit(url).scheme != "https":
        raise SourceError(f"not an HTTPS URL: {url}")
    return url


def _open(url, headers=None):
    req = urllib.request.Request(_https(url), headers={"User-Agent": "antumbra-lineage-check", **(headers or {})})
    try:
        return _OPENER.open(req, timeout=TIMEOUT)
    except urllib.error.HTTPError as e:
        raise SourceError(f"{url}: HTTP {e.code}") from None
    except (urllib.error.URLError, OSError) as e:
        raise SourceError(f"{url}: {getattr(e, 'reason', e)}") from None


def fetch(url, limit):
    with _open(url) as r:
        data = r.read(limit + 1)
    if len(data) > limit:
        raise SourceError(f"{url}: more than {limit} bytes")
    return data


def fetch_range(url, start, length):
    with _open(url, {"Range": f"bytes={start}-{start + length - 1}"}) as r:
        if r.status != 206:
            raise SourceError(f"{url}: the server did not answer the range request (HTTP {r.status})")
        data = r.read(length + 1)
    if len(data) != length:
        raise SourceError(f"{url}: range answer of {len(data)} bytes, {length} asked")
    return data


def download(url, dest, sha256, size):
    """Stream url to dest; fail closed (file removed) unless size and SHA-256 match."""
    tmp = dest + ".part"
    h = hashlib.sha256()
    n = 0
    try:
        with _open(url) as r, open(tmp, "wb") as f:
            while True:
                b = r.read(CHUNK)
                if not b:
                    break
                n += len(b)
                if n > size:
                    raise CheckFailed(f"{os.path.basename(dest)}: larger than the {size} bytes the API lists")
                h.update(b)
                f.write(b)
        if n != size:
            raise CheckFailed(f"{os.path.basename(dest)}: {n} bytes, the API lists {size}")
        if h.hexdigest() != sha256:
            raise CheckFailed(f"{os.path.basename(dest)}: SHA-256 {h.hexdigest()} is not the API's {sha256}")
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise
    os.replace(tmp, dest)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(CHUNK), b""):
            h.update(b)
    return h.hexdigest()


def verify_file(path, sha256, size):
    """A local copy of a build file: fail closed unless size and SHA-256 match."""
    st = os.stat(path)
    if st.st_size != size:
        raise CheckFailed(f"{os.path.basename(path)}: {st.st_size} bytes, the API lists {size}")
    got = sha256_file(path)
    if got != sha256:
        raise CheckFailed(f"{os.path.basename(path)}: SHA-256 {got} is not the API's {sha256}")


# --------------------------------------------------------------------------
# The download API and the wiki


def _need(cond, what):
    if not cond:
        raise SourceError(f"malformed API data: {what}")


def _file_entry(f, where):
    _need(isinstance(f, dict), f"{where}: a file is not an object")
    name, url, sha, size = f.get("filename"), f.get("url"), f.get("sha256"), f.get("size")
    _need(isinstance(name, str) and SAFE_NAME.match(name), f"{where}: bad filename {name!r}")
    _need(isinstance(url, str) and url.startswith("https://") and url.rsplit("/", 1)[-1] == name,
          f"{where}: {name}: bad url {url!r}")
    _need(isinstance(sha, str) and SHA256_RE.match(sha), f"{where}: {name}: bad sha256 {sha!r}")
    _need(isinstance(size, int) and not isinstance(size, bool) and size > 0, f"{where}: {name}: bad size {size!r}")
    return {"filename": name, "url": url, "sha256": sha, "size": size}


def _zip_name(device, version):
    return re.compile(r"^lineage-" + re.escape(version) + r"-(\d{8})-([a-z]+)-" + re.escape(device) +
                      r"-signed\.zip$")


def parse_v2(data, device):
    """The v2 build list -> [build]; any malformed entry fails the whole list."""
    _need(isinstance(data, list), "the build list is not a list")
    builds = []
    for i, b in enumerate(data):
        where = f"build {i}"
        _need(isinstance(b, dict), f"{where} is not an object")
        version, date, dt, files = b.get("version"), b.get("date"), b.get("datetime"), b.get("files")
        _need(isinstance(version, str) and VERSION_RE.match(version), f"{where}: bad version {version!r}")
        _need(isinstance(date, str) and DATE_RE.match(date), f"{where}: bad date {date!r}")
        _need(isinstance(dt, int) and not isinstance(dt, bool) and dt > 0, f"{where}: bad datetime {dt!r}")
        _need(isinstance(files, list) and files, f"{where}: no files")
        entries = [_file_entry(f, where) for f in files]
        names = [e["filename"] for e in entries]
        _need(len(set(names)) == len(names), f"{where}: a file is listed twice")
        pat = _zip_name(device, version)
        zips = [(e, f) for e, f in zip(entries, files) if pat.match(e["filename"])]
        _need(len(zips) == 1, f"{where}: {len(zips)} zips named lineage-{version}-<date>-<type>-{device}-signed.zip")
        z, raw = zips[0]
        _need(pat.match(z["filename"]).group(1) == date.replace("-", ""), f"{where}: the zip's date is not {date}")
        for key in ("os_patch_level", "ota_property_files"):
            if key in raw:
                _need(isinstance(raw[key], str), f"{where}: bad {key}")
                z[key] = raw[key].strip()
        if "os_sdk_level" in raw:
            _need(isinstance(raw["os_sdk_level"], int), f"{where}: bad os_sdk_level")
            z["os_sdk_level"] = raw["os_sdk_level"]
        builds.append({"version": version, "date": date, "datetime": dt, "type": str(b.get("type", "")),
                       "zip": z, "files": entries, "source": "v2"})
    return builds


def parse_v1(data, device):
    """The v1 updater list ({"response": [...]}, id = the zip's SHA-256) -> [build]."""
    _need(isinstance(data, dict) and isinstance(data.get("response"), list), "the v1 answer has no response list")
    builds = []
    for i, b in enumerate(data["response"]):
        where = f"v1 build {i}"
        _need(isinstance(b, dict), f"{where} is not an object")
        version, dt = b.get("version"), b.get("datetime")
        _need(isinstance(version, str) and VERSION_RE.match(version), f"{where}: bad version {version!r}")
        _need(isinstance(dt, int) and not isinstance(dt, bool) and dt > 0, f"{where}: bad datetime {dt!r}")
        z = _file_entry({"filename": b.get("filename"), "url": b.get("url"), "sha256": b.get("id"),
                         "size": b.get("size")}, where)
        m = _zip_name(device, version).match(z["filename"])
        _need(m is not None, f"{where}: unexpected zip name {z['filename']!r}")
        d = m.group(1)
        builds.append({"version": version, "date": f"{d[:4]}-{d[4:6]}-{d[6:]}", "datetime": dt,
                       "type": str(b.get("romtype", "")), "zip": z, "files": [z], "source": "v1"})
    return builds


def cross_check(v2, v1):
    """Every zip both APIs list must have the same SHA-256 and size."""
    by_name = {b["zip"]["filename"]: b["zip"] for b in v2}
    same = 0
    for b in v1:
        z = by_name.get(b["zip"]["filename"])
        if z is None:
            continue
        if (z["sha256"], z["size"]) != (b["zip"]["sha256"], b["zip"]["size"]):
            raise SourceError(f"the v1 and v2 APIs disagree on {z['filename']}")
        same += 1
    return same


def parse_wiki(text):
    """current_branch and versions from the wiki's device YAML (flat keys only)."""
    out = {}
    m = re.search(r"^current_branch:\s*'?([0-9.]+)'?\s*$", text, re.M)
    if m:
        out["current_branch"] = m.group(1)
    m = re.search(r"^versions:\s*\[([^\]]*)\]\s*$", text, re.M)
    if m:
        out["versions"] = [v.strip().strip("'\"") for v in m.group(1).split(",") if v.strip()]
    if "current_branch" not in out or "versions" not in out:
        raise SourceError("malformed wiki data: no current_branch or versions")
    for v in [out["current_branch"]] + out["versions"]:
        if not re.match(r"^\d{1,3}(\.\d{1,3})?$", v):
            raise SourceError(f"malformed wiki data: version {v!r}")
    return out


def version_matches(build_version, asked):
    if "." in asked:
        return build_version == asked
    return build_version.split(".")[0] == asked


def pick_newest(builds, asked):
    match = [b for b in builds if version_matches(b["version"], asked)]
    return max(match, key=lambda b: (b["datetime"], b["date"])) if match else None


def latest_per_version(builds):
    out = {}
    for b in builds:
        cur = out.get(b["version"])
        if cur is None or b["datetime"] > cur["datetime"]:
            out[b["version"]] = b
    return {v: {"date": b["date"], "datetime": b["datetime"], "filename": b["zip"]["filename"],
                "sha256": b["zip"]["sha256"], "size": b["zip"]["size"],
                "os_patch_level": b["zip"].get("os_patch_level"), "os_sdk_level": b["zip"].get("os_sdk_level")}
            for v, b in sorted(out.items(), key=lambda kv: [int(x) for x in kv[0].split(".")], reverse=True)}


# --------------------------------------------------------------------------
# build-manifest.xml


def parse_manifest(data):
    try:
        root = ET.fromstring(data)
    except ET.ParseError as e:
        raise CheckFailed(f"build-manifest.xml does not parse: {e}") from None
    if root.tag != "manifest":
        raise CheckFailed("build-manifest.xml has no <manifest>")
    remotes = {r.get("name"): r.attrib for r in root.findall("remote")}
    default = root.find("default")
    default_remote = default.get("remote") if default is not None else None
    aosp_tag = remotes.get("aosp", {}).get("revision")
    projects = {}
    for p in root.findall("project"):
        path = p.get("path") or p.get("name")
        projects[path] = {"name": p.get("name"), "remote": p.get("remote") or default_remote,
                          "revision": p.get("revision"), "upstream": p.get("upstream")}
    picked = {path: projects.get(path) for path in list(AOSP_PROJECTS) +
              ["bootable/recovery", "packages/apps/Updater", "vendor/lineage", "device/oneplus/hotdog",
               "device/oneplus/sm8150-common", "kernel/oneplus/sm8150"]}
    return {"aosp_tag": aosp_tag, "projects": len(projects), "picked": picked}


# --------------------------------------------------------------------------
# The OTA payload (update_engine's payload.bin): header, manifest protobuf


def _varint(b, i):
    r = s = 0
    while True:
        if i >= len(b) or s > 63:
            raise CheckFailed("payload manifest: truncated varint")
        c = b[i]
        i += 1
        r |= (c & 0x7F) << s
        s += 7
        if c < 0x80:
            return r, i


def pb_fields(b):
    """Yield (field, wiretype, value) of a protobuf message."""
    i = 0
    while i < len(b):
        key, i = _varint(b, i)
        f, w = key >> 3, key & 7
        if w == 0:
            v, i = _varint(b, i)
        elif w == 2:
            n, i = _varint(b, i)
            if i + n > len(b):
                raise CheckFailed("payload manifest: truncated field")
            v, i = b[i:i + n], i + n
        elif w == 1:
            v, i = b[i:i + 8], i + 8
        elif w == 5:
            v, i = b[i:i + 4], i + 4
        else:
            raise CheckFailed(f"payload manifest: wire type {w}")
        yield f, w, v


OP_NAMES = {0: "REPLACE", 1: "REPLACE_BZ", 2: "MOVE", 3: "BSDIFF", 4: "SOURCE_COPY", 5: "SOURCE_BSDIFF", 6: "ZERO",
            7: "DISCARD", 8: "REPLACE_XZ", 9: "PUFFDIFF", 10: "BROTLI_BSDIFF", 11: "ZUCCHINI", 12: "LZ4DIFF_BSDIFF",
            13: "LZ4DIFF_PUFFDIFF", 14: "ZSTD"}
FULL_OPS = {0, 1, 6, 7, 8, 14}


def _op(b):
    op = {"type": 0, "data_offset": 0, "data_length": 0, "dst": [], "data_sha256": None}
    for f, _, v in pb_fields(b):
        if f == 1:
            op["type"] = v
        elif f == 2:
            op["data_offset"] = v
        elif f == 3:
            op["data_length"] = v
        elif f == 6:
            ext = dict((a, c) for a, _, c in pb_fields(v))
            op["dst"].append((ext.get(1, 0), ext.get(2, 0)))
        elif f == 8:
            op["data_sha256"] = bytes(v)
    return op


def parse_payload_metadata(blob):
    """header + manifest (+ signature) -> dict. blob starts at payload.bin's first byte."""
    if len(blob) < 24 or blob[:4] != b"CrAU":
        raise CheckFailed("payload.bin: no CrAU header")
    version, msize = struct.unpack(">QQ", blob[4:20])
    if version != 2:
        raise CheckFailed(f"payload.bin: version {version}, 2 expected")
    sig_size = struct.unpack(">I", blob[20:24])[0]
    if 24 + msize > len(blob):
        raise CheckFailed("payload.bin: the manifest is truncated")
    m = blob[24:24 + msize]
    out = {"version": version, "manifest_size": msize, "metadata_signature_size": sig_size,
           "data_offset": 24 + msize + sig_size, "block_size": 4096, "partitions": [], "apex": [],
           "security_patch_level": None, "max_timestamp": None, "minor_version": 0}
    for f, _, v in pb_fields(m):
        if f == 3:
            out["block_size"] = v
        elif f == 12:
            out["minor_version"] = v
        elif f == 14:
            out["max_timestamp"] = v
        elif f == 18:
            out["security_patch_level"] = bytes(v).decode("ascii", "replace")
        elif f == 17:
            a = {"name": None, "version": None, "compressed": False}
            for g, _, x in pb_fields(v):
                if g == 1:
                    a["name"] = bytes(x).decode("ascii", "replace")
                elif g == 2:
                    a["version"] = x
                elif g == 3:
                    a["compressed"] = bool(x)
            out["apex"].append(a)
        elif f == 13:
            p = {"name": None, "fs": None, "size": None, "sha256": None, "ops": []}
            for g, _, x in pb_fields(v):
                if g == 1:
                    p["name"] = bytes(x).decode("ascii", "replace")
                elif g == 4:
                    p["fs"] = bytes(x).decode("ascii", "replace")
                elif g == 7:
                    info = dict((a, c) for a, _, c in pb_fields(x))
                    p["size"] = info.get(1)
                    p["sha256"] = bytes(info[2]).hex() if 2 in info else None
                elif g == 8:
                    p["ops"].append(_op(x))
            out["partitions"].append(p)
    if out["minor_version"] != 0:
        raise CheckFailed(f"payload.bin: minor version {out['minor_version']}: a delta update, not a full one")
    return out


def payload_summary(meta):
    parts = []
    for p in meta["partitions"]:
        kinds = sorted({OP_NAMES.get(o["type"], str(o["type"])) for o in p["ops"]})
        parts.append({"name": p["name"], "size": p["size"], "sha256": p["sha256"], "fs": p["fs"],
                      "operations": len(p["ops"]), "operation_types": kinds})
    return {"partitions": parts, "apex": meta["apex"], "security_patch_level": meta["security_patch_level"],
            "max_timestamp": meta["max_timestamp"], "block_size": meta["block_size"]}


def _decompress(kind, data):
    if kind == 0:
        return data
    if kind == 1:
        return bz2.decompress(data)
    if kind == 8:
        return lzma.decompress(data)
    if kind == 14:
        tool = shutil.which("zstd")
        if not tool:
            raise CheckFailed("payload.bin uses ZSTD operations and the zstd tool is not installed")
        return subprocess.run([tool, "-d", "-c", "-q"], input=data, capture_output=True, check=True).stdout
    raise CheckFailed(f"payload operation {OP_NAMES.get(kind, kind)} is not a full-OTA operation")


def extract_partition(zf, payload_off, meta, part, dest):
    """Rebuild one partition image from the payload, checking every hash."""
    bs = meta["block_size"]
    base = payload_off + meta["data_offset"]
    if part["size"] is None or part["sha256"] is None:
        raise CheckFailed(f"{part['name']}: the payload lists no size or hash")
    with open(dest, "wb") as out:
        out.truncate(part["size"])
        for n, op in enumerate(part["ops"]):
            kind = op["type"]
            if kind not in FULL_OPS:
                raise CheckFailed(f"{part['name']}: operation {n} is {OP_NAMES.get(kind, kind)}, not a full-OTA one")
            if kind in (6, 7):
                continue  # the sparse file is already zero there
            zf.seek(base + op["data_offset"])
            data = zf.read(op["data_length"])
            if len(data) != op["data_length"]:
                raise CheckFailed(f"{part['name']}: operation {n}: the payload is truncated")
            if op["data_sha256"] is not None and hashlib.sha256(data).digest() != op["data_sha256"]:
                raise CheckFailed(f"{part['name']}: operation {n}: data SHA-256 mismatch")
            raw = _decompress(kind, data)
            want = sum(c for _, c in op["dst"]) * bs
            if len(raw) != want:
                raise CheckFailed(f"{part['name']}: operation {n}: {len(raw)} bytes for {want} bytes of blocks")
            pos = 0
            for start, count in op["dst"]:
                if (start + count) * bs > part["size"]:
                    raise CheckFailed(f"{part['name']}: operation {n} writes past the partition")
                out.seek(start * bs)
                out.write(raw[pos:pos + count * bs])
                pos += count * bs
    got = sha256_file(dest)
    if got != part["sha256"]:
        raise CheckFailed(f"{part['name']}: image SHA-256 {got} is not the payload's {part['sha256']}")


# --------------------------------------------------------------------------
# Reading an image without mounting it


def fs_type(path):
    with open(path, "rb") as f:
        f.seek(1024)
        sb = f.read(64)
    if len(sb) >= 4 and struct.unpack("<I", sb[:4])[0] == 0xE0F5E1E2:
        return "erofs"
    if len(sb) >= 58 and struct.unpack("<H", sb[56:58])[0] == 0xEF53:
        return "ext4"
    return "unknown"


class Ext4Image:
    """An ext4 image read with debugfs (e2fsprogs), read-only (-c)."""

    def __init__(self, path):
        self.path = path
        self.tool = shutil.which("debugfs") or ("/sbin/debugfs" if os.path.exists("/sbin/debugfs") else None)
        if not self.tool:
            raise CheckFailed("debugfs (e2fsprogs) is needed to read an ext4 image")

    def _batch(self, cmds):
        with tempfile.NamedTemporaryFile("w", suffix=".cmds", delete=False) as f:
            f.write("".join(c + "\n" for c in cmds))
            name = f.name
        try:
            r = subprocess.run([self.tool, "-c", "-f", name, self.path], capture_output=True, timeout=1800)
        finally:
            os.unlink(name)
        return r.stdout.decode("utf-8", "surrogateescape")

    def listing(self):
        """{path: (kind, size)} for every entry, kind d, f, l or o."""
        out = {"/": ("d", 0)}
        todo = ["/"]
        while todo:
            text = self._batch([f'ls -p "{d}"' for d in todo])
            nxt = []
            cur = None
            for line in text.splitlines():
                if line.startswith("debugfs: ls -p "):
                    cur = line[len("debugfs: ls -p "):].strip().strip('"')
                    continue
                if cur is None or not line.startswith("/"):
                    continue
                parts = line.split("/")
                if len(parts) < 7:
                    continue
                mode, name, size = parts[2], "/".join(parts[5:-2]), parts[-2]
                if name in (".", "..") or not name:
                    continue
                full = (cur.rstrip("/") + "/" + name)
                t = int(mode, 8) & 0o170000
                kind = {0o040000: "d", 0o100000: "f", 0o120000: "l"}.get(t, "o")
                out[full] = (kind, int(size) if size.isdigit() else 0)
                if kind == "d":
                    nxt.append(full)
            todo = nxt
        return out

    def links(self, paths):
        """{path: target} for symbolic links."""
        res = {}
        if not paths:
            return res
        text = self._batch([f'stat "{p}"' for p in paths])
        cur = None
        for line in text.splitlines():
            if line.startswith("debugfs: stat "):
                cur = line[len("debugfs: stat "):].strip().strip('"')
            m = re.search(r'(?:Fast link dest|Fast_link_dest): "(.*)"', line)
            if m and cur:
                res[cur] = m.group(1)
        missing = [p for p in paths if p not in res]
        for p in missing:  # a slow symlink: its target is its content
            t = self.read(p)
            if t is not None:
                res[p] = t.decode("utf-8", "replace").rstrip("\0")
        return res

    def read(self, path):
        r = subprocess.run([self.tool, "-c", "-R", f'cat "{path}"', self.path], capture_output=True, timeout=600)
        return r.stdout if r.returncode == 0 else None

    def close(self):
        pass


class ErofsImage:
    """An erofs image extracted with fsck.erofs (erofs-utils), as an ordinary user."""

    def __init__(self, path, workdir):
        tool = shutil.which("fsck.erofs")
        if not tool:
            raise CheckFailed("fsck.erofs (erofs-utils) is needed to read an erofs image")
        self.root = tempfile.mkdtemp(prefix="erofs-", dir=workdir)
        r = subprocess.run([tool, f"--extract={self.root}", "--no-preserve", path], capture_output=True,
                           timeout=3600)
        if r.returncode != 0:
            raise CheckFailed(f"fsck.erofs failed on {os.path.basename(path)}: "
                              f"{r.stderr.decode('utf-8', 'replace').strip()[-300:]}")

    def listing(self):
        out = {"/": ("d", 0)}
        for dp, dns, fns in os.walk(self.root):
            for n in dns + fns:
                full = os.path.join(dp, n)
                rel = "/" + os.path.relpath(full, self.root)
                if os.path.islink(full):
                    out[rel] = ("l", 0)
                elif os.path.isdir(full):
                    out[rel] = ("d", 0)
                elif os.path.isfile(full):
                    out[rel] = ("f", os.path.getsize(full))
                else:
                    out[rel] = ("o", 0)
        return out

    def links(self, paths):
        return {p: os.readlink(self.root + p) for p in paths if os.path.islink(self.root + p)}

    def read(self, path):
        full = os.path.join(self.root, path.lstrip("/"))
        if os.path.islink(full) or not os.path.isfile(full):
            return None
        with open(full, "rb") as f:
            return f.read()

    def close(self):
        shutil.rmtree(self.root, ignore_errors=True)


def open_image(path, workdir):
    kind = fs_type(path)
    if kind == "ext4":
        return kind, Ext4Image(path)
    if kind == "erofs":
        return kind, ErofsImage(path, workdir)
    raise CheckFailed(f"{os.path.basename(path)}: neither ext4 nor erofs")


def resolve(listing, links, path, depth=0):
    """The kind a path finally names, following links inside the image."""
    entry = listing.get(path)
    if entry is None or depth > 8:
        return None
    if entry[0] != "l":
        return entry[0]
    target = links.get(path)
    if not target:
        return None
    nxt = os.path.normpath(target if target.startswith("/") else os.path.join(os.path.dirname(path), target))
    # Absolute targets name the running system: /system/x is /system/x in the
    # system image (system-as-root).
    return resolve(listing, links, nxt, depth + 1)


def parse_props(text):
    props = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        props[k.strip()] = v.strip()
    return props


def rc_section(text, header):
    """The commands of one init `on` section (exact trigger), joined lines."""
    out, inside = [], False
    for raw in text.replace("\\\n", " ").splitlines():
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        if re.match(r"^(on|service|import)\s", s):
            inside = s == header
            continue
        if inside:
            out.append(s)
    return out


# --------------------------------------------------------------------------
# The module's own assumptions


def module_api_levels(module_dir):
    """The API levels customize.sh's antumbra_api_gate accepts."""
    path = os.path.join(module_dir, "customize.sh")
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except OSError as e:
        raise CheckFailed(f"cannot read the module's installer gate: {e}") from None
    m = re.search(r"antumbra_api_gate\(\)\s*\{.*?case \$1 in\s*\n\s*([0-9 |]+)\)\s*echo ok", text, re.S)
    if not m:
        raise CheckFailed("cannot read the API levels in customize.sh's antumbra_api_gate")
    return sorted(int(x) for x in re.findall(r"\d+", m.group(1)))


# --------------------------------------------------------------------------
# AOSP comparison (git, partial clones)


def _git(args, cwd, timeout=900):
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0", GIT_CONFIG_NOSYSTEM="1")
    r = subprocess.run(["git", "-c", "protocol.allow=never", "-c", "protocol.https.allow=always"] + args, cwd=cwd,
                       env=env, capture_output=True, timeout=timeout)
    if r.returncode != 0:
        raise CheckFailed(f"git {' '.join(args[:2])}: {r.stderr.decode('utf-8', 'replace').strip()[-300:]}")
    return r.stdout.decode("utf-8", "replace")


def compare_aosp(manifest, workdir):
    tag = manifest.get("aosp_tag")
    if not tag or not re.match(r"^refs/tags/android-[0-9A-Za-z._-]+$", tag):
        raise CheckFailed(f"the build manifest names no usable AOSP tag ({tag!r})")
    results = {}
    for path, aosp_name in AOSP_PROJECTS.items():
        p = manifest["picked"].get(path)
        if p is None:
            results[path] = {"result": "missing", "detail": "not in the build manifest"}
            continue
        rev = p.get("revision") or ""
        if p.get("remote") == "aosp":
            results[path] = {"result": "aosp", "project": p["name"], "revision": rev,
                             "detail": f"AOSP's own project at {p.get('upstream') or tag}: no LineageOS changes"}
            continue
        if not re.match(r"^[0-9a-f]{40}$", rev) or not SAFE_NAME.match(p["name"].replace("/", "_")):
            raise CheckFailed(f"{path}: unexpected project or revision in the build manifest")
        repo = tempfile.mkdtemp(prefix="git-", dir=workdir)
        try:
            _git(["init", "-q", "--bare"], repo)
            _git(["fetch", "-q", "--filter=blob:none", "--no-tags", AOSP_GIT + aosp_name, f"{tag}:refs/aosp"], repo)
            fork = LINEAGE_GIT + p["name"]
            branch = p.get("upstream") or "refs/heads/lineage-24.0"
            _git(["fetch", "-q", "--filter=blob:none", "--no-tags", fork, f"{branch}:refs/fork"], repo)
            try:
                _git(["cat-file", "-e", rev + "^{commit}"], repo)
            except CheckFailed:
                _git(["fetch", "-q", "--filter=blob:none", "--no-tags", fork, rev], repo)
            commits = _git(["log", "--no-merges", "--format=%h %s", f"refs/aosp..{rev}"], repo).splitlines()
            files = _git(["diff", "--no-renames", "--name-status", "refs/aosp", rev], repo).splitlines()
            behind = int(_git(["rev-list", "--count", f"{rev}..refs/aosp"], repo).strip() or 0)
        finally:
            shutil.rmtree(repo, ignore_errors=True)
        results[path] = {"result": "fork", "project": p["name"], "revision": rev, "aosp": tag,
                         "lineage_commits": len(commits), "commits": commits[:60],
                         "files_changed": len(files), "files": files[:200], "aosp_commits_missing": behind}
    return results


# --------------------------------------------------------------------------
# The run


class Report:
    def __init__(self, args):
        self.data = {"schema": 1, "tool": "antumbra lineage-check (REL1)",
                     "checked_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                     "device": args.device, "version": args.version, "mode": "metadata" if args.no_download else
                     "full", "status": None, "sources": {}, "latest_per_version": {}, "wiki": None, "build": None,
                     "mirror": [], "manifest": None, "zip": None, "payload": None, "images": {}, "checks": [],
                     "aosp": None, "problems": []}

    def check(self, cid, what, ok, detail="", required=True):
        result = "ok" if ok else ("fail" if required else "note")
        self.data["checks"].append({"id": cid, "what": what, "result": result, "detail": detail})
        return ok

    def problem(self, text):
        self.data["problems"].append(text)


def _load_json_source(url, path):
    if path:
        with open(path, "rb") as f:
            raw = f.read(API_LIMIT + 1)
        where = "file"
    else:
        raw = fetch(url, API_LIMIT)
        where = url
    try:
        return json.loads(raw.decode("utf-8")), where
    except (UnicodeDecodeError, ValueError) as e:
        raise SourceError(f"malformed API data from {where}: {e}") from None


def gather(args, rep):
    """The build lists from v2 and v1 and the wiki; returns the builds to use."""
    dev = args.device
    v2 = v1 = None
    try:
        data, where = _load_json_source(V2_URL.format(device=dev), args.api_v2)
        v2 = parse_v2(data, dev)
        rep.data["sources"]["v2"] = {"from": where, "status": "ok", "builds": len(v2)}
    except SourceError as e:
        # Malformed data fails closed; only an unreachable v2 falls back to v1.
        if "malformed" in str(e) or args.api_v2:
            raise
        rep.data["sources"]["v2"] = {"from": V2_URL.format(device=dev), "status": "unavailable", "error": str(e)}
    if not args.skip_v1 or v2 is None:
        try:
            data, where = _load_json_source(V1_URL.format(device=dev), args.api_v1)
            v1 = parse_v1(data, dev)
            rep.data["sources"]["v1"] = {"from": where, "status": "ok", "builds": len(v1)}
        except SourceError as e:
            if "malformed" in str(e) or v2 is None or args.api_v1:
                raise
            rep.data["sources"]["v1"] = {"from": V1_URL.format(device=dev), "status": "unavailable",
                                         "error": str(e)}
    if v2 is not None and v1 is not None:
        rep.data["sources"]["v1"]["agrees_with_v2"] = cross_check(v2, v1)
    if not args.skip_wiki:
        try:
            if args.wiki:
                with open(args.wiki, encoding="utf-8") as f:
                    text = f.read(1 << 20)
                where = "file"
            else:
                where = WIKI_URL.format(device=dev)
                text = fetch(where, 1 << 20).decode("utf-8")
            rep.data["wiki"] = parse_wiki(text)
            rep.data["sources"]["wiki"] = {"from": where, "status": "ok"}
        except (SourceError, UnicodeDecodeError, OSError) as e:
            # The wiki is a second source: unreadable is reported, not fatal.
            rep.data["sources"]["wiki"] = {"from": args.wiki or WIKI_URL.format(device=dev), "status": "unavailable",
                                           "error": str(e)}
            rep.problem(f"the wiki's device data could not be read: {e}")
    return v2 if v2 is not None else v1


def mirror_files(args, build, rep, outdir):
    """Download (or check a local copy of) the zip, build-manifest.xml and, if asked, the images."""
    mdir = os.path.join(outdir, "mirror")
    os.makedirs(mdir, exist_ok=True)
    wanted = []
    for f in build["files"]:
        name = f["filename"]
        is_zip = f is build["zip"] or name == build["zip"]["filename"]
        if name == "build-manifest.xml":
            wanted.append(f)
        elif is_zip and not args.no_download:
            wanted.append(f)
        elif args.with_images and not args.no_download and name.endswith(".img"):
            wanted.append(f)
    for f in wanted:
        dest = os.path.join(mdir, f["filename"])
        if f["filename"] == build["zip"]["filename"] and args.zip:
            verify_file(args.zip, f["sha256"], f["size"])
            dest = os.path.abspath(args.zip)
        elif os.path.exists(dest) and os.path.getsize(dest) == f["size"] and sha256_file(dest) == f["sha256"]:
            pass
        elif args.offline:
            rep.problem(f"offline: {f['filename']} was not fetched")
            continue
        else:
            download(f["url"], dest, f["sha256"], f["size"])
        rep.data["mirror"].append({"file": f["filename"], "path": dest, "sha256": f["sha256"], "size": f["size"],
                                   "verified": True})
    if rep.data["mirror"]:
        with open(os.path.join(mdir, "SHA256SUMS"), "w", encoding="utf-8") as s:
            for m in rep.data["mirror"]:
                s.write(f"{m['sha256']}  {m['file']}\n")
    return {m["file"]: m["path"] for m in rep.data["mirror"]}


def _prop_files(spec):
    out = {}
    for item in (spec or "").split(","):
        item = item.strip()
        if item.count(":") != 2:
            continue
        name, off, size = item.split(":")
        if off.isdigit() and size.isdigit():
            out[name] = (int(off), int(size))
    return out


def payload_properties(text):
    props = parse_props(text)
    for k in ("FILE_HASH", "FILE_SIZE", "METADATA_HASH", "METADATA_SIZE"):
        if k not in props:
            raise CheckFailed(f"payload_properties.txt has no {k}")
    return props


def check_payload_meta(meta, props, rep):
    """METADATA_HASH covers the header and the manifest (not the metadata signature)."""
    n = int(props["METADATA_SIZE"]) if props["METADATA_SIZE"].isdigit() else -1
    ok = 24 <= n <= len(meta) and base64.b64encode(hashlib.sha256(meta[:n]).digest()).decode() == \
        props["METADATA_HASH"]
    if ok:
        msize = struct.unpack(">Q", meta[12:20])[0]
        ok = n == 24 + msize
    rep.check("payload-metadata-hash", "the payload's header and manifest match payload_properties.txt's "
              "METADATA_HASH", ok, f"{n} bytes")
    if not ok:
        raise CheckFailed("the payload's metadata does not match payload_properties.txt")


def metadata_checks(build, meta_text, rep, api_levels):
    md = parse_props(meta_text)
    rep.data["zip"] = {"metadata": {k: md.get(k) for k in ("ota-type", "pre-device", "post-sdk-level",
                                                             "post-security-patch-level", "post-timestamp",
                                                             "post-build")}}
    z = build["zip"]
    rep.check("ota-ab", "the zip is an A/B OTA (Updater installs it through update_engine)",
              md.get("ota-type") == "AB", f"ota-type={md.get('ota-type')}")
    sdk = md.get("post-sdk-level", "")
    rep.check("api-gate", f"the SDK level is one the module's installer accepts ({', '.join(map(str, api_levels))})",
              sdk.isdigit() and int(sdk) in api_levels, f"post-sdk-level={sdk}")
    if z.get("os_sdk_level") is not None:
        rep.check("api-sdk", "the zip's SDK level is the API's", sdk == str(z["os_sdk_level"]),
                  f"{sdk} / {z['os_sdk_level']}")
    if z.get("os_patch_level"):
        rep.check("api-patch", "the zip's security patch level is the API's",
                  md.get("post-security-patch-level") == z["os_patch_level"],
                  f"{md.get('post-security-patch-level')} / {z['os_patch_level']}")
    rep.check("api-time", "the zip's timestamp is the API's", md.get("post-timestamp") == str(build["datetime"]),
              f"{md.get('post-timestamp')} / {build['datetime']}")


def payload_checks(meta, rep, api_spl):
    rep.data["payload"] = payload_summary(meta)
    names = {p["name"] for p in meta["partitions"]}
    missing = [p for p in PAYLOAD_REQUIRED if p not in names]
    rep.check("payload-partitions", "the payload holds boot, dtbo, vbmeta, recovery, system, system_ext, product "
              "and vendor", not missing, "missing: " + ", ".join(missing) if missing else f"{len(names)} partitions")
    bad = sorted({OP_NAMES.get(o["type"], str(o["type"])) for p in meta["partitions"] for o in p["ops"]
                  if o["type"] not in FULL_OPS})
    rep.check("payload-full", "every operation is a full-OTA one", not bad, ", ".join(bad))
    apex = {a["name"] for a in meta["apex"]}
    rep.check("apex-tethering", "the Tethering APEX (the Connectivity overlay's target) is in the build",
              "com.android.tethering" in apex)
    if api_spl:
        rep.check("payload-patch", "the payload's security patch level is the API's",
                  meta["security_patch_level"] == api_spl, f"{meta['security_patch_level']} / {api_spl}")


def image_checks(images, rep):
    """images: partition -> (listing, links, props)."""
    sysl = images.get("system")
    if sysl is None:
        rep.check("system-image", "the system image was read", False)
        return
    listing, links, _ = sysl
    for name, why in SYSTEM_BIN:
        path = "/system/bin/" + name
        kind = resolve(listing, links, path)
        how = "missing"
        if kind == "f":
            how = "file" if listing[path][0] == "f" else f"link to {links.get(path)}"
        rep.check("bin-" + name, f"/system/bin/{name}: {why}", kind == "f", how)
    rc = images.get("_init_rc")
    rep.check("init-rc", "/system/etc/init/hw/init.rc is present", rc is not None)
    if rc is not None:
        pfd = rc_section(rc, "on post-fs-data")
        rep.check("init-persist", "init.rc loads persistent properties in its own `on post-fs-data` (before "
                  "Magisk's post-fs-data; the module's Wi-Fi calling values rely on it)",
                  any(c.split()[0] == "load_persist_props" for c in pfd if c),
                  f"{len(pfd)} commands in on post-fs-data")
    netd = images.get("_netd_rc")
    rep.check("init-netd", "/system/etc/init/netd.rc starts netd from /system/bin/netd",
              netd is not None and re.search(r"^\s*service\s+netd\s+/system/bin/netd\b", netd, re.M) is not None)
    apexes = [p for p in listing if re.match(r"^/system/apex/com\.android\.tethering(\.[a-z]+)?\.c?apex$", p)]
    rep.check("apex-tethering-file", "/system/apex holds the Tethering APEX", bool(apexes), ", ".join(apexes))
    prod = images.get("product")
    if prod is not None:
        rep.check("product-overlay", "the product partition has an overlay directory (the module adds "
                  "/product/overlay/AntumbraConnectivity.apk)", prod[0].get("/overlay", ("",))[0] == "d")
    props = {}
    for part in ("system", "system_ext", "product", "vendor"):
        if part in images:
            for k, v in images[part][2].items():
                if k in PROPS:
                    props.setdefault(k, v)
    rep.data["props"] = props
    rep.check("prop-lineage", "ro.lineage.version is set (the installer requires LineageOS)",
              bool(props.get("ro.lineage.version")), props.get("ro.lineage.version", ""))
    devs = {k: props.get(k) for k in ("ro.product.device", "ro.lineage.device", "ro.product.vendor.device",
                                      "ro.product.system.device")}
    rep.check("prop-device", "a device property the installer reads is hotdog (ro.product.device, "
              "ro.lineage.device or ro.product.vendor.device)",
              "hotdog" in (devs["ro.product.device"], devs["ro.lineage.device"], devs["ro.product.vendor.device"]),
              ", ".join(f"{k}={v}" for k, v in devs.items() if v))


def read_images(zpath, payload_off, meta, rep, workdir, partitions):
    images = {}
    by_name = {p["name"]: p for p in meta["partitions"]}
    with open(zpath, "rb") as zf:
        for name in partitions:
            part = by_name.get(name)
            if part is None:
                rep.check("image-" + name, f"the payload holds {name}", False)
                continue
            img = os.path.join(workdir, name + ".img")
            extract_partition(zf, payload_off, meta, part, img)
            kind, fs = open_image(img, workdir)
            try:
                listing = fs.listing()
                linkpaths = [p for p, (k, _) in listing.items() if k == "l" and
                             (p.startswith("/system/bin/") or p.startswith("/bin/"))]
                links = fs.links(linkpaths)
                propdata = fs.read(PARTITIONS.get(name, "/build.prop"))
                props = parse_props(propdata.decode("utf-8", "replace")) if propdata else {}
                if name == "system":
                    rc = fs.read("/system/etc/init/hw/init.rc")
                    netd = fs.read("/system/etc/init/netd.rc")
                    images["_init_rc"] = rc.decode("utf-8", "replace") if rc else None
                    images["_netd_rc"] = netd.decode("utf-8", "replace") if netd else None
                    with open(os.path.join(workdir, "..", "system-files.txt"), "w", encoding="utf-8") as f:
                        for p in sorted(listing):
                            k, s = listing[p]
                            f.write(f"{k} {s} {p}" + (f" -> {links[p]}" if p in links else "") + "\n")
            finally:
                fs.close()
                os.unlink(img)
            images[name] = (listing, links, props)
            rep.data["images"][name] = {"fs": kind, "size": part["size"], "sha256": part["sha256"],
                                        "sha256_verified": True, "entries": len(listing)}
    return images


def check_zip(args, build, zpath, rep, workdir, api_levels):
    try:
        z = zipfile.ZipFile(zpath)
    except zipfile.BadZipFile as e:
        raise CheckFailed(f"the zip does not open: {e}") from None
    with z:
        names = z.namelist()
        for need in ("payload.bin", "payload_properties.txt", "META-INF/com/android/metadata"):
            if need not in names:
                raise CheckFailed(f"the zip has no {need}: not an A/B OTA")
        metadata_checks(build, z.read("META-INF/com/android/metadata").decode("utf-8", "replace"), rep, api_levels)
        props = payload_properties(z.read("payload_properties.txt").decode("ascii", "replace"))
        info = z.getinfo("payload.bin")
        if info.compress_type != zipfile.ZIP_STORED:
            raise CheckFailed("payload.bin is compressed in the zip; update_engine streams it stored")
    with open(zpath, "rb") as f:
        f.seek(info.header_offset)
        lh = f.read(30)
        if lh[:4] != b"PK\x03\x04":
            raise CheckFailed("payload.bin: bad local header")
        nlen, xlen = struct.unpack("<HH", lh[26:30])
        payload_off = info.header_offset + 30 + nlen + xlen
        pf = _prop_files(build["zip"].get("ota_property_files"))
        if "payload.bin" in pf:
            rep.check("ota-property-files", "payload.bin is where the API's ota_property_files says",
                      pf["payload.bin"] == (payload_off, info.file_size), f"offset {payload_off}")
        if not props["METADATA_SIZE"].isdigit() or int(props["METADATA_SIZE"]) > META_LIMIT:
            raise CheckFailed("payload_properties.txt: bad METADATA_SIZE")
        f.seek(payload_off)
        meta = f.read(int(props["METADATA_SIZE"]))
    check_payload_meta(meta, props, rep)
    h = hashlib.sha256()
    with open(zpath, "rb") as f:
        f.seek(payload_off)
        left = info.file_size
        while left:
            b = f.read(min(CHUNK, left))
            if not b:
                break
            h.update(b)
            left -= len(b)
    rep.check("payload-hash", "payload.bin matches payload_properties.txt's FILE_HASH",
              str(info.file_size) == props["FILE_SIZE"] and base64.b64encode(h.digest()).decode() == props["FILE_HASH"])
    pm = parse_payload_metadata(meta)
    payload_checks(pm, rep, build["zip"].get("os_patch_level"))
    if args.partitions:
        images = read_images(zpath, payload_off, pm, rep, workdir, args.partitions)
        image_checks(images, rep)


def check_remote_payload(build, rep):
    """--no-download: the payload's metadata by HTTP range, checked against payload_properties.txt."""
    pf = _prop_files(build["zip"].get("ota_property_files"))
    if "payload_metadata.bin" not in pf or "payload_properties.txt" not in pf:
        rep.problem("the API lists no ota_property_files: the payload's metadata was not read")
        return
    url = build["zip"]["url"]
    off, size = pf["payload_metadata.bin"]
    if size > META_LIMIT:
        raise SourceError("payload metadata larger than expected")
    po, ps = pf["payload_properties.txt"]
    props = payload_properties(fetch_range(url, po, min(ps, 4096)).decode("ascii", "replace"))
    mo, ms = pf.get("metadata", (None, None))
    if mo is not None and ms < 65536:
        metadata_checks(build, fetch_range(url, mo, ms).decode("utf-8", "replace"), rep, rep.api_levels)
    meta = fetch_range(url, off, size)
    check_payload_meta(meta, props, rep)
    payload_checks(parse_payload_metadata(meta), rep, build["zip"].get("os_patch_level"))
    rep.problem("metadata only (--no-download): read by HTTP range and checked against payload_properties.txt; "
                "the zip's SHA-256 and the images were not checked")


def run(args):
    rep = Report(args)
    outdir = os.path.abspath(args.out)
    os.makedirs(outdir, exist_ok=True)
    code = 0
    try:
        rep.api_levels = module_api_levels(args.module_dir)
        builds = gather(args, rep)
        rep.data["latest_per_version"] = latest_per_version(builds)
        build = pick_newest(builds, args.version)
        if build is None:
            rep.data["status"] = "no_build"
            rep.problem(f"LineageOS lists no {args.version} build for {args.device} yet")
        else:
            rep.data["build"] = {"version": build["version"], "date": build["date"], "datetime": build["datetime"],
                                 "type": build["type"], "source": build["source"], "zip": build["zip"],
                                 "files": [{k: f[k] for k in ("filename", "sha256", "size")} for f in build["files"]]}
            wiki = rep.data.get("wiki")
            if wiki and wiki.get("current_branch") and not version_matches(wiki["current_branch"], args.version):
                rep.problem(f"the wiki's current branch for {args.device} is {wiki['current_branch']}, "
                            f"not {args.version}")
            if build["source"] == "v1":
                rep.problem("the v2 API was unavailable: the build comes from the v1 updater API, which lists "
                            "no build-manifest.xml")
            if args.offline and not args.zip:
                pass
            else:
                paths = mirror_files(args, build, rep, outdir)
                if "build-manifest.xml" in paths:
                    with open(paths["build-manifest.xml"], "rb") as f:
                        rep.data["manifest"] = parse_manifest(f.read(META_LIMIT))
                elif build["source"] == "v2" and not args.offline:
                    rep.check("build-manifest", "the build lists its build-manifest.xml", False)
                zpath = paths.get(build["zip"]["filename"])
                if zpath:
                    with tempfile.TemporaryDirectory(prefix="work-", dir=outdir) as work:
                        check_zip(args, build, zpath, rep, work, rep.api_levels)
                elif args.no_download and not args.offline:
                    check_remote_payload(build, rep)
                if args.compare_aosp and rep.data["manifest"]:
                    with tempfile.TemporaryDirectory(prefix="git-", dir=outdir) as work:
                        rep.data["aosp"] = compare_aosp(rep.data["manifest"], work)
            failed = [c for c in rep.data["checks"] if c["result"] == "fail"]
            rep.data["status"] = "fail" if failed else "pass"
            code = 1 if failed else 0
    except CheckFailed as e:
        rep.data["status"] = "fail"
        rep.problem(str(e))
        code = 1
    except SourceError as e:
        rep.data["status"] = "error"
        rep.problem(str(e))
        code = 2
    except (OSError, ValueError, EOFError, lzma.LZMAError, zipfile.BadZipFile, subprocess.SubprocessError) as e:
        # A file that cannot be read, a stream that does not decompress, a
        # tool that failed: nothing is trusted.
        rep.data["status"] = "fail"
        rep.problem(f"{type(e).__name__}: {e}")
        code = 1
    write_report(rep.data, outdir)
    return code


# --------------------------------------------------------------------------
# Output


def summary_md(d):
    lines = [f"## LineageOS for {d['device']}: {d['version']}", ""]
    status = {"pass": "PASS", "fail": "FAIL", "no_build": "NO BUILD YET", "error": "ERROR (fail closed)"}.get(
        d["status"], str(d["status"]))
    lines.append(f"**{status}** ({d['mode']} check, {d['checked_at']})")
    lines.append("")
    if d["status"] == "no_build":
        lines += [f"LineageOS lists no {d['version']} build for {d['device']} yet.", ""]
    if d["latest_per_version"]:
        lines += ["| Version | Latest build | Patch level | SDK | SHA-256 |", "|---|---|---|---|---|"]
        for v, b in d["latest_per_version"].items():
            lines.append(f"| {v} | {b['date']} | {b.get('os_patch_level') or ''} | {b.get('os_sdk_level') or ''} | "
                         f"`{b['sha256'][:16]}…` |")
        lines.append("")
    if d.get("wiki"):
        lines += [f"Wiki: current branch {d['wiki'].get('current_branch')}.", ""]
    b = d.get("build")
    if b:
        lines += [f"Checked: `{b['zip']['filename']}` ({b['zip']['size']} bytes), SHA-256 `{b['zip']['sha256']}`.",
                  ""]
    if d["mirror"]:
        lines.append("Mirrored and verified: " + ", ".join(f"`{m['file']}`" for m in d["mirror"]) + ".")
        lines.append("")
    if d["checks"]:
        lines += ["| Check | Result | Detail |", "|---|---|---|"]
        for c in d["checks"]:
            lines.append(f"| {c['what']} | {c['result']} | {c['detail']} |")
        lines.append("")
    if d.get("aosp"):
        lines += ["| Project | Against AOSP |", "|---|---|"]
        for path, r in d["aosp"].items():
            if r.get("result") == "fork":
                lines.append(f"| {path} | {r['lineage_commits']} LineageOS commits, {r['files_changed']} files "
                             f"changed against {r['aosp'].rsplit('/', 1)[-1]} |")
            else:
                lines.append(f"| {path} | {r.get('detail', r.get('result'))} |")
        lines.append("")
        for path in ("system/netd", "packages/modules/Connectivity"):
            r = d["aosp"].get(path) or {}
            if r.get("commits"):
                lines += [f"<details><summary>{path}: LineageOS's commits</summary>", ""]
                lines += ["- `" + c.replace("`", "'") + "`" for c in r["commits"]]
                lines += ["", "</details>", ""]
    for p in d["problems"]:
        lines.append(f"- {p}")
    return "\n".join(lines).rstrip() + "\n"


def write_report(d, outdir):
    with open(os.path.join(outdir, "report.json"), "w", encoding="utf-8") as f:
        json.dump(d, f, indent=2, sort_keys=False)
        f.write("\n")
    with open(os.path.join(outdir, "summary.md"), "w", encoding="utf-8") as f:
        f.write(summary_md(d))


def main(argv=None):
    ap = argparse.ArgumentParser(description="Check the official LineageOS builds for the phone (REL1).")
    ap.add_argument("--device", default="hotdog")
    ap.add_argument("--version", default="24.0", help="LineageOS version (24.0), or a major version (24)")
    ap.add_argument("--out", required=True, help="directory for report.json, summary.md and the mirror")
    ap.add_argument("--no-download", action="store_true", help="metadata only: no zip, no images")
    ap.add_argument("--with-images", action="store_true", help="also mirror boot, dtbo, vbmeta, recovery, ...")
    ap.add_argument("--zip", help="a local copy of the build's zip, checked against the API's SHA-256")
    ap.add_argument("--partitions", default="system,system_ext,product,vendor",
                    help="partitions rebuilt from the payload and read (empty: none)")
    ap.add_argument("--compare-aosp", action="store_true", help="compare netd, Connectivity, ... with AOSP (git)")
    ap.add_argument("--api-v2", help="read the v2 build list from this file (tests)")
    ap.add_argument("--api-v1", help="read the v1 list from this file (tests)")
    ap.add_argument("--wiki", help="read the wiki's device data from this file (tests)")
    ap.add_argument("--skip-v1", action="store_true", help="do not read the v1 API while v2 answers")
    ap.add_argument("--skip-wiki", action="store_true")
    ap.add_argument("--offline", action="store_true", help="no network: sources and the zip from files")
    ap.add_argument("--module-dir", default=MODULE_DIR, help=argparse.SUPPRESS)
    args = ap.parse_args(argv)
    if not re.match(r"^[a-z0-9_]{1,40}$", args.device) or not re.match(r"^\d{1,3}(\.\d{1,3})?$", args.version):
        ap.error("bad --device or --version")
    args.partitions = [p for p in args.partitions.split(",") if p.strip()]
    for p in args.partitions:
        if p not in PARTITIONS:
            ap.error(f"unknown partition {p!r} (known: {', '.join(PARTITIONS)})")
    if args.offline:
        args.skip_wiki = args.skip_wiki or not args.wiki
        args.skip_v1 = args.skip_v1 or not args.api_v1
        if not args.api_v2 and not args.api_v1:
            ap.error("--offline needs --api-v2 or --api-v1")
    if args.no_download:
        args.partitions = []
    return run(args)


if __name__ == "__main__":
    sys.exit(main())
