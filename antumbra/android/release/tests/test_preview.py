"""Tests for release/preview.sh (REL2): choosing the build, provenance and
the summary's label.

find-build runs against a stand-in `gh` that answers from JSON fixtures
written here and applies the real `--jq` filter with jq (skipped without
jq). No network.

    cd antumbra/android/release/tests && python3 -B -m unittest -v test_preview
"""

import json
import os
import shutil
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
PREVIEW = os.path.join(os.path.dirname(HERE), "preview.sh")
REPO = "owner/repo"
BRANCH = "work-branch"

FAKE_GH = """#!/bin/sh
# gh api PATH --jq FILTER: the fixture for PATH, through jq.
[ "$1" = api ] || exit 2
key=$(printf '%s' "$2" | tr -c 'A-Za-z0-9' '_')
f="$FAKE_GH_DIR/$key.json"
[ -f "$f" ] || { echo "no fixture for $2" >&2; exit 1; }
exec jq -r "$4" "$f"
"""


def run_entry(rid, number, sha, repo=REPO, event="push", branch=BRANCH, created="2026-12-01T10:00:00Z"):
    return {"id": rid, "run_number": number, "head_sha": sha, "created_at": created, "event": event,
            "head_branch": branch, "head_repository": {"full_name": repo}, "repository": {"full_name": REPO}}


@unittest.skipUnless(shutil.which("jq"), "needs jq")
class FindBuild(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="antumbra-preview-test.")
        self.bin = os.path.join(self.tmp, "bin")
        self.fixtures = os.path.join(self.tmp, "fixtures")
        os.makedirs(self.bin)
        os.makedirs(self.fixtures)
        with open(os.path.join(self.bin, "gh"), "w") as f:
            f.write(FAKE_GH)
        os.chmod(os.path.join(self.bin, "gh"), 0o755)
        self.summary = os.path.join(self.tmp, "summary.md")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def fixture(self, path, data):
        key = "".join(c if c.isalnum() else "_" for c in path)
        with open(os.path.join(self.fixtures, key + ".json"), "w") as f:
            json.dump(data, f)

    def runs(self, entries):
        self.fixture(f"repos/{REPO}/actions/workflows/antumbra-android.yml/runs?branch={BRANCH}&status=success"
                     "&per_page=30", {"workflow_runs": entries})

    def compare(self, sha, status):
        self.fixture(f"repos/{REPO}/compare/{sha}...{BRANCH}", {"status": status})

    def artifacts(self, rid, number, expired):
        self.fixture(f"repos/{REPO}/actions/runs/{rid}/artifacts?per_page=100", {"artifacts": [
            {"name": f"antumbra-android-welcome-{number}", "expired": False},
            {"name": f"antumbra-android-module-{number}", "expired": expired}]})

    def find(self):
        env = dict(os.environ, PATH=self.bin + ":" + os.environ["PATH"], FAKE_GH_DIR=self.fixtures,
                   GH_REPO=REPO, PREVIEW_BRANCH=BRANCH, GITHUB_STEP_SUMMARY=self.summary)
        return subprocess.run(["bash", PREVIEW, "find-build"], env=env, capture_output=True, text=True)

    def test_newest_run_on_the_branch(self):
        a, b, c = "a" * 40, "b" * 40, "c" * 40
        self.runs([run_entry(30, 3, a, repo="stranger/fork"), run_entry(20, 2, b), run_entry(10, 1, c)])
        self.compare(b, "diverged")
        self.compare(c, "ahead")
        self.artifacts(10, 1, False)
        r = self.find()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.split(), ["id=10", "number=1", f"sha={c}", "created=2026-12-01"])
        self.assertIn("not on work-branch any more", r.stderr)

    def test_expired_module(self):
        a = "a" * 40
        self.runs([run_entry(10, 7, a)])
        self.compare(a, "identical")
        self.artifacts(10, 7, True)
        r = self.find()
        self.assertEqual(r.returncode, 1)
        with open(self.summary) as f:
            text = f.read()
        self.assertIn("none this time", text)
        self.assertIn("older than the 5 days", text)

    def test_no_run(self):
        self.runs([run_entry(10, 7, "a" * 40, event="pull_request")])
        r = self.find()
        self.assertEqual(r.returncode, 1)
        self.assertIn("no successful run", r.stderr)


class Labels(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="antumbra-preview-test.")
        self.out = os.path.join(self.tmp, "out")
        os.makedirs(self.out)
        self.module = os.path.join(self.tmp, "m.zip")
        self.apk = os.path.join(self.tmp, "w.apk")
        for p in (self.module, self.apk):
            with open(p, "w") as f:
                f.write("x")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def provenance(self, signed):
        env = dict(os.environ, PREVIEW_SIGNED=signed, SOURCE_RUN_ID="99", SOURCE_RUN_NUMBER="12",
                   SOURCE_SHA="d" * 40, SOURCE_CREATED="2026-12-01")
        return subprocess.run(["bash", PREVIEW, "provenance", self.out, self.module, self.apk], env=env,
                              capture_output=True, text=True)

    def test_provenance(self):
        r = self.provenance("false")
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(os.path.join(self.out, "PROVENANCE.txt")) as f:
            text = f.read()
        self.assertIn("signing: UNSIGNED PREVIEW", text)
        self.assertIn("source commit: " + "d" * 40, text)
        self.assertIn("antumbra-android-module-12", text)
        self.assertIn("2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881", text)  # sha256("x")
        self.assertEqual(self.provenance("true").returncode, 0)
        with open(os.path.join(self.out, "PROVENANCE.txt")) as f:
            self.assertIn("signing: signed with Antumbra's keys", f.read())

    def test_provenance_needs_the_mode(self):
        r = self.provenance("")
        self.assertEqual(r.returncode, 1)

    def summary(self):
        verify = os.path.join(self.tmp, "verify.txt")
        with open(verify, "w") as f:
            f.write("- checked\n")
        return subprocess.run(["bash", PREVIEW, "summary", self.out, verify], capture_output=True, text=True,
                              env=dict(os.environ, SOURCE_SHA="d" * 40, ARTIFACT_NAME="antumbra-preview-2026-12-07",
                                       ATTESTATION="failure"))

    def test_summary_labels(self):
        r = self.summary()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("## Antumbra preview: UNSIGNED PREVIEW", r.stdout)
        self.assertIn("antumbra-preview-2026-12-07", r.stdout)
        self.assertIn("attestation: **failed**", r.stdout)
        with open(os.path.join(self.out, "SHA256SUMS.sig"), "wb") as f:
            f.write(b"\0" * 64)
        r = self.summary()
        self.assertIn("## Antumbra preview: signed", r.stdout)
        self.assertNotIn("UNSIGNED", r.stdout)


if __name__ == "__main__":
    unittest.main()
