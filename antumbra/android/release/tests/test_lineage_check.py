"""Tests for release/lineage-check.py (REL1).

The fixtures are hand-written in the format LineageOS's APIs answered on
2026-12-04 (download API v2, updater API v1, the wiki's device data), cut
down to a few fields: the file names, dates, sizes and SDK levels are the
real builds', every SHA-1 and SHA-256 is made up. No network is used: the
sources come from files, and downloads from a stand-in.

The end-to-end cases build a small OTA zip here (an ext4 system image made
with mke2fs -d, wrapped in a payload with REPLACE_XZ, REPLACE_BZ, REPLACE
and ZERO operations) and skip when e2fsprogs is missing.

    cd antumbra/android/release/tests && python3 -B -m unittest -v test_lineage_check
"""

import base64
import bz2
import contextlib
import copy
import hashlib
import importlib.util
import io
import json
import lzma
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
FIX = os.path.join(HERE, "fixtures")
SCRIPT = os.path.join(HERE, "..", "lineage-check.py")

_spec = importlib.util.spec_from_file_location("lineage_check", SCRIPT)
lc = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(lc)


def load(name):
    with open(os.path.join(FIX, name), encoding="utf-8") as f:
        return json.load(f)


def run_main(argv):
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        code = lc.main(argv)
    return code


def report(outdir):
    with open(os.path.join(outdir, "report.json"), encoding="utf-8") as f:
        return json.load(f)


class Api(unittest.TestCase):
    def test_newest_build_per_major_version(self):
        builds = lc.parse_v2(load("v2-builds.json"), "hotdog")
        self.assertEqual(len(builds), 3)
        self.assertEqual(lc.pick_newest(builds, "24.0")["date"], "2026-11-27")
        self.assertEqual(lc.pick_newest(builds, "24")["date"], "2026-11-27")
        self.assertEqual(lc.pick_newest(builds, "23.2")["date"], "2026-10-09")
        self.assertIsNone(lc.pick_newest(builds, "25.0"))
        latest = lc.latest_per_version(builds)
        self.assertEqual(list(latest), ["24.0", "23.2"])
        self.assertEqual(latest["24.0"]["filename"], "lineage-24.0-20261127-nightly-hotdog-signed.zip")
        self.assertEqual(latest["24.0"]["os_sdk_level"], 37)

    def test_newest_is_by_time_not_list_order(self):
        data = load("v2-builds.json")
        data.reverse()
        self.assertEqual(lc.pick_newest(lc.parse_v2(data, "hotdog"), "24.0")["date"], "2026-11-27")

    def test_v1_agrees_with_v2(self):
        v2 = lc.parse_v2(load("v2-builds.json"), "hotdog")
        v1 = lc.parse_v1(load("v1-updater.json"), "hotdog")
        self.assertEqual(lc.pick_newest(v1, "24.0")["zip"]["sha256"], lc.pick_newest(v2, "24.0")["zip"]["sha256"])
        self.assertEqual(lc.cross_check(v2, v1), 3)

    def test_v1_disagreeing_with_v2_fails_closed(self):
        v2 = lc.parse_v2(load("v2-builds.json"), "hotdog")
        data = load("v1-updater.json")
        data["response"][0]["id"] = "0" * 64
        with self.assertRaises(lc.SourceError):
            lc.cross_check(v2, lc.parse_v1(data, "hotdog"))

    def test_wiki(self):
        with open(os.path.join(FIX, "wiki-hotdog.yml"), encoding="utf-8") as f:
            w = lc.parse_wiki(f.read())
        self.assertEqual(w["current_branch"], "24.0")
        self.assertIn("23.2", w["versions"])
        with self.assertRaises(lc.SourceError):
            lc.parse_wiki("codename: hotdog\n")


