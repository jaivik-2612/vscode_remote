"""Tests for release/sign.sh (REL3): signing, verifying, tampering, and the
unsigned preview when the secrets are absent.

Throwaway keys are made here by generate-keys.sh (its test passphrase
hook), and a second, unrelated set with openssl and keytool for the
mismatch cases. A small Welcome-like APK and a module zip with an overlay
APK (signed with a one-off key, as build-module.sh does) are built with
aapt2, zipalign and apksigner. Needs openssl 3, keytool, zip, unzip and the
Android SDK's build-tools 36.0.0 and platforms;android-36 (ANDROID_HOME,
else /opt/android-sdk or /usr/local/lib/android/sdk); skips without them.

    cd antumbra/android/release/tests && python3 -B -m unittest -v test_sign
"""

import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
RELEASE = os.path.dirname(HERE)
SIGN = os.path.join(RELEASE, "sign.sh")
GENERATE = os.path.join(RELEASE, "keys", "generate-keys.sh")
OVERLAY = "system/product/overlay/AntumbraConnectivity.apk"
SECRET_NAMES = ["ANTUMBRA_APP_KEYSTORE", "ANTUMBRA_APP_KEYSTORE_PASSWORD", "ANTUMBRA_MODULE_KEY"]


def find_sdk():
    for d in (os.environ.get("ANDROID_HOME"), os.environ.get("ANDROID_SDK_ROOT"), "/opt/android-sdk",
              "/usr/local/lib/android/sdk"):
        if d and os.path.isfile(os.path.join(d, "build-tools", "36.0.0", "apksigner")) and \
                os.path.isfile(os.path.join(d, "platforms", "android-36", "android.jar")):
            return d
    return None


SDK = find_sdk()
BT = os.path.join(SDK, "build-tools", "36.0.0") if SDK else None


def have_tools():
    return SDK and all(shutil.which(t) for t in ("openssl", "keytool", "zip", "unzip", "sha256sum"))


def read(path, mode="r"):
    with open(path, mode) as f:
        return f.read()


def write(path, data, mode="w"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, mode) as f:
        f.write(data)


def apk_signer(path):
    out = subprocess.run([os.path.join(BT, "apksigner"), "verify", "--print-certs", path],
                         capture_output=True, text=True).stdout
    for line in out.splitlines():
        if line.startswith("Signer #1 certificate SHA-256 digest: "):
            return line.split(": ", 1)[1]
    return None


