"""Tests for release/keys/generate-keys.sh (REL3).

A dry run in a temporary directory with a test passphrase given through
ANTUMBRA_KEYGEN_TEST_PASSPHRASE, the hook only tests use. The keys made
here are thrown away with the directory. Needs openssl (3.x) and keytool;
skips without them. The Go case also needs go.

    cd antumbra/android/release/tests && python3 -B -m unittest -v test_keys
"""

import base64
import hashlib
import os
import re
import shutil
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
RELEASE = os.path.dirname(HERE)
GENERATE = os.path.join(RELEASE, "keys", "generate-keys.sh")
COMMITTED_README = os.path.join(RELEASE, "keys", "public", "README.md")
PASSPHRASE = "test only: correct horse battery staple"
SECRETS = ["ANTUMBRA_APP_KEYSTORE", "ANTUMBRA_APP_KEYSTORE_PASSWORD", "ANTUMBRA_INDEX_KEYSTORE",
           "ANTUMBRA_INDEX_KEYSTORE_PASSWORD", "ANTUMBRA_BLOCKLIST_KEY", "ANTUMBRA_MODULE_KEY"]
PUBLIC = ["README.md", "app-cert.pem", "blocklist-ed25519.pub.pem", "fingerprints.txt", "index-cert.pem",
          "module-ed25519.pub.pem"]


def have_tools():
    return shutil.which("openssl") and shutil.which("keytool")


def run_generate(out, passphrase=PASSPHRASE, env_extra=None, cwd=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("ANTUMBRA_")}
    if passphrase is not None:
        env["ANTUMBRA_KEYGEN_TEST_PASSPHRASE"] = passphrase
    env.update(env_extra or {})
    # A new session: no controlling terminal, so /dev/tty cannot be opened.
    return subprocess.run(["sh", GENERATE, out], env=env, cwd=cwd, stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, start_new_session=True, timeout=300)