class Fallback(unittest.TestCase):
    """v1 is used only when v2 cannot be reached, never when v2 is malformed."""

    def fake_fetch(self, v2):
        def fetch(url, limit):
            if "/api/v2/" in url:
                if v2 is None:
                    raise lc.SourceError(f"{url}: HTTP 503")
                return v2
            name = "v1-updater.json" if "/api/v1/" in url else "wiki-hotdog.yml"
            with open(os.path.join(FIX, name), "rb") as f:
                return f.read()
        return fetch

    def run_with(self, v2):
        orig = lc.fetch
        lc.fetch = self.fake_fetch(v2)
        try:
            with tempfile.TemporaryDirectory() as t:
                out = os.path.join(t, "out")
                # --zip names no file: the run stops before any download.
                code = run_main(["--out", out, "--partitions", "", "--zip", os.path.join(t, "none.zip")])
                return code, report(out)
        finally:
            lc.fetch = orig

    def test_v2_unreachable_uses_v1(self):
        code, r = self.run_with(None)
        self.assertEqual(r["sources"]["v2"]["status"], "unavailable")
        self.assertEqual(r["build"]["source"], "v1")
        self.assertEqual(r["build"]["date"], "2026-11-27")
        self.assertEqual(r["wiki"]["current_branch"], "24.0")
        self.assertTrue(any("v1 updater API" in p for p in r["problems"]))
        self.assertEqual(code, 1)  # the local zip named does not exist

    def test_v2_malformed_does_not_fall_back(self):
        code, r = self.run_with(b'[{"version": "24.0", "files": []}]')
        self.assertEqual(code, 2)
        self.assertEqual(r["status"], "error")
        self.assertIsNone(r["build"])


class Malformed(unittest.TestCase):
    """Any malformed entry fails the whole list: nothing from it is used."""

    def mutate(self, fn):
        data = load("v2-builds.json")
        fn(data)
        with self.assertRaises(lc.SourceError) as cm:
            lc.parse_v2(data, "hotdog")
        self.assertIn("malformed", str(cm.exception))

    def test_not_a_list(self):
        with self.assertRaises(lc.SourceError):
            lc.parse_v2({"builds": []}, "hotdog")

    def test_bad_sha256(self):
        self.mutate(lambda d: d[1]["files"][0].update(sha256="04c5"))

    def test_uppercase_sha256(self):
        self.mutate(lambda d: d[1]["files"][0].update(sha256="A" * 64))

    def test_missing_sha256(self):
        self.mutate(lambda d: d[1]["files"][0].pop("sha256"))

    def test_http_url(self):
        self.mutate(lambda d: d[1]["files"][0].update(url=d[1]["files"][0]["url"].replace("https:", "http:")))

    def test_url_names_another_file(self):
        self.mutate(lambda d: d[1]["files"][0].update(url="https://mirrorbits.lineageos.org/full/hotdog/x.zip"))

    def test_path_in_filename(self):
        self.mutate(lambda d: d[1]["files"][1].update(filename="../boot.img"))

    def test_size_not_a_number(self):
        self.mutate(lambda d: d[1]["files"][0].update(size="1237576818"))

    def test_no_zip(self):
        self.mutate(lambda d: d[1]["files"].pop(0))

    def test_zip_of_another_device(self):
        self.mutate(lambda d: d[1]["files"][0].update(
            filename="lineage-24.0-20261127-nightly-guacamole-signed.zip",
            url="https://mirrorbits.lineageos.org/full/x/lineage-24.0-20261127-nightly-guacamole-signed.zip"))

    def test_zip_date_differs(self):
        self.mutate(lambda d: d[1].update(date="2026-11-28"))

    def test_bad_version(self):
        self.mutate(lambda d: d[1].update(version="24"))

    def test_file_listed_twice(self):
        self.mutate(lambda d: d[1]["files"].append(copy.deepcopy(d[1]["files"][1])))

    def test_v1_bad_id(self):
        data = load("v1-updater.json")
        data["response"][1]["id"] = "not-a-hash"
        with self.assertRaises(lc.SourceError):
            lc.parse_v1(data, "hotdog")

    def test_main_exits_2_and_says_so(self):
        with tempfile.TemporaryDirectory() as t:
            bad = os.path.join(t, "v2.json")
            with open(bad, "w", encoding="utf-8") as f:
                f.write("[{\"version\": \"24.0\"")  # truncated JSON
            out = os.path.join(t, "out")
            self.assertEqual(run_main(["--offline", "--api-v2", bad, "--out", out]), 2)
            r = report(out)
            self.assertEqual(r["status"], "error")
            self.assertIsNone(r["build"])
            with open(os.path.join(out, "summary.md"), encoding="utf-8") as f:
                self.assertIn("ERROR (fail closed)", f.read())


