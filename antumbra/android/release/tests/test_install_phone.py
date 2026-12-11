"""Tests for release/install-phone.sh (REL5): the computer-side install of
the module and Welcome, against a fake adb (as welcome/ci/test-welcome-adb.sh
tests welcome-adb.sh). No device, no network.

The fake adb answers from files in $FAKE_DIR (properties, Magisk, accounts,
the APK's flags, whether adb goes away at device owner) and logs every call
to $FAKE_DIR/log. The signature cases make a throwaway Ed25519 key with
OpenSSL 3 and skip without it.

    cd antumbra/android/release/tests && python3 -B -m unittest -v test_install_phone
"""

import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(os.path.dirname(HERE), "install-phone.sh")
SERIAL = "FAKE123"
ARMED = "0123456789abcdef"

FAKE_ADB = r"""#!/usr/bin/env bash
# A fake adb for install-phone.sh's tests.
set -u
d=$FAKE_DIR
printf '%s\n' "$*" >>"$d/log"
[ "${1:-}" = -s ] && shift 2
p() { cat "$d/prop-$1" 2>/dev/null; }
case "$*" in
    version) printf '%s\n' 'Android Debug Bridge version 1.0.41' 'Version 37.0.3-fake'; exit 0 ;;
    devices) echo 'List of devices attached'; cat "$d/devices"; exit 0 ;;
esac
if [ -f "$d/gone" ]; then echo "error: device '$SERIAL' not found" >&2; exit 1; fi
case "$*" in
    get-state)
        n=$(cat "$d/rebooting" 2>/dev/null || echo 0)
        if [ "$n" -gt 0 ]; then echo $((n - 1)) >"$d/rebooting"; echo "error: device offline" >&2; exit 1; fi
        echo device ;;
    reboot)
        echo 2 >"$d/rebooting"
        if [ -f "$d/armed-after-reboot" ]; then cp "$d/armed-after-reboot" "$d/prop-antumbra.fw.armed"; fi ;;
    "shell getprop "*) p "$3"; echo ;;
    "shell setprop "*) printf '%s' "$4" >"$d/prop-$3" ;;
    "shell am get-started-user-state 0") echo RUNNING_UNLOCKED ;;
    "shell magisk -V")
        if [ -f "$d/magisk-code" ]; then cat "$d/magisk-code"; else echo '/system/bin/sh: magisk: inaccessible or not found'; exit 127; fi ;;
    "shell magisk -v")
        if [ -f "$d/magisk-code" ]; then echo '31.0:MAGISK:R'; else echo '/system/bin/sh: magisk: inaccessible or not found'; exit 127; fi ;;
    "push "*) echo "$(basename "$2"): 1 file pushed, 0 skipped. 10.0 MB/s (1234 bytes in 0.001s)" ;;
    *"--install-module /data/local/tmp/antumbra-module.zip"*)
        if [ -f "$d/install-refused" ]; then echo '! This module is for the OnePlus 7T Pro (hotdog).'; exit 1; fi
        printf '%s\n' '**************' ' Antumbra ' ' by Antumbra ' '**************' '- Extracting module files' \
            '- Antumbra 0.1.0' '- Device: OnePlus 7T Pro (hotdog)' '- Files checked against SHA256SUMS' '- Done' ;;
    "shell rm -f /data/local/tmp/antumbra-module.zip") ;;
    "shell pm path org.antumbra.welcome")
        if [ -f "$d/installed" ]; then echo 'package:/data/app/org.antumbra.welcome/base.apk'; else exit 1; fi ;;
    "shell pm uninstall org.antumbra.welcome") rm -f "$d/installed"; echo Success ;;
    "shell dpm list-owners")
        if [ -f "$d/owner" ]; then printf '%s\n' '1 owner:' 'User  0: admin=org.antumbra.welcome/.AdminReceiver,DeviceOwner'
        elif [ -f "$d/owners_silent" ]; then :
        else echo 'no owners'; fi ;;
    "shell dumpsys account") printf '%s\n' 'Accounts history:' 'User UserInfo{0:Owner:c13}:' "  Accounts: $(cat "$d/accounts")" ;;
    "install "*)
        f=$(cat "$d/apkflags")
        if [ "$2" != -t ] && [[ $f == *TEST_ONLY* ]]; then
            echo "adb: failed to install ${!#}: Failure [INSTALL_FAILED_TEST_ONLY: installPackageLI]" >&2; exit 1
        fi
        printf '%s\n' 'Performing Streamed Install' Success; touch "$d/installed" ;;
    "shell dumpsys package org.antumbra.welcome")
        [ -f "$d/installed" ] || { echo 'Unable to find package: org.antumbra.welcome'; exit 0; }
        printf '%s\n' 'Packages:' '  Package [org.antumbra.welcome] (abc):' "    flags=[ $(cat "$d/apkflags") ]" ;;
    "shell dpm set-device-owner org.antumbra.welcome/.AdminReceiver")
        if [ "$(cat "$d/accounts")" != 0 ]; then
            printf '%s\n' '' "Exception occurred while executing 'set-device-owner':" \
              'java.lang.IllegalStateException: Not allowed to set the device owner because there are already some accounts on the device.'
            exit 255
        fi
        touch "$d/owner"
        printf '%s\n' 'Success: Device owner set to package org.antumbra.welcome/.AdminReceiver' \
            'Active admin set to component org.antumbra.welcome/.AdminReceiver'
        f=$(cat "$d/apkflags")
        if [ ! -f "$d/adb-stays" ] && ! { [[ $f == *TEST_ONLY* || $f == *DEBUGGABLE* ]] && [ "$(p debug.antumbra.keep_adb)" = 1 ]; }; then
            touch "$d/gone"
        fi ;;
    *) echo "fake adb: unexpected: $*" >&2; exit 1 ;;
esac
exit 0
"""

