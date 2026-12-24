"""Tests for release/rc.sh (REL5, the release candidate): the version both
parts must share, the install files and READ-ME-FIRST.txt, the rehearsal
lookup and the summary's label.

rc.sh runs from a copy in a throwaway tree (release/, module/, welcome/,
docs/), so the versions can be changed freely. The rehearsal lookup runs
against a stand-in `gh` that applies the real `--jq` filter with jq
(skipped without jq). No network.

    cd antumbra/android/release/tests && python3 -B -m unittest -v test_rc
"""

import json
import os
import shutil
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
RELEASE = os.path.dirname(HERE)
ANDROID = os.path.dirname(RELEASE)
REPO = "owner/repo"
BRANCH = "work-branch"

FAKE_GH = """#!/bin/sh
[ "$1" = api ] || exit 2
key=$(printf '%s' "$2" | tr -c 'A-Za-z0-9' '_')
f="$FAKE_GH_DIR/$key.json"
[ -f "$f" ] || { echo "no fixture for $2" >&2; exit 1; }
exec jq -r "$4" "$f"
"""


class Tree(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="antumbra-rc-test.")
        self.root = os.path.join(self.tmp, "android")
        for d in ("release", "module", "welcome/app", "docs"):
            os.makedirs(os.path.join(self.root, d))
        for f in ("rc.sh", "install-phone.sh", "stage.json"):
            shutil.copy2(os.path.join(RELEASE, f), os.path.join(self.root, "release", f))
        shutil.copy2(os.path.join(ANDROID, "docs", "install.md"), os.path.join(self.root, "docs", "install.md"))
        self.rc = os.path.join(self.root, "release", "rc.sh")
        self.versions("1.2.3-rc.4", "1.2.3-rc.4")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def versions(self, module, welcome):
        with open(os.path.join(self.root, "module", "module.prop"), "w") as f:
            f.write(f"id=antumbra\nname=Antumbra\nversion={module}\nversionCode=1\n")
        with open(os.path.join(self.root, "welcome", "app", "build.gradle.kts"), "w") as f:
            f.write(f'android {{\n    defaultConfig {{\n        versionCode = 1\n        versionName = "{welcome}"\n    }}\n}}\n')

    def run_rc(self, *args, env=None):
        e = dict(os.environ)
        e.update(env or {})
        return subprocess.run(["bash", self.rc, *args], capture_output=True, text=True, env=e)


class Version(Tree):
    def test_the_shared_version(self):
        r = self.run_rc("version")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout, "1.2.3-rc.4\n")

    def test_a_release(self):
        self.versions("1.0.0", "1.0.0")
        self.assertEqual(self.run_rc("version").stdout, "1.0.0\n")

    def test_parts_that_disagree(self):
        self.versions("1.2.3-rc.4", "1.2.3-rc.5")
        r = self.run_rc("version")
        self.assertEqual(r.returncode, 1)
        self.assertIn("the module is 1.2.3-rc.4 but Welcome is 1.2.3-rc.5", r.stderr)

    def test_not_a_release_version(self):
        for v in ("0.1.0-dev", "1.2", "1.2.3-rc", "1.2.3-beta.1", "1.2.3 ", "x"):
            with self.subTest(v=v):
                self.versions(v, v)
                r = self.run_rc("version")
                self.assertEqual(r.returncode, 1, v)
                self.assertEqual(r.stdout, "")

    def test_the_real_tree_agrees(self):
        r = subprocess.run(["bash", os.path.join(RELEASE, "rc.sh"), "version"], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)


class Extras(Tree):
    def test_the_install_files(self):
        out = os.path.join(self.tmp, "out")
        r = self.run_rc("extras", out, "1.2.3-rc.4")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(sorted(os.listdir(out)),
                         ["READ-ME-FIRST.txt", "install-phone.sh", "install.md", "stage.json"])
        self.assertTrue(os.access(os.path.join(out, "install-phone.sh"), os.X_OK))
        with open(os.path.join(out, "stage.json")) as f:
            json.load(f)
        with open(os.path.join(out, "READ-ME-FIRST.txt")) as f:
            text = f.read()
        self.assertTrue(text.startswith("Antumbra 1.2.3-rc.4 for the OnePlus 7T Pro (hotdog)\n"))
        # The names sign.sh gives the files, and the keys from the person's checkout.
        self.assertIn("antumbra-module-1.2.3-rc.4.zip", text)
        self.assertIn("antumbra-welcome-1.2.3-rc.4-testonly.apk", text)
        self.assertIn("ANTUMBRA_PUBLIC_KEYS=<checkout>/antumbra/android/release/keys/public \\\n", text)
        self.assertIn("--sums SHA256SUMS", text)
        self.assertIn("sha256sum -c SHA256SUMS", text)
        # No tab left over from the heredoc, and nothing personal.
        self.assertNotIn("\t", text)
        self.assertNotIn("@", text)

    def test_an_unsigned_preview_names_its_files(self):
        # sign.sh has already written the preview's files: READ-ME-FIRST.txt
        # names those, and says plainly that it is not a release candidate.
        out = os.path.join(self.tmp, "out")
        os.makedirs(out)
        for name in ("antumbra-module-1.2.3-rc.4-unsigned-preview.zip",
                     "antumbra-welcome-1.2.3-rc.4-testonly-unsigned-preview.apk"):
            open(os.path.join(out, name), "w").close()
        r = self.run_rc("extras", out, "1.2.3-rc.4")
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(os.path.join(out, "READ-ME-FIRST.txt")) as f:
            text = f.read()
        self.assertTrue(text.startswith("Antumbra 1.2.3-rc.4 for the OnePlus 7T Pro (hotdog)\n\nUNSIGNED PREVIEW: "))
        self.assertIn("--module antumbra-module-1.2.3-rc.4-unsigned-preview.zip \\\n", text)
        self.assertIn("--welcome antumbra-welcome-1.2.3-rc.4-testonly-unsigned-preview.apk --sums", text)
        self.assertNotIn("antumbra-module-1.2.3-rc.4.zip", text)
        self.assertNotIn("\t", text)

    def test_a_signed_candidate_has_no_preview_note(self):
        out = os.path.join(self.tmp, "out")
        r = self.run_rc("extras", out, "1.2.3-rc.4")
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(os.path.join(out, "READ-ME-FIRST.txt")) as f:
            text = f.read()
        self.assertNotIn("UNSIGNED", text.split("Before anything else")[0])
        self.assertNotIn("unsigned-preview", text)

    def test_a_bad_version(self):
        r = self.run_rc("extras", os.path.join(self.tmp, "out"), "1.2.3; rm -rf /")
        self.assertEqual(r.returncode, 1)
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "out")))


