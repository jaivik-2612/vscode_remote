#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Antumbra: stage every file the install needs, with its SHA-256 (queue item REL6).

Reads the pinned manifest stage.json (next to this script) and, for the
LineageOS build, the newest REL1 report (lineage-check.py's report.json).
Every file the install runbook (docs/install.md) names gets one row: its
version, official URL, size, SHA-256, licence and whether the project may
mirror it.

  mirror: true    freely redistributable files (LineageOS, Magisk,
                  payload-dumper-go, Antumbra's module and Welcome): each is
                  downloaded over HTTPS (redirects too) or, for Antumbra's
                  own builds, taken from a local file, and kept in
                  OUT/files/ only when its size and SHA-256 equal the pinned
                  ones. A mismatch deletes the file and fails.
  mirror: false   proprietary or licence-restricted files (OnePlus's
                  OxygenOS packages, Google's platform-tools): never kept.
                  Their URL is checked to answer, with the pinned size, by a
                  one-byte range request; with --verify-all they are
                  downloaded to a temporary directory, hashed and deleted.
  todo            a row whose URL or SHA-256 is not known yet: the stage is
                  then "incomplete", never "pass". A hash is never guessed.

Writes OUT/STAGE.md (the table the runbook points to), OUT/stage-report.json,
OUT/files/SHA256SUMS (the mirrored files; `sha256sum -c SHA256SUMS`) and
OUT/SHA256SUMS-official (the listed-only files, for checking a download from
the official URL: `sha256sum -c --ignore-missing SHA256SUMS-official`).

Exit status: 0 pass (every row verified); 1 a check failed (a size or a
hash differs, a URL does not answer); 2 the manifest, the REL1 report or the
arguments are malformed (nothing is used); 3 incomplete (a todo row, a
missing input, or a file not downloaded because of --no-download or
--max-size). Python 3 standard library only; run it with python3 -I.
"""

import argparse
import datetime
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
TIMEOUT = 120
CHUNK = 1 << 20
SMALL_LIMIT = 1 << 20  # a published checksums file or a REL1 report

SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
SHA1_RE = re.compile(r"^[0-9a-f]{40}$")
MD5_RE = re.compile(r"^[0-9a-f]{32}$")
SAFE_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+-]{0,200}$")
ID_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,63}$")
TEXT_RE = re.compile(r"^[^\x00-\x1f\x7f|`]{1,600}$")
DEVICE_RE = re.compile(r"^[a-z0-9_]{1,32}$")
VERSION_RE = re.compile(r"^\d{1,3}\.\d{1,3}$")
COMMIT_RE = re.compile(r"^[0-9a-f]{40}$")

FILE_KEYS = {"id", "group", "name", "version", "url", "size", "sha256", "sha1", "md5", "licence",
             "redistributable", "mirror", "source", "checksums_url", "platform", "todo"}
BUILD_KEYS = {"id", "group", "option", "pattern", "stage_name", "version", "artifact", "licence", "source"}
LINEAGE_KEYS = {"group", "device", "version", "files", "licence", "source"}
LINEAGE_FILES = {"zip", "boot.img", "dtbo.img", "vbmeta.img", "recovery.img", "super_empty.img",
                 "build-manifest.xml"}


class Malformed(Exception):
    """The manifest, a report or an argument is malformed: exit 2, nothing used."""


class FetchError(Exception):
    """A URL did not answer as expected."""


def _need(cond, msg):
    if not cond:
        raise Malformed(msg)


# --------------------------------------------------------------------------
# HTTPS only


class _HttpsOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urllib.parse.urlsplit(newurl).scheme != "https":
            raise FetchError(f"refused a redirect away from HTTPS: {newurl}")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


_OPENER = urllib.request.build_opener(_HttpsOnly())


def _open(url, headers=None):
    """Open an HTTPS URL; the tests replace this function."""
    if urllib.parse.urlsplit(url).scheme != "https":
        raise FetchError(f"not an HTTPS URL: {url}")
    req = urllib.request.Request(url, headers={"User-Agent": "antumbra-stage", **(headers or {})})
    try:
        return _OPENER.open(req, timeout=TIMEOUT)
    except urllib.error.HTTPError as e:
        raise FetchError(f"{url}: HTTP {e.code}") from None
    except (urllib.error.URLError, OSError) as e:
        raise FetchError(f"{url}: {getattr(e, 'reason', e)}") from None


def remote_size(url):
    """The size the server gives for url, from a one-byte range request (nothing more is read)."""
    with _open(url, {"Range": "bytes=0-0"}) as r:
        status = getattr(r, "status", 200)
        if status == 206:
            m = re.match(r"^bytes 0-0/(\d+)$", (r.headers.get("Content-Range") or "").strip())
            if not m:
                raise FetchError(f"{url}: no usable Content-Range in the range answer")
            return int(m.group(1))
        if status == 200:
            n = r.headers.get("Content-Length")
            if n is None or not n.strip().isdigit():
                raise FetchError(f"{url}: the server gives no size")
            return int(n)
        raise FetchError(f"{url}: HTTP {status}")


def fetch_small(url):
    with _open(url) as r:
        data = r.read(SMALL_LIMIT + 1)
    if len(data) > SMALL_LIMIT:
        raise FetchError(f"{url}: more than {SMALL_LIMIT} bytes")
    return data


def download(url, dest, size, sha256, sha1=None):
    """Stream url to dest; the file is kept only if its size and hashes match."""
    tmp = dest + ".part"
    h, h1, n = hashlib.sha256(), hashlib.sha1(), 0
    try:
        with _open(url) as r, open(tmp, "wb") as f:
            while True:
                b = r.read(CHUNK)
                if not b:
                    break
                n += len(b)
                if n > size:
                    raise FetchError(f"{url}: more than the pinned {size} bytes")
                h.update(b)
                h1.update(b)
                f.write(b)
        if n != size:
            raise FetchError(f"{url}: {n} bytes, {size} pinned")
        if h.hexdigest() != sha256:
            raise FetchError(f"{url}: SHA-256 {h.hexdigest()}, {sha256} pinned")
        if sha1 and h1.hexdigest() != sha1:
            raise FetchError(f"{url}: SHA-1 {h1.hexdigest()}, {sha1} published")
        os.replace(tmp, dest)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def hash_file(path):
    h, n = hashlib.sha256(), 0
    with open(path, "rb") as f:
        while True:
            b = f.read(CHUNK)
            if not b:
                break
            n += len(b)
            h.update(b)
    return h.hexdigest(), n


# --------------------------------------------------------------------------
# The manifest


def _https_url(u, where):
    _need(isinstance(u, str) and u.startswith("https://") and TEXT_RE.match(u) and " " not in u,
          f"{where}: bad url {u!r}")


def _text(v, where, key):
    _need(isinstance(v, str) and TEXT_RE.match(v), f"{where}: bad {key} {v!r}")


def parse_manifest(data):
    """stage.json -> dict; anything malformed or unsafe fails the whole manifest."""
    _need(isinstance(data, dict), "the manifest is not an object")
    _need(data.get("schema") == 1, "the manifest's schema is not 1")
    ids = set()

    lin = data.get("lineage")
    _need(isinstance(lin, dict) and set(lin) <= LINEAGE_KEYS, "lineage: not an object, or unknown keys")
    _need(isinstance(lin.get("device"), str) and DEVICE_RE.match(lin["device"]), "lineage: bad device")
    _need(isinstance(lin.get("version"), str) and VERSION_RE.match(lin["version"]), "lineage: bad version")
    _need(isinstance(lin.get("files"), list) and lin["files"] and set(lin["files"]) <= LINEAGE_FILES
          and len(set(lin["files"])) == len(lin["files"]), "lineage: bad files list")
    for k in ("group", "licence", "source"):
        _text(lin.get(k), "lineage", k)

    builds = data.get("builds")
    _need(isinstance(builds, list), "builds: not a list")
    for i, b in enumerate(builds):
        where = f"builds[{i}]"
        _need(isinstance(b, dict) and set(b) <= BUILD_KEYS, f"{where}: not an object, or unknown keys")
        _need(isinstance(b.get("id"), str) and ID_RE.match(b["id"]) and b["id"] not in ids, f"{where}: bad id")
        ids.add(b["id"])
        _need(b.get("option") in ("module", "welcome"), f"{where}: option is not module or welcome")
        try:
            re.compile(b.get("pattern"))
        except (re.error, TypeError):
            raise Malformed(f"{where}: bad pattern") from None
        _need(b["pattern"].startswith("^") and b["pattern"].endswith("$"), f"{where}: pattern not anchored")
        if "stage_name" in b:
            _need(isinstance(b["stage_name"], str) and SAFE_NAME.match(b["stage_name"]), f"{where}: bad stage_name")
        for k in ("group", "version", "artifact", "licence", "source"):
            _text(b.get(k), where, k)

    files = data.get("files")
    _need(isinstance(files, list) and files, "files: not a list, or empty")
    names = set()
    for i, f in enumerate(files):
        where = f"files[{i}]"
        _need(isinstance(f, dict) and set(f) <= FILE_KEYS, f"{where}: not an object, or unknown keys")
        _need(isinstance(f.get("id"), str) and ID_RE.match(f["id"]) and f["id"] not in ids, f"{where}: bad id")
        ids.add(f["id"])
        where = f"files[{i}] ({f['id']})"
        for k in ("group", "version", "licence", "source"):
            _text(f.get(k), where, k)
        _need(isinstance(f.get("redistributable"), bool), f"{where}: redistributable is not true or false")
        _need(isinstance(f.get("mirror"), bool), f"{where}: mirror is not true or false")
        # The hard rule: a file the project may not redistribute is never mirrored.
        _need(not f["mirror"] or f["redistributable"], f"{where}: mirror is true for a file that is not "
                                                       f"redistributable")
        if "platform" in f:
            _text(f["platform"], where, "platform")
        if "todo" in f:
            _text(f["todo"], where, "todo")
            _need(not f["mirror"], f"{where}: a todo row cannot be mirrored")
            for k in ("name", "url", "size", "sha256", "sha1", "md5", "checksums_url"):
                _need(f.get(k) is None, f"{where}: a todo row has {k}: record it only with the todo removed")
            continue
        _need(isinstance(f.get("name"), str) and SAFE_NAME.match(f["name"]) and f["name"] not in names,
              f"{where}: bad or repeated name")
        names.add(f["name"])
        _https_url(f.get("url"), where)
        _need(isinstance(f.get("size"), int) and not isinstance(f["size"], bool) and f["size"] > 0,
              f"{where}: bad size")
        _need(isinstance(f.get("sha256"), str) and SHA256_RE.match(f["sha256"]), f"{where}: bad sha256")
        if "sha1" in f:
            _need(isinstance(f["sha1"], str) and SHA1_RE.match(f["sha1"]), f"{where}: bad sha1")
        if "md5" in f:
            _need(isinstance(f["md5"], str) and MD5_RE.match(f["md5"]), f"{where}: bad md5")
        if "checksums_url" in f:
            _https_url(f["checksums_url"], where)
    return data


def parse_lineage_report(data, lin):
    """REL1's report.json -> the build's files for the stage, or (None, why) when nothing can be staged."""
    _need(isinstance(data, dict), "the REL1 report is not an object")
    _need(data.get("tool", "").startswith("antumbra lineage-check"), "the REL1 report is not lineage-check's")
    status, mode = data.get("status"), data.get("mode")
    _need(isinstance(status, str) and isinstance(mode, str), "the REL1 report has no status or mode")
    checked = data.get("checked_at")
    _need(isinstance(checked, str) and re.match(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$", checked),
          "the REL1 report: bad checked_at")
    if data.get("device") != lin["device"]:
        raise Malformed(f"the REL1 report is for {data.get('device')!r}, not {lin['device']}")
    if status != "pass":
        return None, f"the REL1 report's status is {status}: nothing statically checked to stage"
    if mode != "full":
        return None, "the REL1 report is a metadata-only check: the zip was not checked"
    b = data.get("build")
    _need(isinstance(b, dict), "the REL1 report has no build")
    _need(isinstance(b.get("version"), str) and VERSION_RE.match(b["version"]), "the REL1 report: bad version")
    if b["version"] != lin["version"]:
        return None, f"the REL1 report checked {b['version']}, not {lin['version']}"
    _need(isinstance(b.get("date"), str) and re.match(r"^\d{4}-\d\d-\d\d$", b["date"]), "the REL1 report: bad date")
    z = b.get("zip")
    _need(isinstance(z, dict) and isinstance(z.get("filename"), str), "the REL1 report: no zip")
    zre = re.compile(r"^lineage-" + re.escape(lin["version"]) + r"-" + b["date"].replace("-", "") +
                     r"-[a-z]+-" + re.escape(lin["device"]) + r"-signed\.zip$")
    _need(zre.match(z["filename"]), f"the REL1 report: zip name {z['filename']!r}")
    _https_url(z.get("url"), "the REL1 report's zip")
    _need(z["url"].rsplit("/", 1)[-1] == z["filename"], "the REL1 report: the zip URL names another file")
    base = z["url"].rsplit("/", 1)[0] + "/"
    files = b.get("files")
    _need(isinstance(files, list) and files, "the REL1 report: no files")
    seen = {}
    for f in files:
        _need(isinstance(f, dict), "the REL1 report: a file is not an object")
        name, sha, size = f.get("filename"), f.get("sha256"), f.get("size")
        _need(isinstance(name, str) and SAFE_NAME.match(name) and name not in seen, f"the REL1 report: bad file {name!r}")
        _need(isinstance(sha, str) and SHA256_RE.match(sha), f"the REL1 report: {name}: bad sha256")
        _need(isinstance(size, int) and not isinstance(size, bool) and size > 0, f"the REL1 report: {name}: bad size")
        url = f.get("url", base + name)
        _https_url(url, f"the REL1 report: {name}")
        _need(url.rsplit("/", 1)[-1] == name, f"the REL1 report: {name}: the URL names another file")
        seen[name] = {"name": name, "sha256": sha, "size": size, "url": url}
    _need(z["filename"] in seen and seen[z["filename"]]["sha256"] == z.get("sha256"),
          "the REL1 report: the zip's hash differs between its entries")
    out = []
    for want in lin["files"]:
        key = z["filename"] if want == "zip" else want
        if key not in seen:
            return None, f"the REL1 report's build lists no {want}"
        out.append({**seen[key], "want": want})
    return {"date": b["date"], "version": b["version"], "checked_at": checked, "files": out}, None


# --------------------------------------------------------------------------
# The stage


class Stage:
    def __init__(self, args):
        self.args = args
        self.rows = []
        self.problems = []

    def row(self, **kw):
        r = {"id": None, "group": None, "name": None, "version": None, "url": None, "size": None, "sha256": None,
             "licence": None, "mirror": False, "state": None, "detail": "", "source": ""}
        r.update(kw)
        self.rows.append(r)
        return r

    def fetch_into(self, r, files_dir, sha1=None):
        """Download a mirror:true row into files_dir, or only check its URL when downloads are off."""
        a = self.args
        if a.no_download or (a.max_size is not None and r["size"] > a.max_size):
            try:
                n = remote_size(r["url"])
            except FetchError as e:
                r.update(state="fail", detail=str(e))
                return
            if n != r["size"]:
                r.update(state="fail", detail=f"the server gives {n} bytes, {r['size']} pinned")
                return
            why = "--no-download" if a.no_download else f"larger than --max-size {a.max_size}"
            r.update(state="not-downloaded", detail=f"URL answers with the pinned size; not downloaded ({why})")
            return
        try:
            download(r["url"], os.path.join(files_dir, r["name"]), r["size"], r["sha256"], sha1)
        except FetchError as e:
            r.update(state="fail", detail=str(e))
            return
        r.update(state="mirrored", detail="downloaded; size and SHA-256 match")

    def check_listed(self, r, sha1=None):
        """A mirror:false row: its URL must answer with the pinned size; never kept."""
        try:
            n = remote_size(r["url"])
        except FetchError as e:
            r.update(state="fail", detail=str(e))
            return
        if n != r["size"]:
            r.update(state="fail", detail=f"the server gives {n} bytes, {r['size']} pinned")
            return
        if not self.args.verify_all:
            r.update(state="listed", detail="URL answers with the pinned size (not downloaded)")
            return
        with tempfile.TemporaryDirectory(prefix="verify-") as tmp:
            try:
                download(r["url"], os.path.join(tmp, r["name"]), r["size"], r["sha256"], sha1)
            except FetchError as e:
                r.update(state="fail", detail=str(e))
                return
        r.update(state="listed-verified", detail="downloaded to a temporary directory, hashes match, deleted")

    def check_published(self, r, f):
        """The publisher's own checksums file, when there is one, must give the pinned SHA-256."""
        if "checksums_url" not in f or r["state"] == "fail":
            return
        try:
            text = fetch_small(f["checksums_url"]).decode("utf-8", "replace")
        except FetchError as e:
            r.update(state="fail", detail=f"published checksums: {e}")
            return
        found = [ln.split()[0] for ln in text.splitlines() if len(ln.split()) == 2 and
                 ln.split()[1].lstrip("*") == f["name"]]
        if found != [f["sha256"]]:
            r.update(state="fail", detail=f"the published checksums give {found or 'nothing'} for {f['name']}")
            return
        r["detail"] += "; equals the publisher's checksums file"

    def run(self, manifest, report):
        a = self.args
        files_dir = os.path.join(a.out, "files")
        os.makedirs(files_dir, exist_ok=True)
        for old in os.listdir(files_dir):
            os.unlink(os.path.join(files_dir, old))

        lin = manifest["lineage"]
        build, why = (None, "no REL1 report given (--lineage-report)") if report is None else report
        if build is None:
            for want in lin["files"]:
                self.row(id=f"lineage-{want.replace('.', '-')}", group=lin["group"],
                         name=want if want != "zip" else f"lineage-{lin['version']}-<date>-nightly-{lin['device']}"
                                                         f"-signed.zip",
                         version=lin["version"], licence=lin["licence"], mirror=True, state="missing", detail=why,
                         source=lin["source"])
        else:
            for f in build["files"]:
                r = self.row(id=f"lineage-{f['want'].replace('.', '-')}", group=lin["group"], name=f["name"],
                             version=f"{build['version']} ({build['date']})", url=f["url"], size=f["size"],
                             sha256=f["sha256"], licence=lin["licence"], mirror=True,
                             source=f"{lin['source']}; REL1 checked it on {build['checked_at']}")
                self.fetch_into(r, files_dir)

        for b in manifest["builds"]:
            path = getattr(a, b["option"])
            r = self.row(id=b["id"], group=b["group"], version=b["version"], licence=b["licence"], mirror=True,
                         source=b["source"])
            if not path:
                r.update(name=b.get("stage_name"), state="missing",
                         detail=f"no file given (--{b['option']}); the {b['artifact']} artifact had expired or no "
                                f"successful run was found")
                continue
            base = os.path.basename(path)
            if not re.match(b["pattern"], base) or not os.path.isfile(path):
                r.update(name=base, state="fail", detail=f"{base}: not a file named as {b['pattern']}")
                continue
            name = b.get("stage_name", base)
            sha, size = hash_file(path)
            shutil.copyfile(path, os.path.join(files_dir, name))
            if hash_file(os.path.join(files_dir, name)) != (sha, size):
                r.update(name=name, state="fail", detail="the copy differs from the original")
                continue
            prov = f"{b['artifact']}"
            if a.build_run:
                prov = f"Antumbra Android run #{a.build_run}" + (f", commit {a.build_commit}" if a.build_commit else "")
            r.update(name=name, size=size, sha256=sha, url=None, state="mirrored",
                     detail=f"from {prov} ({base}); hashed here")

        for f in manifest["files"]:
            r = self.row(id=f["id"], group=f["group"], name=f.get("name"), version=f["version"], url=f.get("url"),
                         size=f.get("size"), sha256=f.get("sha256"), licence=f["licence"], mirror=f["mirror"],
                         source=f["source"], platform=f.get("platform"), md5=f.get("md5"))
            if "todo" in f:
                r.update(state="todo", detail=f["todo"])
                continue
            if f["mirror"]:
                self.fetch_into(r, files_dir, f.get("sha1"))
            else:
                self.check_listed(r, f.get("sha1"))
            self.check_published(r, f)
            if r["state"] == "fail" and f["mirror"]:
                p = os.path.join(files_dir, f["name"])
                if os.path.exists(p):
                    os.unlink(p)

        states = [r["state"] for r in self.rows]
        if "fail" in states:
            return "fail"
        if any(s in ("todo", "missing", "not-downloaded") for s in states):
            return "incomplete"
        return "pass"


# --------------------------------------------------------------------------
# Output


def _size(n):
    return "" if n is None else f"{n:,}".replace(",", " ")


def write_outputs(out, status, rows, meta):
    files_dir = os.path.join(out, "files")
    with open(os.path.join(files_dir, "SHA256SUMS"), "w", encoding="utf-8") as s:
        for r in rows:
            if r["state"] == "mirrored":
                s.write(f"{r['sha256']}  {r['name']}\n")
    with open(os.path.join(out, "SHA256SUMS-official"), "w", encoding="utf-8") as s:
        for r in rows:
            if not r["mirror"] and r["sha256"]:
                s.write(f"{r['sha256']}  {r['name']}\n")
    report = {"schema": 1, "tool": "antumbra stage (REL6)", "status": status, **meta, "files": rows}
    with open(os.path.join(out, "stage-report.json"), "w", encoding="utf-8") as f:
        json.dump(report, f, indent=1)
        f.write("\n")

    word = {"pass": "PASS", "fail": "FAIL", "incomplete": "INCOMPLETE"}[status]
    staged = {"mirrored": "mirrored", "listed": "listed only", "listed-verified": "listed only (hash checked)",
              "not-downloaded": "not downloaded", "todo": "**TODO**", "missing": "**missing**", "fail": "**FAILED**"}
    lines = ["# Antumbra install files (REL6)", "",
             f"**{word}**, staged {meta['staged_at']}. Every file the install runbook "
             "(`antumbra/android/docs/install.md`) needs, with its SHA-256.", "",
             "*Mirrored*: kept in this stage's `files/` (artifact `antumbra-stage-<run number>`), checked with "
             "`sha256sum -c SHA256SUMS`. *Listed only*: OnePlus's and Google's files are not redistributed by the "
             "project: download each from the URL given here and check it with "
             "`sha256sum -c --ignore-missing SHA256SUMS-official` (or `certutil -hashfile <file> SHA256` on Windows).",
             "", "| File | Version | Source | Size (bytes) | SHA-256 | Staged |", "|---|---|---|---|---|---|"]
    for r in rows:
        src = r["url"] or {"todo": "OnePlus (see *Not done*)", "missing": "(see *Not done*)"}.get(r["state"],
                                                                                         r["detail"])
        name = r["name"] or r["id"]
        plat = f" ({r['platform']})" if r.get("platform") else ""
        sha = f"`{r['sha256']}`" if r["sha256"] else "-"
        if r.get("md5"):
            sha += f" (MD5 `{r['md5']}`)"
        lines.append(f"| `{name}`{plat} | {r['version']} | {src} | {_size(r['size'])} | {sha} | "
                     f"{staged.get(r['state'], r['state'])} |")
    lines += ["", "## Sources and licences", ""]
    seen = set()
    for r in rows:
        note = (r["group"], r["licence"], r["source"])
        if note not in seen:
            seen.add(note)
            lines.append(f"- {r['group']} ({r['licence']}): {r['source']}.")
    open_rows = [r for r in rows if r["state"] in ("todo", "missing", "fail", "not-downloaded")]
    if open_rows:
        lines += ["", "## Not done", ""]
        for r in open_rows:
            lines.append(f"- `{r['name'] or r['id']}`: {r['state']}: {r['detail']}")
    lines += ["", "Mirrored files are kept 90 days, GitHub's longest retention; the monthly stage run "
              "re-stages them before they expire. LineageOS's source is named by its `build-manifest.xml`; "
              "Magisk's is its v31.0 tag; payload-dumper-go's its release tag; Antumbra's this repository.", ""]
    with open(os.path.join(out, "STAGE.md"), "w", encoding="utf-8") as f:
        f.write("\n".join(lines))


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    p.add_argument("--manifest", default=os.path.join(HERE, "stage.json"))
    p.add_argument("--lineage-report", help="REL1's report.json (lineage-check.py --out)")
    p.add_argument("--module", help="Antumbra's module zip, from the newest antumbra-android run")
    p.add_argument("--welcome", help="the Welcome APK, from the same run")
    p.add_argument("--build-run", help="that run's number (provenance)")
    p.add_argument("--build-commit", help="that run's commit (provenance)")
    p.add_argument("--out", required=True)
    p.add_argument("--no-download", action="store_true", help="download nothing; check every URL answers")
    p.add_argument("--max-size", type=int, help="download mirrored files up to this many bytes only")
    p.add_argument("--verify-all", action="store_true", help="also download the listed-only files to check "
                                                                "their hashes (deleted afterwards)")
    a = p.parse_args(argv)
    out = os.path.abspath(a.out)
    a.out = out
    os.makedirs(out, exist_ok=True)
    try:
        _need(a.build_run is None or re.match(r"^\d{1,9}$", a.build_run), "--build-run is not a number")
        _need(a.build_commit is None or COMMIT_RE.match(a.build_commit), "--build-commit is not a full commit id")
        _need(a.max_size is None or a.max_size >= 0, "--max-size is negative")
        try:
            with open(a.manifest, "rb") as f:
                manifest = parse_manifest(json.loads(f.read(SMALL_LIMIT)))
        except (OSError, ValueError) as e:
            raise Malformed(f"the manifest {a.manifest}: {e}") from None
        report = None
        if a.lineage_report:
            try:
                with open(a.lineage_report, "rb") as f:
                    raw = json.loads(f.read(8 * SMALL_LIMIT))
            except (OSError, ValueError) as e:
                raise Malformed(f"the REL1 report {a.lineage_report}: {e}") from None
            report = parse_lineage_report(raw, manifest["lineage"])
    except Malformed as e:
        print(f"stage: malformed, nothing staged: {e}", file=sys.stderr)
        with open(os.path.join(out, "stage-report.json"), "w", encoding="utf-8") as f:
            json.dump({"schema": 1, "tool": "antumbra stage (REL6)", "status": "error", "error": str(e)}, f)
        return 2
    st = Stage(a)
    status = st.run(manifest, report)
    meta = {"staged_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "options": {"no_download": a.no_download, "max_size": a.max_size, "verify_all": a.verify_all},
            "lineage_report": a.lineage_report and os.path.basename(a.lineage_report),
            "build_run": a.build_run, "build_commit": a.build_commit}
    write_outputs(out, status, st.rows, meta)
    for r in st.rows:
        print(f"{r['state']:>16}  {r['name'] or r['id']}  {r['detail']}")
    print(f"stage: {status}")
    return {"pass": 0, "fail": 1, "incomplete": 3}[status]


if __name__ == "__main__":
    sys.exit(main())