def sha256(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def read(path, mode="r"):
    with open(path, mode) as f:
        return f.read()


@unittest.skipUnless(have_tools(), "needs openssl and keytool")
class GenerateKeys(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="antumbra-keys-test.")
        cls.out = os.path.join(cls.tmp, "keys")
        cls.result = run_generate(cls.out)
        if cls.result.returncode != 0:
            raise AssertionError("generate-keys.sh failed:\n" + cls.result.stdout + cls.result.stderr)
        cls.secrets = {name: read(os.path.join(cls.out, "secrets", name)) for name in SECRETS}
        cls.fp = dict(line.split("=", 1) for line in read(os.path.join(cls.out, "public", "fingerprints.txt"))
                      .splitlines() if line and not line.startswith("#"))

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def backup(self):
        names = [n for n in os.listdir(self.out) if n.endswith(".tar.enc")]
        self.assertEqual(len(names), 1, names)
        return os.path.join(self.out, names[0])

    def test_layout(self):
        self.assertEqual(sorted(os.listdir(os.path.join(self.out, "secrets"))), sorted(SECRETS))
        self.assertEqual(sorted(os.listdir(os.path.join(self.out, "public"))), sorted(PUBLIC))
        top = sorted(os.listdir(self.out))
        self.assertEqual(len(top), 5, top)
        self.assertIn("NEXT-STEPS.txt", top)
        self.assertTrue(any(re.fullmatch(r"antumbra-keys-backup-\d{8}\.tar\.enc", n) for n in top), top)
        self.assertFalse(os.path.exists(os.path.join(self.out, ".work")))
        self.assertFalse(os.path.exists(os.path.join(self.out, ".verify")))
        self.assertEqual(os.stat(self.out).st_mode & 0o077, 0)
        for name in SECRETS:
            self.assertEqual(os.stat(os.path.join(self.out, "secrets", name)).st_mode & 0o077, 0, name)

    def test_public_holds_nothing_private(self):
        for name in PUBLIC:
            text = read(os.path.join(self.out, "public", name))
            self.assertNotIn("PRIVATE", text, name)
            for value in self.secrets.values():
                self.assertNotIn(value.strip()[:40], text, name)
        for name in ("app-cert.pem", "index-cert.pem"):
            self.assertIn("-----BEGIN CERTIFICATE-----", read(os.path.join(self.out, "public", name)))
        for name in ("blocklist-ed25519.pub.pem", "module-ed25519.pub.pem"):
            self.assertIn("-----BEGIN PUBLIC KEY-----", read(os.path.join(self.out, "public", name)))

    def test_public_readme_is_the_committed_one(self):
        self.assertEqual(read(os.path.join(self.out, "public", "README.md")), read(COMMITTED_README))

    def test_output_prints_no_secret(self):
        text = self.result.stdout + self.result.stderr
        for name, value in self.secrets.items():
            for line in value.strip().splitlines():
                if "-----" in line:
                    continue
                self.assertNotIn(line[:32], text, name)
        self.assertNotIn(PASSPHRASE, text)
        self.assertIn("TEST MODE", text)
        self.assertIn("Settings > Secrets and variables > Actions", text)

    def test_keystores(self):
        for kind, alias, cn in (("APP", "antumbra", "Antumbra app"), ("INDEX", "antumbra-index", "Antumbra repository")):
            password = self.secrets[f"ANTUMBRA_{kind}_KEYSTORE_PASSWORD"]
            self.assertRegex(password, r"^[0-9a-f]{64}$")
            self.assertNotEqual(password, PASSPHRASE)
            ks = os.path.join(self.tmp, f"{kind}.p12")
            with open(ks, "wb") as f:
                f.write(base64.b64decode(self.secrets[f"ANTUMBRA_{kind}_KEYSTORE"]))
            listing = subprocess.run(["keytool", "-list", "-v", "-keystore", ks, "-storetype", "PKCS12",
                                      "-storepass:env", "KS_PASS", "-alias", alias],
                                     env=dict(os.environ, KS_PASS=password), capture_output=True, text=True)
            self.assertEqual(listing.returncode, 0, listing.stderr)
            self.assertIn("PrivateKeyEntry", listing.stdout)
            self.assertIn(f"CN={cn}", listing.stdout)
            self.assertRegex(listing.stdout, r"4096-bit RSA")
            cert = os.path.join(self.out, "public", f"{kind.lower()}-cert.pem")
            der = subprocess.run(["openssl", "x509", "-in", cert, "-outform", "DER"], capture_output=True).stdout
            self.assertEqual(hashlib.sha256(der).hexdigest(), self.fp[f"{kind}_CERT_SHA256"])
            want = hashlib.sha256(der).hexdigest().upper()
            got = re.search(r"SHA256: ([0-9A-F:]+)", listing.stdout).group(1).replace(":", "")
            self.assertEqual(got, want)
            dates = subprocess.run(["openssl", "x509", "-in", cert, "-noout", "-startdate", "-enddate"],
                                   capture_output=True, text=True).stdout
            years = [int(y) for y in re.findall(r"\b(\d{4}) GMT", dates)]
            self.assertEqual(years[1] - years[0], 30, dates)
        self.assertNotEqual(self.secrets["ANTUMBRA_APP_KEYSTORE_PASSWORD"],
                            self.secrets["ANTUMBRA_INDEX_KEYSTORE_PASSWORD"])
        der = subprocess.run(["openssl", "x509", "-in", os.path.join(self.out, "public", "app-cert.pem"),
                              "-outform", "DER"], capture_output=True).stdout
        self.assertEqual(base64.urlsafe_b64encode(hashlib.sha256(der).digest()).decode().rstrip("="),
                         self.fp["APP_CERT_PROVISIONING_CHECKSUM"])

    def test_ed25519_keys_sign_and_verify(self):
        for name, secret in (("blocklist", "ANTUMBRA_BLOCKLIST_KEY"), ("module", "ANTUMBRA_MODULE_KEY")):
            key = os.path.join(self.tmp, f"{name}.pem")
            with open(key, "w") as f:
                f.write(self.secrets[secret])
            data = os.path.join(self.tmp, "data")
            with open(data, "w") as f:
                f.write("a block list\n")
            sig = os.path.join(self.tmp, "data.sig")
            subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", key, "-rawin", "-in", data, "-out", sig],
                           check=True)
            self.assertEqual(os.path.getsize(sig), 64)
            pub = os.path.join(self.out, "public", f"{name}-ed25519.pub.pem")
            ok = subprocess.run(["openssl", "pkeyutl", "-verify", "-pubin", "-inkey", pub, "-rawin", "-in", data,
                                 "-sigfile", sig], capture_output=True)
            self.assertEqual(ok.returncode, 0)
            with open(data, "a") as f:
                f.write("changed\n")
            bad = subprocess.run(["openssl", "pkeyutl", "-verify", "-pubin", "-inkey", pub, "-rawin", "-in", data,
                                  "-sigfile", sig], capture_output=True)
            self.assertNotEqual(bad.returncode, 0)
            der = subprocess.run(["openssl", "pkey", "-pubin", "-in", pub, "-outform", "DER"],
                                 capture_output=True).stdout
            self.assertEqual(der[-32:].hex(), self.fp[f"{name.upper()}_ED25519_PUBLIC_HEX"])

    @unittest.skipUnless(shutil.which("go"), "needs go")
    def test_blocklist_key_works_with_go_crypto_ed25519(self):
        key = os.path.join(self.tmp, "bl.pem")
        with open(key, "w") as f:
            f.write(self.secrets["ANTUMBRA_BLOCKLIST_KEY"])
        data = os.path.join(self.tmp, "list")
        with open(data, "w") as f:
            f.write("# version: test\nexample.invalid\n")
        subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", key, "-rawin", "-in", data,
                        "-out", data + ".sig"], check=True)
        prog = os.path.join(self.tmp, "gocheck", "main.go")
        os.makedirs(os.path.dirname(prog))
        with open(prog, "w") as f:
            f.write("""package main

import (
	"crypto/ed25519"
	"crypto/x509"
	"encoding/hex"
	"encoding/pem"
	"os"
)

func main() {
	raw, _ := hex.DecodeString(os.Args[1])
	b, _ := pem.Decode([]byte(os.Args[2]))
	parsed, err := x509.ParsePKIXPublicKey(b.Bytes)
	if err != nil || !ed25519.PublicKey(raw).Equal(parsed) {
		os.Exit(3)
	}
	msg, _ := os.ReadFile(os.Args[3])
	sig, _ := os.ReadFile(os.Args[4])
	if !ed25519.Verify(ed25519.PublicKey(raw), msg, sig) {
		os.Exit(1)
	}
}
""")
        env = dict(os.environ, GO111MODULE="off", GOCACHE=os.path.join(self.tmp, "gocache"))
        pem_text = read(os.path.join(self.out, "public", "blocklist-ed25519.pub.pem"))
        args = ["go", "run", prog, self.fp["BLOCKLIST_ED25519_PUBLIC_HEX"], pem_text, data, data + ".sig"]
        ok = subprocess.run(args, env=env, capture_output=True, text=True, timeout=300)
        self.assertEqual(ok.returncode, 0, ok.stderr)
        with open(data, "a") as f:
            f.write("tampered.invalid\n")
        bad = subprocess.run(args, env=env, capture_output=True, text=True, timeout=300)
        self.assertEqual(bad.returncode, 1, bad.stderr)

    def decrypt(self, passphrase):
        target = os.path.join(self.tmp, "restore")
        shutil.rmtree(target, ignore_errors=True)
        os.makedirs(target)
        tar = os.path.join(target, "keys.tar")
        r = subprocess.run(["openssl", "enc", "-d", "-aes-256-cbc", "-pbkdf2", "-iter", "600000", "-md", "sha256",
                            "-in", self.backup(), "-out", tar, "-pass", "stdin"],
                           input=passphrase + "\n", capture_output=True, text=True)
        return r, target, tar

    def test_backup_decrypts_and_matches(self):
        r, target, tar = self.decrypt(PASSPHRASE)
        self.assertEqual(r.returncode, 0, r.stderr)
        subprocess.run(["tar", "-xf", tar, "-C", target], check=True)
        dirs = [d for d in os.listdir(target) if d.startswith("antumbra-keys-")]
        self.assertEqual(len(dirs), 1)
        root = os.path.join(target, dirs[0])
        check = subprocess.run(["sha256sum", "--strict", "-c", "MANIFEST.sha256"], cwd=root,
                               capture_output=True, text=True)
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)
        priv = os.path.join(root, "private")
        self.assertEqual(sorted(os.listdir(priv)), sorted([
            "app.p12", "app.p12.password", "index.p12", "index.p12.password",
            "blocklist-ed25519.pem", "module-ed25519.pem"]))
        for kind in ("app", "index"):
            self.assertEqual(read(os.path.join(priv, f"{kind}.p12"), "rb"),
                             base64.b64decode(self.secrets[f"ANTUMBRA_{kind.upper()}_KEYSTORE"]))
            self.assertEqual(read(os.path.join(priv, f"{kind}.p12.password")),
                             self.secrets[f"ANTUMBRA_{kind.upper()}_KEYSTORE_PASSWORD"])
        self.assertEqual(read(os.path.join(priv, "blocklist-ed25519.pem")), self.secrets["ANTUMBRA_BLOCKLIST_KEY"])
        self.assertEqual(read(os.path.join(priv, "module-ed25519.pem")), self.secrets["ANTUMBRA_MODULE_KEY"])
        self.assertIn("-iter 600000", read(os.path.join(root, "RESTORE.txt")))
        line = read(self.backup() + ".sha256").split()
        self.assertEqual(line[0], sha256(self.backup()))

    def test_backup_refuses_a_wrong_passphrase(self):
        r, target, tar = self.decrypt("not the passphrase at all")
        if r.returncode == 0:
            # CBC padding can pass by chance; the archive is then garbage.
            self.assertNotEqual(subprocess.run(["tar", "-tf", tar], capture_output=True).returncode, 0)

    def test_backup_is_encrypted(self):
        data = read(self.backup(), "rb")
        self.assertTrue(data.startswith(b"Salted__"))
        for value in self.secrets.values():
            self.assertNotIn(value.strip()[:40].encode(), data)
        self.assertNotIn(b"PRIVATE KEY", data)


