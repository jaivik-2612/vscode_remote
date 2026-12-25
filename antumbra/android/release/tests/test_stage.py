"""Tests for release/stage.py (REL6).

No network: stage.py's _open is replaced by a stand-in that serves the
fixtures' files from memory and records every request. The fixtures
(fixtures/stage/) are a small manifest (a mirrored tool with a published
checksums file, a listed-only vendor file, a todo row, the module and
Welcome) and a cut-down REL1 report; every file's content is body(name)
below, and the fixtures hold its real size and hashes.

    cd antumbra/android/release/tests && python3 -B -m unittest -v test_stage
"""

import contextlib
import copy
import hashlib
import importlib.util
import io
import json
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
FIX = os.path.join(HERE, "fixtures", "stage")
SCRIPT = os.path.join(HERE, "..", "stage.py")

_spec = importlib.util.spec_from_file_location("stage", SCRIPT)
stage = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(stage)
_REAL_OPEN = stage._open

LBASE = "https://mirror.example.org/full/hotdog/20261127/"
FBASE = "https://files.example.org/"
ZIP = "lineage-24.0-20261127-nightly-hotdog-signed.zip"


def body(name):
    return (f"{name}: Antumbra REL6 test fixture\n" * 50).encode()


class _Headers(dict):
    def get(self, k, d=None):
        for key, v in self.items():
            if key.lower() == k.lower():
                return v
        return d


class _Resp(io.BytesIO):
    def __init__(self, data, status, headers):
        super().__init__(data)
        self.status = status
        self.headers = _Headers(headers)


class Server:
    """Serves url -> bytes; a range request gets 206 with one byte."""

    def __init__(self):
        self.files = {}
        self.requests = []
        for n in (ZIP, "boot.img", "dtbo.img", "vbmeta.img", "build-manifest.xml"):
            self.files[LBASE + n] = body(n)
        for n in ("tool-a.zip", "vendor-tools.zip"):
            self.files[FBASE + n] = body(n)
        sha = hashlib.sha256(body("tool-a.zip")).hexdigest()
        self.files[FBASE + "tool-a.sha256sums"] = f"{'0' * 64}  other.zip\n{sha}  tool-a.zip\n".encode()

    def open(self, url, headers=None):
        headers = headers or {}
        self.requests.append((url, dict(headers)))
        if not url.startswith("https://"):
            raise stage.FetchError(f"not an HTTPS URL: {url}")
        if url not in self.files:
            raise stage.FetchError(f"{url}: HTTP 404")
        data = self.files[url]
        if headers.get("Range") == "bytes=0-0":
            return _Resp(data[:1], 206, {"Content-Range": f"bytes 0-0/{len(data)}"})
        return _Resp(data, 200, {"Content-Length": str(len(data))})

    def full_gets(self, url):
        return [h for u, h in self.requests if u == url and "Range" not in h]


class StageCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = self.tmp.name
        self.out = os.path.join(self.dir, "out")
        self.server = Server()
        orig = stage._open
        stage._open = self.server.open
        self.addCleanup(setattr, stage, "_open", orig)
        with open(os.path.join(FIX, "manifest.json"), encoding="utf-8") as f:
            self.manifest = json.load(f)
        with open(os.path.join(FIX, "rel1-report.json"), encoding="utf-8") as f:
            self.report = json.load(f)
        self.module = os.path.join(self.dir, "antumbra-module-0.1.0.zip")
        self.welcome = os.path.join(self.dir, "app-debug.apk")
        for p in (self.module, self.welcome):
            with open(p, "wb") as f:
                f.write(body(os.path.basename(p)))

    def without_todo(self):
        self.manifest["files"] = [f for f in self.manifest["files"] if "todo" not in f]

    def run_stage(self, *extra, builds=True):
        mp = os.path.join(self.dir, "manifest.json")
        rp = os.path.join(self.dir, "report.json")
        with open(mp, "w", encoding="utf-8") as f:
            json.dump(self.manifest, f)
        with open(rp, "w", encoding="utf-8") as f:
            json.dump(self.report, f)
        args = ["--manifest", mp, "--lineage-report", rp, "--out", self.out]
        if builds:
            args += ["--module", self.module, "--welcome", self.welcome, "--build-run", "61",
                     "--build-commit", "97e8ad78fa0f16b5662e013ab766d50a61894a78"]
        args += extra  # last, so that a test's option wins
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            code = stage.main(args)
        with open(os.path.join(self.out, "stage-report.json"), encoding="utf-8") as f:
            rep = json.load(f)
        return code, rep

    def state(self, rep, ident):
        return next(r for r in rep["files"] if r["id"] == ident)

    def staged(self):
        return sorted(os.listdir(os.path.join(self.out, "files")))

    # -- the whole stage --------------------------------------------------

    def test_pass(self):
        self.without_todo()
        code, rep = self.run_stage()
        self.assertEqual((code, rep["status"]), (0, "pass"))
        self.assertEqual(self.staged(), sorted([ZIP, "boot.img", "vbmeta.img", "build-manifest.xml", "tool-a.zip",
                                                "antumbra-module-0.1.0.zip", "antumbra-welcome-debug.apk",
                                                "SHA256SUMS"]))
        with open(os.path.join(self.out, "files", "SHA256SUMS"), encoding="utf-8") as f:
            sums = dict(reversed(ln.split("  ")) for ln in f.read().splitlines())
        for name, sha in sums.items():
            with open(os.path.join(self.out, "files", name), "rb") as f:
                self.assertEqual(hashlib.sha256(f.read()).hexdigest(), sha, name)
        self.assertEqual(sums["antumbra-welcome-debug.apk"], hashlib.sha256(body("app-debug.apk")).hexdigest())
        self.assertNotIn("vendor-tools.zip", sums)
        with open(os.path.join(self.out, "SHA256SUMS-official"), encoding="utf-8") as f:
            self.assertEqual(f.read(), f"{hashlib.sha256(body('vendor-tools.zip')).hexdigest()}  vendor-tools.zip\n")
        self.assertEqual(self.state(rep, "vendor-tools")["state"], "listed")
        self.assertIn("equals the publisher's checksums file", self.state(rep, "tool-a")["detail"])
        with open(os.path.join(self.out, "STAGE.md"), encoding="utf-8") as f:
            md = f.read()
        self.assertIn("**PASS**", md)
        self.assertIn(hashlib.sha256(body("vendor-tools.zip")).hexdigest(), md)
        self.assertIn("listed only", md)
        self.assertIn("Antumbra Android run #61", md)

    def test_only_the_wanted_lineage_files(self):
        self.without_todo()
        code, rep = self.run_stage()
        self.assertEqual(code, 0)
        self.assertFalse(any(u.endswith("dtbo.img") for u, _ in self.server.requests))
        ids = [r["id"] for r in rep["files"] if r["group"] == "LineageOS"]
        self.assertEqual(ids, ["lineage-zip", "lineage-boot-img", "lineage-vbmeta-img", "lineage-build-manifest-xml"])

    # -- fail closed --------------------------------------------------------

    def test_hash_mismatch_fails_and_deletes(self):
        self.without_todo()
        data = bytearray(body("tool-a.zip"))
        data[10] ^= 1
        self.server.files[FBASE + "tool-a.zip"] = bytes(data)
        code, rep = self.run_stage()
        self.assertEqual((code, rep["status"]), (1, "fail"))
        r = self.state(rep, "tool-a")
        self.assertEqual(r["state"], "fail")
        self.assertIn("SHA-256", r["detail"])
        self.assertNotIn("tool-a.zip", self.staged())
        self.assertFalse(any(n.endswith(".part") for n in self.staged()))
        with open(os.path.join(self.out, "files", "SHA256SUMS"), encoding="utf-8") as f:
            self.assertNotIn("tool-a.zip", f.read())

    def test_lineage_hash_mismatch_fails(self):
        self.without_todo()
        self.server.files[LBASE + "vbmeta.img"] = body("boot.img")[:len(body("vbmeta.img"))]
        code, rep = self.run_stage()
        self.assertEqual(code, 1)
        self.assertEqual(self.state(rep, "lineage-vbmeta-img")["state"], "fail")
        self.assertNotIn("vbmeta.img", self.staged())

    def test_size_mismatch_fails(self):
        self.without_todo()
        self.server.files[FBASE + "tool-a.zip"] = body("tool-a.zip") + b"x"
        code, rep = self.run_stage()
        self.assertEqual(code, 1)
        self.assertIn("more than the pinned", self.state(rep, "tool-a")["detail"])
        self.assertNotIn("tool-a.zip", self.staged())

    def test_short_file_fails(self):
        self.without_todo()
        self.server.files[FBASE + "tool-a.zip"] = body("tool-a.zip")[:-1]
        code, rep = self.run_stage()
        self.assertEqual(code, 1)
        self.assertIn("bytes,", self.state(rep, "tool-a")["detail"])

    def test_published_checksums_disagree_fails(self):
        self.without_todo()
        self.server.files[FBASE + "tool-a.sha256sums"] = f"{'1' * 64}  tool-a.zip\n".encode()
        code, rep = self.run_stage()
        self.assertEqual(code, 1)
        self.assertIn("published checksums", self.state(rep, "tool-a")["detail"])
        self.assertNotIn("tool-a.zip", self.staged())

    def test_unreachable_url_fails(self):
        self.without_todo()
        del self.server.files[FBASE + "vendor-tools.zip"]
        code, rep = self.run_stage()
        self.assertEqual(code, 1)
        self.assertIn("HTTP 404", self.state(rep, "vendor-tools")["detail"])

    def test_https_only(self):
        # The real _open (not the stand-in) refuses a plain HTTP URL before any connection.
        with self.assertRaises(stage.FetchError):
            _REAL_OPEN("http://files.example.org/tool-a.zip")

    # -- mirror: false ------------------------------------------------------

    def test_listed_only_never_downloaded(self):
        self.without_todo()
        code, rep = self.run_stage()
        self.assertEqual(code, 0)
        url = FBASE + "vendor-tools.zip"
        reqs = [h for u, h in self.server.requests if u == url]
        self.assertEqual(reqs, [{"Range": "bytes=0-0"}])
        self.assertEqual(self.server.full_gets(url), [])
        self.assertNotIn("vendor-tools.zip", self.staged())

    def test_listed_only_size_mismatch_fails(self):
        self.without_todo()
        self.server.files[FBASE + "vendor-tools.zip"] = body("vendor-tools.zip") + b"!"
        code, rep = self.run_stage()
        self.assertEqual(code, 1)
        self.assertIn("pinned", self.state(rep, "vendor-tools")["detail"])
        self.assertEqual(self.server.full_gets(FBASE + "vendor-tools.zip"), [])

    def test_verify_all_hashes_but_never_keeps(self):
        self.without_todo()
        code, rep = self.run_stage("--verify-all")
        self.assertEqual(code, 0)
        self.assertEqual(self.state(rep, "vendor-tools")["state"], "listed-verified")
        self.assertEqual(len(self.server.full_gets(FBASE + "vendor-tools.zip")), 1)
        self.assertNotIn("vendor-tools.zip", self.staged())

    def test_verify_all_checks_sha1(self):
        self.without_todo()
        f = next(x for x in self.manifest["files"] if x["id"] == "vendor-tools")
        f["sha1"] = "0" * 40
        code, rep = self.run_stage("--verify-all")
        self.assertEqual(code, 1)
        self.assertIn("SHA-1", self.state(rep, "vendor-tools")["detail"])

    # -- incomplete ---------------------------------------------------------

    def test_todo_makes_it_incomplete(self):
        code, rep = self.run_stage()
        self.assertEqual((code, rep["status"]), (3, "incomplete"))
        self.assertEqual(self.state(rep, "vendor-firmware")["state"], "todo")
        with open(os.path.join(self.out, "STAGE.md"), encoding="utf-8") as f:
            md = f.read()
        self.assertIn("**INCOMPLETE**", md)
        self.assertIn("**TODO**", md)

    def test_no_download_is_incomplete_and_downloads_nothing(self):
        self.without_todo()
        code, rep = self.run_stage("--no-download")
        self.assertEqual(code, 3)
        big = [u for u, h in self.server.requests if "Range" not in h and not u.endswith(".sha256sums")]
        self.assertEqual(big, [])
        self.assertEqual(self.state(rep, "lineage-zip")["state"], "not-downloaded")

    def test_max_size(self):
        self.without_todo()
        code, rep = self.run_stage("--max-size", str(len(body("vbmeta.img"))))
        self.assertEqual(code, 3)
        self.assertEqual(self.state(rep, "lineage-vbmeta-img")["state"], "mirrored")
        self.assertEqual(self.state(rep, "lineage-zip")["state"], "not-downloaded")

    def test_missing_builds_incomplete(self):
        self.without_todo()
        code, rep = self.run_stage(builds=False)
        self.assertEqual(code, 3)
        self.assertEqual(self.state(rep, "antumbra-module")["state"], "missing")

    def test_build_with_wrong_name_fails(self):
        self.without_todo()
        os.rename(self.welcome, os.path.join(self.dir, "other.apk"))
        self.welcome = os.path.join(self.dir, "other.apk")
        code, rep = self.run_stage()
        self.assertEqual(code, 1)
        self.assertEqual(self.state(rep, "antumbra-welcome")["state"], "fail")

    def test_rel1_report_not_passing(self):
        self.without_todo()
        for status, mode in (("fail", "full"), ("no_build", "full"), ("pass", "metadata")):
            self.report["status"], self.report["mode"] = status, mode
            code, rep = self.run_stage()
            self.assertEqual(code, 3, (status, mode))
            self.assertEqual(self.state(rep, "lineage-zip")["state"], "missing")
            self.assertNotIn(ZIP, self.staged())

    def test_rel1_report_missing_file(self):
        self.without_todo()
        self.report["build"]["files"] = [f for f in self.report["build"]["files"] if f["filename"] != "boot.img"]
        code, rep = self.run_stage()
        self.assertEqual(code, 3)
        self.assertIn("no boot.img", self.state(rep, "lineage-boot-img")["detail"])

    # -- malformed input fails closed -------------------------------------

    def assert_malformed(self, mutate=None, raw=None, report=False):
        if mutate:
            mutate(self.report if report else self.manifest)
        if raw is not None:
            mp = os.path.join(self.dir, "manifest.json")
            with open(mp, "w", encoding="utf-8") as f:
                f.write(raw)
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                code = stage.main(["--manifest", mp, "--out", self.out])
        else:
            code, _ = self.run_stage()
        self.assertEqual(code, 2)
        self.assertEqual(self.server.requests, [], "nothing is fetched from a malformed manifest")
        self.assertFalse(os.path.exists(os.path.join(self.out, "files")))
        with open(os.path.join(self.out, "stage-report.json"), encoding="utf-8") as f:
            self.assertEqual(json.load(f)["status"], "error")

    def test_malformed_not_json(self):
        self.assert_malformed(raw="{ not json")

    def test_malformed_schema(self):
        self.assert_malformed(lambda m: m.update(schema=2))

    def test_malformed_mirror_of_proprietary(self):
        self.assert_malformed(lambda m: m["files"][1].update(mirror=True))

    def test_malformed_bad_hash(self):
        self.assert_malformed(lambda m: m["files"][0].update(sha256="ABC"))

    def test_malformed_http_url(self):
        self.assert_malformed(lambda m: m["files"][0].update(url="http://files.example.org/tool-a.zip"))

    def test_malformed_todo_with_hash(self):
        self.assert_malformed(lambda m: m["files"][2].update(sha256="0" * 64))

    def test_malformed_unknown_key(self):
        self.assert_malformed(lambda m: m["files"][0].update(shasum="x"))

    def test_malformed_duplicate_id(self):
        self.assert_malformed(lambda m: m["files"].append(copy.deepcopy(m["files"][0])))

    def test_malformed_size(self):
        self.assert_malformed(lambda m: m["files"][0].update(size="12"))

    def test_malformed_unsafe_name(self):
        self.assert_malformed(lambda m: m["files"][0].update(name="../tool-a.zip"))

    def test_malformed_report_hash(self):
        self.assert_malformed(lambda r: r["build"]["files"][1].update(sha256="x" * 64), report=True)

    def test_malformed_report_other_device(self):
        self.assert_malformed(lambda r: r.update(device="guacamole"), report=True)

    def test_malformed_report_zip_url(self):
        self.assert_malformed(lambda r: r["build"]["zip"].update(url="http://mirror.example.org/" + ZIP), report=True)

    def test_malformed_build_commit(self):
        code, _ = self.run_stage("--build-commit", "97e8ad7")
        self.assertEqual(code, 2)