@unittest.skipUnless(shutil.which("jq"), "needs jq")
class Rehearsal(Tree):
    def setUp(self):
        super().setUp()
        self.bin = os.path.join(self.tmp, "bin")
        self.fixtures = os.path.join(self.tmp, "fixtures")
        os.makedirs(self.bin)
        os.makedirs(self.fixtures)
        with open(os.path.join(self.bin, "gh"), "w") as f:
            f.write(FAKE_GH)
        os.chmod(os.path.join(self.bin, "gh"), 0o755)

    def runs(self, entries):
        path = f"repos/{REPO}/actions/workflows/antumbra-rehearsal.yml/runs?branch={BRANCH}&status=success&per_page=1"
        key = "".join(c if c.isalnum() else "_" for c in path)
        with open(os.path.join(self.fixtures, key + ".json"), "w") as f:
            json.dump({"workflow_runs": entries}, f)

    def lookup(self):
        return self.run_rc("rehearsal", env={"PATH": self.bin + os.pathsep + os.environ["PATH"],
                                             "FAKE_GH_DIR": self.fixtures, "GH_REPO": REPO, "RC_BRANCH": BRANCH})

    def test_the_newest_rehearsal(self):
        self.runs([{"run_number": 7, "head_sha": "a" * 40, "created_at": "2026-12-20T03:00:00Z"}])
        r = self.lookup()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout, f"number=7\nsha={'a' * 40}\ncreated=2026-12-20\n")

    def test_none_yet(self):
        self.runs([])
        self.assertEqual(self.lookup().stdout, "number=none\n")

    def test_malformed(self):
        self.runs([{"run_number": "7; x", "head_sha": "a" * 40, "created_at": "2026-12-20T03:00:00Z"}])
        self.assertEqual(self.lookup().returncode, 1)


class Summary(Tree):
    def summary(self, signed, rehearsal):
        out = os.path.join(self.tmp, "out")
        os.makedirs(out, exist_ok=True)
        for name in ("SHA256SUMS", "READ-ME-FIRST.txt"):
            with open(os.path.join(out, name), "w") as f:
                f.write("x\n")
        if signed:
            with open(os.path.join(out, "SHA256SUMS.sig"), "wb") as f:
                f.write(b"\0" * 64)
        verify = os.path.join(self.tmp, "verify.txt")
        with open(verify, "w") as f:
            f.write("- checks\n")
        r = self.run_rc("summary", out, verify, env={
            "RC_VERSION": "1.2.3-rc.4", "SOURCE_RUN_NUMBER": "98", "SOURCE_SHA": "b" * 40,
            "SOURCE_CREATED": "2026-12-23", "REHEARSAL": rehearsal, "ARTIFACT_NAME": "antumbra-rc-1.2.3-rc.4-1"})
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout

    def test_signed(self):
        s = self.summary(True, f"number=7 sha={'c' * 40} created=2026-12-20 ")
        self.assertTrue(s.startswith("## Antumbra 1.2.3-rc.4: release candidate, signed\n"))
        self.assertIn("passed in run #7 (commit `cccccccccccc`, 2026-12-20)", s)
        self.assertIn("Antumbra Android run #98 (commit `bbbbbbbbbbbb`", s)

    def test_unsigned_is_not_a_candidate(self):
        s = self.summary(False, "number=none ")
        self.assertTrue(s.startswith("## Antumbra 1.2.3-rc.4: UNSIGNED PREVIEW, not yet a release candidate\n"))
        self.assertIn("**none has passed yet**", s)


if __name__ == "__main__":
    unittest.main()