class NoBuildYet(unittest.TestCase):
    def test_reports_plainly_and_passes(self):
        with tempfile.TemporaryDirectory() as t:
            out = os.path.join(t, "out")
            code = run_main(["--offline", "--api-v2", os.path.join(FIX, "v2-builds-23only.json"),
                             "--wiki", os.path.join(FIX, "wiki-hotdog.yml"), "--out", out])
            self.assertEqual(code, 0)
            r = report(out)
            self.assertEqual(r["status"], "no_build")
            self.assertIsNone(r["build"])
            self.assertEqual(list(r["latest_per_version"]), ["23.2"])
            self.assertEqual(r["latest_per_version"]["23.2"]["date"], "2026-10-09")
            with open(os.path.join(out, "summary.md"), encoding="utf-8") as f:
                s = f.read()
            self.assertIn("NO BUILD YET", s)
            self.assertIn("LineageOS lists no 24.0 build for hotdog yet.", s)


class Checksums(unittest.TestCase):
    def setUp(self):
        self.t = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.t)

    def test_local_zip_mismatch_fails(self):
        z = os.path.join(self.t, "lineage-24.0-20261127-nightly-hotdog-signed.zip")
        with open(z, "wb") as f:
            f.write(b"PK" + b"\0" * 100)
        out = os.path.join(self.t, "out")
        code = run_main(["--offline", "--api-v2", os.path.join(FIX, "v2-builds.json"), "--zip", z, "--out", out])
        self.assertEqual(code, 1)
        r = report(out)
        self.assertEqual(r["status"], "fail")
        self.assertTrue(any("the API lists" in p for p in r["problems"]), r["problems"])
        self.assertEqual(r["mirror"], [])

    def fake_open(self, payload):
        class R(io.BytesIO):
            status = 200

            def __enter__(self):
                return self

            def __exit__(self, *a):
                self.close()
        return lambda url, headers=None: R(payload)

    def test_download_mismatch_removes_the_file(self):
        body = b"x" * 5000
        dest = os.path.join(self.t, "boot.img")
        orig = lc._open
        lc._open = self.fake_open(body)
        try:
            with self.assertRaises(lc.CheckFailed):
                lc.download("https://example.invalid/boot.img", dest, "0" * 64, len(body))
            with self.assertRaises(lc.CheckFailed):  # longer than the API says
                lc.download("https://example.invalid/boot.img", dest, hashlib.sha256(body).hexdigest(), 10)
            self.assertFalse(os.path.exists(dest))
            self.assertFalse(os.path.exists(dest + ".part"))
            lc.download("https://example.invalid/boot.img", dest, hashlib.sha256(body).hexdigest(), len(body))
            self.assertTrue(os.path.exists(dest))
        finally:
            lc._open = orig

    def test_http_refused(self):
        with self.assertRaises(lc.SourceError):
            lc._https("http://download.lineageos.org/api/v2/devices/hotdog/builds")


# --------------------------------------------------------------------------
# A small OTA zip, built here


def pb_varint(n):
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        out.append(b | (0x80 if n else 0))
        if not n:
            return bytes(out)


def pb(field, value):
    if isinstance(value, int):
        return pb_varint(field << 3) + pb_varint(value)
    return pb_varint(field << 3 | 2) + pb_varint(len(value)) + value


SYSTEM_FILES = {
    "system/build.prop": "ro.build.version.sdk=37\nro.lineage.version=24.0-20261127-NIGHTLY-hotdog\n"
                         "ro.lineage.device=hotdog\nro.product.system.device=OnePlus7TPro\n",
    "system/etc/init/hw/init.rc": "on early-init\n    start ueventd\n\non post-fs-data\n    mkdir /data/x\n"
                                  "    load_persist_props\n\nservice x /system/bin/x\n    class main\n",
    "system/etc/init/netd.rc": "service netd /system/bin/netd\n    class main\n",
    "system/apex/com.android.tethering.capex": "apex",
}
SYSTEM_BINS = ["iptables", "awk", "toybox", "sh", "ip", "settings", "cmd", "content", "dumpsys", "toolbox"]
SYSTEM_LINKS = {"ip6tables": "iptables", "iptables-restore": "iptables", "ip6tables-restore": "iptables",
                "getprop": "toolbox"}


def make_ext4(root, path, size_mb=4):
    subprocess.run(["mke2fs", "-q", "-F", "-t", "ext4", "-b", "4096", "-d", root, path, f"{size_mb}M"], check=True,
                   capture_output=True)


def make_tree(root, drop=()):
    for rel, text in SYSTEM_FILES.items():
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8") as f:
            f.write(text)
    for b in SYSTEM_BINS:
        if b not in drop:
            with open(os.path.join(root, "system/bin", b), "w", encoding="utf-8") as f:
                f.write("#!/bin/sh\n")
    for name, target in SYSTEM_LINKS.items():
        if name not in drop:
            os.symlink(target, os.path.join(root, "system/bin", name))