@unittest.skipUnless(have_tools(), "needs openssl, keytool, zip, unzip and Android build-tools 36.0.0")
class Sign(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="antumbra-sign-test.")
        keys = os.path.join(cls.tmp, "keys")
        env = {k: v for k, v in os.environ.items() if not k.startswith("ANTUMBRA_")}
        env["ANTUMBRA_KEYGEN_TEST_PASSPHRASE"] = "test only: a throwaway passphrase"
        r = subprocess.run(["sh", GENERATE, keys], env=env, capture_output=True, text=True,
                           stdin=subprocess.DEVNULL, start_new_session=True, timeout=300)
        if r.returncode != 0:
            raise AssertionError("generate-keys.sh failed:\n" + r.stdout + r.stderr)
        cls.public = os.path.join(keys, "public")
        cls.secrets = {n: read(os.path.join(keys, "secrets", n)) for n in SECRET_NAMES}
        cls.app_fp = [line.split("=", 1)[1] for line in read(os.path.join(cls.public, "fingerprints.txt"))
                      .splitlines() if line.startswith("APP_CERT_SHA256=")][0]
        cls.other = cls.make_other_keys()
        cls.welcome = cls.build_apk("welcome", "org.antumbra.welcome", "0.1.0-test", sign=False)
        cls.module = cls.build_module()

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    # --- fixtures ---------------------------------------------------------------------

    @classmethod
    def keystore(cls, path, password):
        subprocess.run(["keytool", "-genkeypair", "-keystore", path, "-storetype", "PKCS12", "-storepass:env", "P",
                        "-alias", "antumbra", "-keyalg", "RSA", "-keysize", "2048", "-validity", "365",
                        "-dname", "CN=Not Antumbra", "-noprompt"], env=dict(os.environ, P=password),
                       capture_output=True, check=True, stdin=subprocess.DEVNULL)

    @classmethod
    def make_other_keys(cls):
        d = os.path.join(cls.tmp, "other")
        os.makedirs(d)
        cls.keystore(os.path.join(d, "app.p12"), "otherpassword1")
        subprocess.run(["openssl", "genpkey", "-algorithm", "ed25519", "-out", os.path.join(d, "module.pem")],
                       check=True)
        b64 = subprocess.run(["openssl", "base64", "-A", "-in", os.path.join(d, "app.p12")], capture_output=True,
                             text=True, check=True).stdout
        return {"ANTUMBRA_APP_KEYSTORE": b64, "ANTUMBRA_APP_KEYSTORE_PASSWORD": "otherpassword1",
                "ANTUMBRA_MODULE_KEY": read(os.path.join(d, "module.pem")), "dir": d}

    @classmethod
    def build_apk(cls, name, package, version, sign):
        d = tempfile.mkdtemp(prefix=f"apk-{name}.", dir=cls.tmp)
        write(os.path.join(d, "AndroidManifest.xml"),
              f'<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="{package}" '
              f'android:versionCode="1" android:versionName="{version}">'
              '<application android:hasCode="false" android:label="t"/></manifest>\n')
        jar = os.path.join(SDK, "platforms", "android-36", "android.jar")
        subprocess.run([os.path.join(BT, "aapt2"), "link", "-o", os.path.join(d, "u.apk"), "-I", jar,
                        "--manifest", os.path.join(d, "AndroidManifest.xml"), "--min-sdk-version", "34",
                        "--target-sdk-version", "36"], check=True, capture_output=True)
        subprocess.run([os.path.join(BT, "zipalign"), "-p", "-f", "4", os.path.join(d, "u.apk"),
                        os.path.join(d, "a.apk")], check=True, capture_output=True)
        out = os.path.join(d, name + ".apk")
        if not sign:
            shutil.copy(os.path.join(d, "a.apk"), out)
            return out
        ks = os.path.join(d, "oneoff.p12")
        cls.keystore(ks, "oneoffpassword")
        subprocess.run([os.path.join(BT, "apksigner"), "sign", "--ks", ks, "--ks-key-alias", "antumbra",
                        "--ks-pass", "env:P", "--v1-signing-enabled", "false", "--v2-signing-enabled", "true",
                        "--v3-signing-enabled", "true", "--out", out, os.path.join(d, "a.apk")],
                       env=dict(os.environ, P="oneoffpassword"), check=True, capture_output=True)
        return out

    @classmethod
    def zip_tree(cls, tree, out):
        files = sorted(os.path.relpath(os.path.join(r, f), tree) for r, _, fs in os.walk(tree) for f in fs)
        subprocess.run(["zip", "-X", "-D", "-q", "-9", out, "-@"], cwd=tree, input="\n".join(files) + "\n",
                       text=True, check=True)

    @classmethod
    def module_tree(cls, tree):
        overlay = cls.build_apk("overlay", "org.antumbra.overlay.connectivity", "1", sign=True)
        write(os.path.join(tree, "module.prop"), "id=antumbra\nversion=v0.9.0-test\nversionCode=1\n")
        write(os.path.join(tree, "customize.sh"), "# test\n")
        write(os.path.join(tree, "META-INF/com/google/android/update-binary"), "#!/sbin/sh\n")
        os.makedirs(os.path.join(tree, os.path.dirname(OVERLAY)))
        shutil.copy(overlay, os.path.join(tree, OVERLAY))
        cls.write_tree_sums(tree)

    @staticmethod
    def write_tree_sums(tree):
        lines = []
        for r, _, fs in os.walk(tree):
            for f in fs:
                rel = os.path.relpath(os.path.join(r, f), tree)
                if rel.startswith("META-INF/") or rel == "SHA256SUMS":
                    continue
                lines.append(f"{hashlib.sha256(read(os.path.join(r, f), 'rb')).hexdigest()}  {rel}")
        write(os.path.join(tree, "SHA256SUMS"), "\n".join(sorted(lines, key=lambda x: x[66:])) + "\n")

    @classmethod
    def build_module(cls):
        tree = os.path.join(cls.tmp, "module-tree")
        cls.module_tree(tree)
        out = os.path.join(cls.tmp, "antumbra-module-input.zip")
        cls.zip_tree(tree, out)
        return out

    # --- running sign.sh ------------------------------------------------------------------

    def env(self, secrets=None, public=None):
        env = {k: v for k, v in os.environ.items() if not k.startswith("ANTUMBRA_")}
        env["ANTUMBRA_PUBLIC_KEYS"] = public or self.public
        env["ANTUMBRA_BUILD_TOOLS"] = BT
        env["TMPDIR"] = self.tmp
        env.pop("RUNNER_TEMP", None)
        env.update(secrets or {})
        return env

    def sign(self, *args, secrets=None, public=None):
        r = subprocess.run(["bash", SIGN, *args], env=self.env(secrets, public), capture_output=True, text=True,
                           timeout=300)
        for name in SECRET_NAMES:
            for value in (self.secrets[name], self.other.get(name, "")):
                for line in value.strip().splitlines():
                    if line and "-----" not in line:
                        self.assertNotIn(line[:24], r.stdout + r.stderr, f"{name} printed")
        return r

    def ok(self, *args, **kw):
        r = self.sign(*args, **kw)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return r

    def release(self, secrets):
        out = tempfile.mkdtemp(prefix="out.", dir=self.tmp)
        self.ok("apk", self.welcome, out, secrets=secrets)
        self.ok("module", self.module, out, secrets=secrets)
        self.ok("sums", out, secrets=secrets)
        return out

    def no_temp_left(self):
        self.assertEqual([n for n in os.listdir(self.tmp) if n.startswith(("antumbra-sign.", "antumbra-verify."))],
                         [])

    # --- signed ------------------------------------------------------------------------------

    def test_signed_release(self):
        out = self.release(self.secrets)
        self.assertEqual(sorted(os.listdir(out)), ["SHA256SUMS", "SHA256SUMS.sig", "antumbra-module-v0.9.0-test.zip",
                                                   "antumbra-welcome-0.1.0-test.apk"])
        self.assertEqual(apk_signer(os.path.join(out, "antumbra-welcome-0.1.0-test.apk")), self.app_fp)
        r = self.ok("verify", out, "--require-signed")
        self.assertIn("Result: signed.", r.stdout)
        self.assertIn("overlay is signed by the app key", r.stdout)
        # By hand, as the public README says.
        v = subprocess.run(["openssl", "pkeyutl", "-verify", "-pubin", "-inkey",
                            os.path.join(self.public, "module-ed25519.pub.pem"), "-rawin", "-in",
                            os.path.join(out, "SHA256SUMS"), "-sigfile", os.path.join(out, "SHA256SUMS.sig")],
                           capture_output=True)
        self.assertEqual(v.returncode, 0)
        # The module: overlay re-signed with the app key, its own SHA256SUMS
        # updated, every other file unchanged.
        tree = os.path.join(out, "tree")
        subprocess.run(["unzip", "-q", os.path.join(out, "antumbra-module-v0.9.0-test.zip"), "-d", tree], check=True)
        self.assertEqual(apk_signer(os.path.join(tree, OVERLAY)), self.app_fp)
        self.assertEqual(subprocess.run(["sha256sum", "--strict", "-c", "SHA256SUMS"], cwd=tree,
                                        capture_output=True).returncode, 0)
        orig = os.path.join(out, "orig")
        subprocess.run(["unzip", "-q", self.module, "-d", orig], check=True)
        self.assertNotEqual(apk_signer(os.path.join(orig, OVERLAY)), self.app_fp)
        self.assertEqual(read(os.path.join(tree, "module.prop")), read(os.path.join(orig, "module.prop")))
        self.assertEqual(
            sorted(subprocess.run(["unzip", "-Z1", os.path.join(out, "antumbra-module-v0.9.0-test.zip")],
                                  capture_output=True, text=True).stdout.split()),
            sorted(subprocess.run(["unzip", "-Z1", self.module], capture_output=True, text=True).stdout.split()))
        self.no_temp_left()

    def test_signed_module_is_reproducible(self):
        a = tempfile.mkdtemp(prefix="a.", dir=self.tmp)
        b = tempfile.mkdtemp(prefix="b.", dir=self.tmp)
        self.ok("module", self.module, a, secrets=self.secrets)
        self.ok("module", self.module, b, secrets=self.secrets)
        name = "antumbra-module-v0.9.0-test.zip"
        self.assertEqual(read(os.path.join(a, name), "rb"), read(os.path.join(b, name), "rb"))

    def test_mode(self):
        self.assertEqual(self.ok("mode", secrets=self.secrets).stdout.strip(), "signed")
        self.assertEqual(self.ok("mode").stdout.strip(), "unsigned preview")

    # --- tampering ----------------------------------------------------------------------------

    def tamper(self, out, fn):
        fn(out)
        r = self.sign("verify", out)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        return r.stderr

    def test_tampered_file(self):
        out = self.release(self.secrets)
        err = self.tamper(out, lambda d: write(os.path.join(d, "antumbra-module-v0.9.0-test.zip"), b"x", "ab"))
        self.assertIn("differs from SHA256SUMS", err)

    def test_tampered_sums(self):
        out = self.release(self.secrets)

        def edit(d):
            write(os.path.join(d, "extra"), "x")
            write(os.path.join(d, "SHA256SUMS"), read(os.path.join(d, "SHA256SUMS")) + "0" * 64 + "  extra\n")
        # The extra line names a file whose hash does not match.
        err = self.tamper(out, edit)
        self.assertIn("differs from SHA256SUMS", err)

    def test_sums_rewritten_without_the_key(self):
        out = self.release(self.secrets)

        def rewrite(d):
            write(os.path.join(d, "antumbra-welcome-0.1.0-test.apk"), read(self.welcome, "rb"), "wb")
            subprocess.run(["sh", "-c", "sha256sum antumbra-module-v0.9.0-test.zip antumbra-welcome-0.1.0-test.apk"
                            " > SHA256SUMS"], cwd=d, check=True)
        err = self.tamper(out, rewrite)
        self.assertIn("not a valid signature", err)

    def test_tampered_signature(self):
        out = self.release(self.secrets)

        def flip(d):
            p = os.path.join(d, "SHA256SUMS.sig")
            sig = bytearray(read(p, "rb"))
            sig[10] ^= 1
            write(p, bytes(sig), "wb")
        self.assertIn("not a valid signature", self.tamper(out, flip))

    def test_unlisted_file(self):
        out = self.release(self.secrets)
        self.assertIn("is not in SHA256SUMS",
                      self.tamper(out, lambda d: write(os.path.join(d, "extra.apk"), "x")))

    def test_apk_by_another_key_with_valid_sums_signature(self):
        out = self.release(self.secrets)
        other_apk = self.build_apk("other", "org.antumbra.welcome", "0.1.0-test", sign=True)

        def swap(d):
            shutil.copy(other_apk, os.path.join(d, "antumbra-welcome-0.1.0-test.apk"))
            # SHA256SUMS signed again with the real module key: only the APK's own signature is wrong.
            self.ok("sums", d, secrets=self.secrets)
        self.assertIn("not by the app key", self.tamper(out, swap))

    def test_module_with_broken_tree(self):
        tree = os.path.join(self.tmp, "broken-tree")
        self.module_tree(tree)
        write(os.path.join(tree, "customize.sh"), "# changed after SHA256SUMS\n")
        zipf = os.path.join(self.tmp, "broken.zip")
        self.zip_tree(tree, zipf)
        for secrets in (self.secrets, None):
            out = tempfile.mkdtemp(prefix="broken.", dir=self.tmp)
            r = self.sign("module", zipf, out, secrets=secrets)
            self.assertEqual(r.returncode, 1, r.stderr)
            self.assertIn("own SHA256SUMS does not match", r.stderr)
            self.assertEqual(os.listdir(out), [])

    # --- unsigned preview ------------------------------------------------------------------------

    def test_unsigned_preview(self):
        out = self.release(None)
        self.assertEqual(sorted(os.listdir(out)), [
            "SHA256SUMS", "UNSIGNED-PREVIEW.txt", "antumbra-module-v0.9.0-test-unsigned-preview.zip",
            "antumbra-welcome-0.1.0-test-unsigned-preview.apk"])
        self.assertIn("UNSIGNED PREVIEW", read(os.path.join(out, "UNSIGNED-PREVIEW.txt")))
        self.assertIn("UNSIGNED-PREVIEW.txt", read(os.path.join(out, "SHA256SUMS")))
        self.assertEqual(read(os.path.join(out, "antumbra-module-v0.9.0-test-unsigned-preview.zip"), "rb"),
                         read(self.module, "rb"))
        r = self.ok("verify", out)
        self.assertIn("Result: unsigned preview.", r.stdout)
        r = self.sign("verify", out, "--require-signed")
        self.assertEqual(r.returncode, 1)
        self.assertIn("unsigned preview", r.stderr)
        # Verifying needs no secrets and no public keys.
        self.ok("verify", out, public=os.path.join(self.tmp, "nowhere"))

    def test_unsigned_preview_needs_no_public_keys(self):
        empty = tempfile.mkdtemp(prefix="nopub.", dir=self.tmp)
        out = tempfile.mkdtemp(prefix="out.", dir=self.tmp)
        self.ok("apk", self.welcome, out, public=empty)
        self.ok("sums", out, public=empty)
        self.ok("verify", out, public=empty)

    def test_unsigned_files_renamed_fail(self):
        out = self.release(None)

        def rename(d):
            os.rename(os.path.join(d, "antumbra-welcome-0.1.0-test-unsigned-preview.apk"),
                      os.path.join(d, "antumbra-welcome-0.1.0-test.apk"))
            subprocess.run(["sh", "-c", "sha256sum UNSIGNED-PREVIEW.txt antumbra-module-*.zip antumbra-welcome-*.apk"
                            " > SHA256SUMS"], cwd=d, check=True)
        self.assertIn("not named as an unsigned preview", self.tamper(out, rename))

    def test_unsigned_label_removed_fails(self):
        out = self.release(None)

        def unlabel(d):
            os.remove(os.path.join(d, "UNSIGNED-PREVIEW.txt"))
            subprocess.run(["sh", "-c", "sha256sum antumbra-* > SHA256SUMS"], cwd=d, check=True)
        self.assertIn("not labelled as an unsigned preview", self.tamper(out, unlabel))

    def test_signed_sums_refuse_unsigned_files(self):
        out = self.release(None)
        r = self.sign("sums", out, secrets=self.secrets)
        self.assertEqual(r.returncode, 1)
        self.assertIn("unsigned preview's file", r.stderr)

    # --- secrets incomplete or wrong ----------------------------------------------------------------

    def test_partial_secrets(self):
        for keep in (["ANTUMBRA_APP_KEYSTORE"], ["ANTUMBRA_APP_KEYSTORE", "ANTUMBRA_APP_KEYSTORE_PASSWORD"],
                     ["ANTUMBRA_MODULE_KEY"]):
            secrets = {k: self.secrets[k] for k in keep}
            out = tempfile.mkdtemp(prefix="partial.", dir=self.tmp)
            for args in (("apk", self.welcome, out), ("module", self.module, out), ("sums", out), ("mode",)):
                r = self.sign(*args, secrets=secrets)
                self.assertEqual(r.returncode, 1, args)
                self.assertIn(f"only {len(keep)} of the 3 signing secrets", r.stderr)
            self.assertEqual(os.listdir(out), [])

    def test_public_keys_not_committed(self):
        empty = tempfile.mkdtemp(prefix="nopub.", dir=self.tmp)
        out = tempfile.mkdtemp(prefix="out.", dir=self.tmp)
        r = self.sign("apk", self.welcome, out, secrets=self.secrets, public=empty)
        self.assertEqual(r.returncode, 1)
        self.assertIn("public keys are not committed", r.stderr)
        self.assertEqual(os.listdir(out), [])

    def test_wrong_module_key(self):
        secrets = dict(self.secrets, ANTUMBRA_MODULE_KEY=self.other["ANTUMBRA_MODULE_KEY"])
        r = self.sign("mode", secrets=secrets)
        self.assertEqual(r.returncode, 1)
        self.assertIn("does not match the committed module-ed25519.pub.pem", r.stderr)

    def test_wrong_app_key(self):
        secrets = dict(self.secrets, ANTUMBRA_APP_KEYSTORE=self.other["ANTUMBRA_APP_KEYSTORE"],
                       ANTUMBRA_APP_KEYSTORE_PASSWORD=self.other["ANTUMBRA_APP_KEYSTORE_PASSWORD"])
        out = tempfile.mkdtemp(prefix="out.", dir=self.tmp)
        r = self.sign("apk", self.welcome, out, secrets=secrets)
        self.assertEqual(r.returncode, 1)
        self.assertIn("not by the app key", r.stderr)
        r = self.sign("module", self.module, out, secrets=secrets)
        self.assertEqual(r.returncode, 1)
        self.no_temp_left()

    def test_wrong_keystore_password(self):
        secrets = dict(self.secrets, ANTUMBRA_APP_KEYSTORE_PASSWORD="0" * 64)
        out = tempfile.mkdtemp(prefix="out.", dir=self.tmp)
        r = self.sign("apk", self.welcome, out, secrets=secrets)
        self.assertEqual(r.returncode, 1)
        self.assertIn("could not sign", r.stderr)
        self.assertEqual(os.listdir(out), [])
        self.no_temp_left()

    def test_secrets_with_line_endings(self):
        # Pasted secrets can gain a trailing newline or CRLF.
        secrets = {k: v.replace("\n", "\r\n") + "\r\n" for k, v in self.secrets.items()}
        self.assertEqual(self.ok("mode", secrets=secrets).stdout.strip(), "signed")
        out = tempfile.mkdtemp(prefix="out.", dir=self.tmp)
        self.ok("apk", self.welcome, out, secrets=secrets)


if __name__ == "__main__":
    unittest.main()