class TheRealManifest(unittest.TestCase):
    """stage.json itself: valid, and nothing proprietary mirrored."""

    def setUp(self):
        with open(os.path.join(HERE, "..", "stage.json"), encoding="utf-8") as f:
            self.m = stage.parse_manifest(json.load(f))

    def test_groups(self):
        groups = {f["group"] for f in self.m["files"]}
        self.assertEqual(groups, {"Magisk", "payload-dumper-go", "platform-tools", "OxygenOS"})
        self.assertEqual(self.m["lineage"]["files"],
                         ["zip", "boot.img", "dtbo.img", "vbmeta.img", "recovery.img", "build-manifest.xml"])

    def test_proprietary_listed_only(self):
        for f in self.m["files"]:
            if f["group"] in ("OxygenOS", "platform-tools"):
                self.assertFalse(f["mirror"], f["id"])
                self.assertFalse(f["redistributable"], f["id"])
            else:
                self.assertTrue(f["mirror"], f["id"])

    def test_oxygenos_rows_for_the_installed_model(self):
        # The install is for HD1911 only, on OxygenOS 12: its latest full package, no rollback, no other model's.
        rows = [f for f in self.m["files"] if f["group"] == "OxygenOS"]
        self.assertEqual([f["platform"] for f in rows], ["HD1911"])
        latest = next(f for f in rows if f["id"] == "oxygenos-oos12-latest-hd1911")
        self.assertNotIn("todo", latest)
        self.assertEqual(len(latest["md5"]), 32)

    def test_magisk_pinned(self):
        f = next(f for f in self.m["files"] if f["id"] == "magisk")
        self.assertEqual(f["version"], "v31.0")
        self.assertTrue(f["url"].startswith("https://github.com/topjohnwu/Magisk/releases/download/v31.0/"))


if __name__ == "__main__":
    unittest.main()