def payload_for(images, bs=4096):
    """images: name -> bytes. One partition per name, its blocks split over XZ, BZ, REPLACE and ZERO."""
    blobs = bytearray()
    parts = []
    for name, img in images.items():
        nblocks = len(img) // bs
        ops = []
        b = 0
        kinds = [8, 1, 0]
        k = 0
        while b < nblocks:
            n = min(64, nblocks - b)
            chunk = img[b * bs:(b + n) * bs]
            ext = pb(6, pb(1, b) + pb(2, n))
            if chunk.count(0) == len(chunk):
                ops.append(pb(1, 6) + ext)
            else:
                kind = kinds[k % 3]
                k += 1
                data = {8: lzma.compress, 1: bz2.compress, 0: bytes}[kind](chunk)
                ops.append(pb(1, kind) + pb(2, len(blobs)) + pb(3, len(data)) + ext +
                           pb(8, hashlib.sha256(data).digest()))
                blobs += data
            b += n
        info = pb(1, len(img)) + pb(2, hashlib.sha256(img).digest())
        parts.append(pb(1, name.encode()) + pb(7, info) + b"".join(pb(8, o) for o in ops))
    manifest = pb(3, bs) + b"".join(pb(13, p) for p in parts) + pb(17, pb(1, b"com.android.tethering") + pb(2, 1)) + \
        pb(18, b"2026-11-01")
    sig = b"\0" * 16
    header = b"CrAU" + struct.pack(">QQI", 2, len(manifest), len(sig))
    meta = header + manifest
    payload = meta + sig + bytes(blobs)
    props = (f"FILE_HASH={base64.b64encode(hashlib.sha256(payload).digest()).decode()}\n"
             f"FILE_SIZE={len(payload)}\n"
             f"METADATA_HASH={base64.b64encode(hashlib.sha256(meta).digest()).decode()}\n"
             f"METADATA_SIZE={len(meta)}\n")
    return payload, props


@unittest.skipUnless(shutil.which("mke2fs") and (shutil.which("debugfs") or os.path.exists("/sbin/debugfs")),
                     "e2fsprogs (mke2fs, debugfs) not installed")