FAKE_BUILD_MODULE = r"""#!/bin/sh
# The emulator path's build-module.sh: logs, then arms.
printf 'build-module %s\n' "$*" >>"$FAKE_DIR/log"
echo '[build-module] emulator: adb root'
cp "$FAKE_DIR/armed-after-reboot" "$FAKE_DIR/prop-antumbra.fw.armed"
echo "[build-module] emulator: antumbra.fw.armed=$(cat "$FAKE_DIR/prop-antumbra.fw.armed")"
"""


def sha256(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


class InstallPhone(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="antumbra-install-phone-test.")
        self.fake = os.path.join(self.tmp, "fake")
        self.bin = os.path.join(self.tmp, "bin")
        self.files = os.path.join(self.tmp, "files")
        self.keys = os.path.join(self.tmp, "keys")  # no module key: before REL3
        for d in (self.fake, self.bin, self.files, self.keys):
            os.makedirs(d)
        self.adb = os.path.join(self.bin, "adb")
        with open(self.adb, "w") as f:
            f.write(FAKE_ADB)
        os.chmod(self.adb, 0o755)
        self.build_module = os.path.join(self.bin, "build-module.sh")
        with open(self.build_module, "w") as f:
            f.write(FAKE_BUILD_MODULE)
        self.module = os.path.join(self.files, "antumbra-module-0.1.0.zip")
        self.welcome = os.path.join(self.files, "antumbra-welcome-0.1.0.apk")
        with open(self.module, "wb") as f:
            f.write(b"PK module " * 50)
        with open(self.welcome, "wb") as f:
            f.write(b"PK welcome " * 50)
        self.write_sums()
        self.phone()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def put(self, name, value):
        with open(os.path.join(self.fake, name), "w") as f:
            f.write(value)

    def write_sums(self, override=None):
        override = override or {}
        with open(os.path.join(self.files, "SHA256SUMS"), "w") as f:
            for p in (self.module, self.welcome):
                n = os.path.basename(p)
                f.write(f"{override.get(n, sha256(p))}  {n}\n")

    def phone(self, release=True):
        props = {"ro.lineage.device": "hotdog", "ro.lineage.version": "24.0-20261127-NIGHTLY-hotdog",
                 "ro.build.version.sdk": "37", "ro.product.cpu.abi": "arm64-v8a", "sys.boot_completed": "1",
                 "gsm.sim.state": "ABSENT,ABSENT", "ro.product.model": "HD1913"}
        for k, v in props.items():
            self.put("prop-" + k, v)
        self.put("devices", f"{SERIAL}\tdevice\n")
        self.put("magisk-code", "31000")
        self.put("accounts", "0")
        self.put("armed-after-reboot", ARMED)
        self.put("apkflags", "HAS_CODE ALLOW_CLEAR_USER_DATA" if release else "DEBUGGABLE HAS_CODE TEST_ONLY")

    def emulator(self):
        os.remove(os.path.join(self.fake, "prop-ro.lineage.device"))
        self.put("prop-ro.boot.qemu", "1")
        self.put("prop-ro.product.cpu.abi", "x86_64")
        self.put("devices", "emulator-5554\tdevice\n")
        os.remove(os.path.join(self.fake, "magisk-code"))

    def run_script(self, *args):
        env = dict(os.environ, FAKE_DIR=self.fake, SERIAL=SERIAL, ANTUMBRA_POLL_SECONDS="0",
                   ANTUMBRA_PUBLIC_KEYS=self.keys, ANTUMBRA_BUILD_MODULE=self.build_module)
        env.pop("ADB", None)
        cmd = ["bash", SCRIPT, "--adb", self.adb, "--module", self.module, "--welcome", self.welcome, *args]
        return subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=120)

    def log(self):
        try:
            with open(os.path.join(self.fake, "log")) as f:
                return f.read()
        except FileNotFoundError:
            return ""

    def assertStopped(self, r, text):
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn(text, r.stdout)
        self.assertIn("install-phone: stopped at step", r.stdout)

    def assertNothingInstalled(self):
        log = self.log()
        for word in ("push ", "--install-module", "install ", "set-device-owner", "reboot"):
            self.assertNotIn(word, log)

    # --- The dry run ---------------------------------------------------------------

    def test_dry_run_default_is_testonly(self):
        # Decision D9 (2026-12-09): the phone gets the testOnly build.
        r = self.run_script("--dry-run")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("Welcome build (decision D9): testonly (the D9 default", r.stdout)
        self.assertIn("install -t " + os.path.basename(self.welcome), r.stdout)

    def test_dry_run_release(self):
        r = self.run_script("--dry-run", "--welcome-build", "release")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.log(), "", "a dry run never runs adb")
        out = r.stdout
        self.assertIn("Welcome build (decision D9): release (removed only by a factory reset)", out)
        self.assertIn(f"run:      adb -s <serial> install {os.path.basename(self.welcome)}", out)
        self.assertNotIn("install -t", out)
        self.assertIn("setprop debug.antumbra.keep_adb 0", out)
        self.assertIn("su -c 'magisk --install-module /data/local/tmp/antumbra-module.zip'", out)
        self.assertIn("Success: Device owner set to package org.antumbra.welcome/.AdminReceiver", out)
        self.assertIn("(dry run: not run)", out)
        self.assertIn("dry run finished: nothing was run on the phone.", out)
        self.assertNotIn("fastboot", out)

    def test_dry_run_testonly(self):
        r = self.run_script("--dry-run", "--welcome-build", "testonly")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.log(), "")
        self.assertIn("Welcome build (decision D9): testonly", r.stdout)
        self.assertIn("install -t " + os.path.basename(self.welcome), r.stdout)
        self.assertIn("setprop debug.antumbra.keep_adb 1", r.stdout)
        self.assertIn("flags=[ ... TEST_ONLY ... ]", r.stdout)

    def test_dry_run_still_checks_the_files(self):
        self.write_sums({os.path.basename(self.module): "0" * 64})
        r = self.run_script("--dry-run")
        self.assertStopped(r, "differs from")
        self.assertEqual(self.log(), "")

    def test_bad_option(self):
        r = self.run_script("--welcome-build", "debug")
        self.assertEqual(r.returncode, 2)
        self.assertEqual(self.log(), "")

    # --- The files -----------------------------------------------------------------

    def test_wrong_checksum(self):
        self.write_sums({os.path.basename(self.welcome): "f" * 64})
        r = self.run_script()
        self.assertStopped(r, f"{os.path.basename(self.welcome)}: SHA-256")
        self.assertEqual(self.log(), "", "nothing reaches the phone after a wrong checksum")

    def test_unlisted_file(self):
        with open(os.path.join(self.files, "SHA256SUMS"), "w") as f:
            f.write(f"{sha256(self.module)}  {os.path.basename(self.module)}\n")
        r = self.run_script()
        self.assertStopped(r, "is in none of the lists")
        self.assertEqual(self.log(), "")

    def test_no_list(self):
        os.remove(os.path.join(self.files, "SHA256SUMS"))
        r = self.run_script()
        self.assertStopped(r, "no SHA256SUMS or STAGE.md")

    def stage_md(self, welcome_sha):
        p = os.path.join(self.tmp, "STAGE.md")
        with open(p, "w") as f:
            f.write("# Antumbra install files (REL6)\n\n| File | Version | Source | Size (bytes) | SHA-256 | Staged |\n"
                    "|---|---|---|---|---|---|\n"
                    f"| `{os.path.basename(self.module)}` | 0.1.0 | run 61 | 500 | `{sha256(self.module)}` | mirrored |\n"
                    f"| `{os.path.basename(self.welcome)}` | 0.1.0 | run 61 | 550 | `{welcome_sha}` | mirrored |\n")
        return p

    def test_stage_md_and_sums_must_agree(self):
        md = self.stage_md("e" * 64)
        sums = os.path.join(self.files, "SHA256SUMS")
        r = self.run_script("--dry-run", "--stage-md", md, "--sums", sums)
        self.assertStopped(r, "differs from " + md)

    def test_stage_md_alone(self):
        md = self.stage_md(sha256(self.welcome))
        r = self.run_script("--dry-run", "--stage-md", md)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("a stage table", r.stdout)

    # --- Signatures --------------------------------------------------------------------

    def keypair(self):
        if not shutil.which("openssl"):
            self.skipTest("needs openssl")
        priv = os.path.join(self.tmp, "module.pem")
        if subprocess.run(["openssl", "genpkey", "-algorithm", "ed25519", "-out", priv], capture_output=True).returncode:
            self.skipTest("needs OpenSSL with Ed25519")
        subprocess.run(["openssl", "pkey", "-in", priv, "-pubout", "-out",
                        os.path.join(self.keys, "module-ed25519.pub.pem")], check=True, capture_output=True)
        return priv

    def sign(self, priv):
        sums = os.path.join(self.files, "SHA256SUMS")
        r = subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", priv, "-rawin", "-in", sums,
                            "-out", sums + ".sig"], capture_output=True)
        if r.returncode:
            self.skipTest("needs OpenSSL 3 (pkeyutl -rawin)")

    def test_signed_list(self):
        self.sign(self.keypair())
        r = self.run_script("--dry-run")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("signature checked", r.stdout)

    def test_bad_signature(self):
        self.sign(self.keypair())
        with open(os.path.join(self.files, "SHA256SUMS"), "a") as f:
            f.write(f"{'1' * 64}  extra.txt\n")
        r = self.run_script("--dry-run")
        self.assertStopped(r, "is not a valid signature")

    def test_unsigned_list_refused_once_the_key_exists(self):
        self.keypair()
        r = self.run_script("--dry-run")
        self.assertStopped(r, "refusing an unsigned list")
        r = self.run_script("--dry-run", "--allow-unsigned")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_signed_list_without_the_key(self):
        priv = self.keypair()
        self.sign(priv)
        os.remove(os.path.join(self.keys, "module-ed25519.pub.pem"))
        r = self.run_script("--dry-run")
        self.assertStopped(r, "the module key is not in this checkout")

    # --- The phone --------------------------------------------------------------------------

    def test_release_install(self):
        r = self.run_script("--welcome-build", "release")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        log = self.log()
        self.assertIn(f"-s {SERIAL} push {self.module} /data/local/tmp/antumbra-module.zip", log)
        self.assertIn("magisk --install-module /data/local/tmp/antumbra-module.zip", log)
        self.assertIn(f"-s {SERIAL} reboot", log)
        self.assertIn(f"-s {SERIAL} install {self.welcome}", log)
        self.assertNotIn("install -t", log)
        self.assertIn("shell setprop debug.antumbra.keep_adb 0", log)
        self.assertIn("shell dpm set-device-owner org.antumbra.welcome/.AdminReceiver", log)
        self.assertIn(f"result:   ok, {ARMED}", r.stdout)
        self.assertIn("adb is off for good", r.stdout)
        self.assertIn("every step passed.", r.stdout)
        # Never the bootloader, never fastboot.
        self.assertNotIn("bootloader", log)
        self.assertNotIn("fastboot", log)
        # Each step in order: the module, the restart and the armed check before Welcome.
        self.assertLess(log.index("--install-module"), log.index("reboot"))
        self.assertLess(log.index("getprop antumbra.fw.armed"), log.index(f"install {self.welcome}"))

    def test_testonly_install(self):
        self.phone(release=False)
        r = self.run_script("--welcome-build", "testonly")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        log = self.log()
        self.assertIn(f"-s {SERIAL} install -t {self.welcome}", log)
        self.assertIn("shell setprop debug.antumbra.keep_adb 1", log)
        self.assertIn("shell dpm list-owners", log.split("set-device-owner", 1)[1])
        self.assertIn("admin=org.antumbra.welcome/.AdminReceiver,DeviceOwner", r.stdout)
        self.assertIn("switch it off at the end of section 9", r.stdout)

    def test_release_mode_with_a_testonly_apk(self):
        self.phone(release=False)
        r = self.run_script("--welcome-build", "release")
        self.assertStopped(r, "adb install failed")
        self.assertNotIn("set-device-owner", self.log())

    def test_release_mode_with_a_debuggable_apk(self):
        self.put("apkflags", "DEBUGGABLE HAS_CODE")
        r = self.run_script("--welcome-build", "release")
        self.assertStopped(r, "not a release build: uninstalled again")
        self.assertIn("pm uninstall org.antumbra.welcome", self.log())
        self.assertNotIn("set-device-owner", self.log())

    def test_testonly_mode_with_a_release_apk(self):
        r = self.run_script("--welcome-build", "testonly")
        self.assertStopped(r, "not a testOnly build: uninstalled again")
        self.assertNotIn("set-device-owner", self.log())

    def test_release_build_that_keeps_adb(self):
        self.put("adb-stays", "")
        r = self.run_script("--welcome-build", "release")
        self.assertStopped(r, "Welcome did not switch USB debugging off")

    def test_wrong_device(self):
        self.put("prop-ro.lineage.device", "guacamole")
        r = self.run_script()
        self.assertStopped(r, "not hotdog")
        self.assertNothingInstalled()

    def test_emulator_without_the_flag(self):
        self.emulator()
        r = self.run_script()
        self.assertStopped(r, "this is an emulator: use --emulator")
        self.assertNothingInstalled()

    def test_phone_with_the_emulator_flag(self):
        r = self.run_script("--emulator")
        self.assertStopped(r, "not an emulator")
        self.assertNothingInstalled()

    def test_wrong_android_version(self):
        self.put("prop-ro.build.version.sdk", "35")
        r = self.run_script()
        self.assertStopped(r, "API 36 or 37")
        self.assertNothingInstalled()

    def test_missing_magisk(self):
        os.remove(os.path.join(self.fake, "magisk-code"))
        r = self.run_script()
        self.assertStopped(r, "Magisk does not answer")
        self.assertNothingInstalled()

    def test_other_magisk_version(self):
        self.put("magisk-code", "30600")
        r = self.run_script()
        self.assertStopped(r, "not 31000")
        self.assertNothingInstalled()

    def test_sim_inserted(self):
        self.put("prop-gsm.sim.state", "READY,ABSENT")
        r = self.run_script()
        self.assertStopped(r, "take the SIM card out")
        self.assertNothingInstalled()

    def test_unauthorized(self):
        self.put("devices", f"{SERIAL}\tunauthorized\n")
        r = self.run_script()
        self.assertStopped(r, "unauthorized")
        self.assertNothingInstalled()

    def test_two_devices_need_a_serial(self):
        self.put("devices", f"{SERIAL}\tdevice\nOTHER\tdevice\n")
        r = self.run_script()
        self.assertStopped(r, "give --serial")
        r = self.run_script("--serial", SERIAL, "--dry-run")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_account_present(self):
        self.put("accounts", "1")
        r = self.run_script()
        self.assertStopped(r, "the phone has an account")
        self.assertNothingInstalled()

    def test_android_17_prints_no_owner_line(self):
        # Android 17's 'dpm list-owners' prints nothing when there is no owner.
        self.emulator()
        self.put("apkflags", "DEBUGGABLE HAS_CODE TEST_ONLY")
        self.put("owners_silent", "")
        r = self.run_script("--emulator", "--welcome-build", "testonly")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("admin=org.antumbra.welcome/.AdminReceiver,DeviceOwner", r.stdout)

    def test_owner_present(self):
        self.put("owner", "")
        r = self.run_script()
        self.assertStopped(r, "the phone has an owner already")
        self.assertNothingInstalled()

    def test_magisk_refuses_the_module(self):
        self.put("install-refused", "")
        r = self.run_script()
        self.assertStopped(r, "Magisk's installer did not finish")
        self.assertIn("rm -f /data/local/tmp/antumbra-module.zip", self.log())
        self.assertNotIn("reboot", self.log())

    def test_firewall_not_armed_after_restart(self):
        os.remove(os.path.join(self.fake, "armed-after-reboot"))
        r = self.run_script()
        self.assertStopped(r, "the firewall is not live")
        self.assertNotIn(f"install {self.welcome}", self.log())

    def test_only_welcome_needs_the_firewall(self):
        r = self.run_script("--only", "welcome", "--welcome-build", "release")
        self.assertStopped(r, "the firewall is not live")
        self.put("prop-antumbra.fw.armed", ARMED)
        r = self.run_script("--only", "welcome", "--welcome-build", "release")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertNotIn("--install-module", self.log())

    # --- The emulator (the rehearsal's path) -----------------------------------------------

    def test_emulator_testonly(self):
        self.emulator()
        self.put("apkflags", "DEBUGGABLE HAS_CODE TEST_ONLY")
        r = self.run_script("--emulator", "--welcome-build", "testonly")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        log = self.log()
        self.assertIn(f"build-module --emulator --zip {self.module} --serial emulator-5554", log)
        self.assertNotIn("magisk", log)
        self.assertNotIn("gsm.sim.state", log)
        self.assertNotIn("reboot", log)
        self.assertIn("install -t", log)
        self.assertIn(f"[build-module] emulator: antumbra.fw.armed={ARMED}", r.stdout)


if __name__ == "__main__":
    unittest.main()