@unittest.skipUnless(have_tools(), "needs openssl and keytool")
class Refusals(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="antumbra-keys-refuse.")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_refuses_a_non_empty_directory(self):
        out = os.path.join(self.tmp, "keys")
        os.makedirs(out)
        with open(os.path.join(out, "old"), "w") as f:
            f.write("x")
        r = run_generate(out)
        self.assertEqual(r.returncode, 1)
        self.assertIn("not empty", r.stderr)
        self.assertEqual(os.listdir(out), ["old"])

    def test_accepts_an_empty_directory(self):
        out = os.path.join(self.tmp, "keys")
        os.makedirs(out)
        r = run_generate(out, env_extra={"KEYTOOL": "false"})  # fails later, at keytool
        self.assertEqual(r.returncode, 1)
        self.assertNotIn("not empty", r.stderr)
        self.assertEqual(os.listdir(out), [])

    @unittest.skipUnless(shutil.which("git"), "needs git")
    def test_refuses_a_git_working_tree(self):
        subprocess.run(["git", "init", "-q", self.tmp], check=True)
        r = run_generate(os.path.join(self.tmp, "keys"))
        self.assertEqual(r.returncode, 1)
        self.assertIn("git working tree", r.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "keys")))

    def test_needs_a_terminal_without_the_test_hook(self):
        r = run_generate(os.path.join(self.tmp, "keys"), passphrase=None)
        self.assertEqual(r.returncode, 1)
        self.assertIn("no terminal", r.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "keys")))

    def test_refuses_a_short_passphrase(self):
        r = run_generate(os.path.join(self.tmp, "keys"), passphrase="short")
        self.assertEqual(r.returncode, 1)
        self.assertIn("shorter than 12", r.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "keys")))

    def test_passphrase_from_a_file(self):
        # The one-time key job (antumbra-keys.yml) gives the passphrase in a
        # file; the backup then decrypts with it.
        pf = os.path.join(self.tmp, "passphrase")
        with open(pf, "w") as f:
            f.write(PASSPHRASE + "\n")
        out = os.path.join(self.tmp, "keys")
        r = run_generate(out, passphrase=None, env_extra={"ANTUMBRA_KEYGEN_PASSPHRASE_FILE": pf})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn(PASSPHRASE, r.stdout + r.stderr)
        enc = [n for n in os.listdir(out) if n.endswith(".tar.enc")][0]
        d = subprocess.run(["openssl", "enc", "-d", "-aes-256-cbc", "-pbkdf2", "-iter", "600000", "-md", "sha256",
                            "-in", os.path.join(out, enc), "-out", os.devnull, "-pass", "pass:" + PASSPHRASE],
                           capture_output=True)
        self.assertEqual(d.returncode, 0, d.stderr)
        shutil.rmtree(out)

    def test_a_short_passphrase_file_is_refused(self):
        pf = os.path.join(self.tmp, "passphrase")
        with open(pf, "w") as f:
            f.write("short\n")
        out = os.path.join(self.tmp, "keys")
        r = run_generate(out, passphrase=None, env_extra={"ANTUMBRA_KEYGEN_PASSPHRASE_FILE": pf})
        self.assertEqual(r.returncode, 1)
        self.assertIn("shorter than 12", r.stderr)
        self.assertFalse(os.path.exists(out))

    def test_a_failure_leaves_nothing(self):
        # A keytool that runs but cannot make a key: the failure comes after
        # the directory, the probe and the passphrase.
        fake = os.path.join(self.tmp, "keytool")
        with open(fake, "w") as f:
            f.write('#!/bin/sh\n[ "$1" = -help ] && exit 0\nexit 1\n')
        os.chmod(fake, 0o755)
        out = os.path.join(self.tmp, "keys")
        r = run_generate(out, env_extra={"KEYTOOL": fake})
        self.assertEqual(r.returncode, 1)
        self.assertIn("could not make the app keystore", r.stderr)
        self.assertIn("nothing was kept", r.stderr)
        self.assertFalse(os.path.exists(out))


if __name__ == "__main__":
    unittest.main()