class EndToEnd(unittest.TestCase):
    def setUp(self):
        self.t = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.t)

    def build(self, drop=(), corrupt_op=False, sdk=37, fs="ext4"):
        root = os.path.join(self.t, "root")
        shutil.rmtree(root, ignore_errors=True)
        os.makedirs(os.path.join(root, "system/bin"))
        make_tree(root, drop)
        img_path = os.path.join(self.t, "system.img")
        if fs == "erofs":
            subprocess.run(["mkfs.erofs", img_path, root], check=True, capture_output=True)
        else:
            make_ext4(root, img_path)
        with open(img_path, "rb") as f:
            system = f.read()
        system += b"\0" * (-len(system) % 4096)
        images = {"system": system}
        for name in ("boot", "dtbo", "vbmeta", "recovery", "system_ext", "product", "vendor"):
            images[name] = (name.encode() * 4096)[:8192]
        payload, props = payload_for(images)
        if corrupt_op:
            msize, ssize = struct.unpack(">QI", payload[12:24])
            at = 24 + msize + ssize + 5  # inside the system image's first operation
            payload = payload[:at] + bytes([payload[at] ^ 0xFF]) + payload[at + 1:]
            props = props.replace(props.split("\n")[0], "FILE_HASH=" + base64.b64encode(
                hashlib.sha256(payload).digest()).decode())
        zpath = os.path.join(self.t, "lineage-24.0-20261127-nightly-hotdog-signed.zip")
        with zipfile.ZipFile(zpath, "w") as z:
            z.writestr("META-INF/com/android/metadata",
                       f"ota-type=AB\npost-sdk-level={sdk}\npost-security-patch-level=2026-11-01\n"
                       "post-timestamp=1795759793\npre-device=OnePlus7TPro\n")
            z.writestr(zipfile.ZipInfo("payload.bin"), payload, compress_type=zipfile.ZIP_STORED)
            z.writestr("payload_properties.txt", props)
        data = load("v2-builds.json")
        zf = data[1]["files"][0]
        zf["sha256"] = lc.sha256_file(zpath)
        zf["size"] = os.path.getsize(zpath)
        del zf["ota_property_files"]
        data[1]["files"] = [zf]  # no build-manifest.xml offline
        api = os.path.join(self.t, "v2.json")
        with open(api, "w", encoding="utf-8") as f:
            json.dump(data, f)
        return api, zpath

    def run_check(self, api, zpath):
        out = os.path.join(self.t, "out")
        code = run_main(["--offline", "--api-v2", api, "--zip", zpath, "--partitions", "system", "--out", out])
        return code, report(out)

    def test_pass(self):
        code, r = self.run_check(*self.build())
        failed = [c for c in r["checks"] if c["result"] != "ok"]
        self.assertEqual(failed, [])
        self.assertEqual(code, 0, r["problems"])
        self.assertEqual(r["status"], "pass")
        self.assertEqual(r["images"]["system"]["fs"], "ext4")
        self.assertTrue(r["images"]["system"]["sha256_verified"])
        checks = {c["id"]: c for c in r["checks"]}
        self.assertEqual(checks["bin-ip6tables-restore"]["detail"], "link to iptables")
        self.assertEqual(checks["bin-iptables"]["detail"], "file")
        self.assertEqual(r["props"]["ro.lineage.device"], "hotdog")

    @unittest.skipUnless(shutil.which("mkfs.erofs") and shutil.which("fsck.erofs"), "erofs-utils not installed")
    def test_pass_erofs(self):
        code, r = self.run_check(*self.build(fs="erofs"))
        self.assertEqual([c for c in r["checks"] if c["result"] != "ok"], [])
        self.assertEqual(code, 0, r["problems"])
        self.assertEqual(r["images"]["system"]["fs"], "erofs")

    def test_missing_restore_tool_fails(self):
        code, r = self.run_check(*self.build(drop=("ip6tables-restore",)))
        self.assertEqual(code, 1)
        checks = {c["id"]: c for c in r["checks"]}
        self.assertEqual(checks["bin-ip6tables-restore"]["result"], "fail")
        self.assertEqual(checks["bin-ip6tables-restore"]["detail"], "missing")
        self.assertEqual(checks["bin-iptables-restore"]["result"], "ok")

    def test_dangling_link_fails(self):
        code, r = self.run_check(*self.build(drop=("toolbox",)))
        self.assertEqual(code, 1)
        self.assertEqual({c["id"]: c for c in r["checks"]}["bin-getprop"]["result"], "fail")

    def test_api_level_outside_the_gate_fails(self):
        code, r = self.run_check(*self.build(sdk=38))
        self.assertEqual(code, 1)
        self.assertEqual({c["id"]: c for c in r["checks"]}["api-gate"]["result"], "fail")

    def test_corrupt_operation_fails_closed(self):
        code, r = self.run_check(*self.build(corrupt_op=True))
        self.assertEqual(code, 1)
        self.assertTrue(any("SHA-256 mismatch" in p for p in r["problems"]), r["problems"])
        self.assertNotIn("system", r["images"])


class Pieces(unittest.TestCase):
    def test_rc_section(self):
        rc = SYSTEM_FILES["system/etc/init/hw/init.rc"]
        self.assertEqual(lc.rc_section(rc, "on post-fs-data"), ["mkdir /data/x", "load_persist_props"])
        self.assertEqual(lc.rc_section(rc, "on boot"), [])

    def test_api_gate_read_from_the_module(self):
        self.assertEqual(lc.module_api_levels(lc.MODULE_DIR), [36, 37])

    def test_delta_payload_refused(self):
        manifest = pb(3, 4096) + pb(12, 8)
        blob = b"CrAU" + struct.pack(">QQI", 2, len(manifest), 0) + manifest
        with self.assertRaises(lc.CheckFailed):
            lc.parse_payload_metadata(blob)

    def test_not_a_payload(self):
        with self.assertRaises(lc.CheckFailed):
            lc.parse_payload_metadata(b"PK\3\4" + b"\0" * 40)

    def test_resolve_links(self):
        listing = {"/system/bin/a": ("l", 0), "/system/bin/b": ("l", 0), "/system/bin/c": ("f", 1),
                   "/system/bin/loop": ("l", 0)}
        links = {"/system/bin/a": "b", "/system/bin/b": "/system/bin/c", "/system/bin/loop": "loop"}
        self.assertEqual(lc.resolve(listing, links, "/system/bin/a"), "f")
        self.assertIsNone(lc.resolve(listing, links, "/system/bin/loop"))
        self.assertIsNone(lc.resolve(listing, links, "/system/bin/none"))


if __name__ == "__main__":
    sys.exit(unittest.main())
