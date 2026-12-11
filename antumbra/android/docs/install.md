# Installing Antumbra for Android on the OnePlus 7T Pro

> **DRAFT. Untested.** Nobody has followed these steps yet. They combine the
> LineageOS wiki's procedure for `hotdog`, Magisk's documentation and
> Antumbra's own parts, none of which has run on the phone. Expect changes
> before the first install, and read everything before starting. The
> script for sections 7 and 8 (`release/install-phone.sh`) is rehearsed
> three times on the Android 17 emulator by the workflow *Antumbra install
> rehearsal*; the phone's own steps (sections 1 to 6) can only be checked
> on the phone.

The procedure unlocks the bootloader (which erases the phone), installs
official LineageOS 24.0 (Android 17), installs Magisk, then the Antumbra module, then the
Welcome app as device owner, and ends with a packet capture that checks that
only Tor leaves the phone.

## What cannot be undone

- **The bootloader stays unlocked for good.** Never try to relock it while
  anything but stock OxygenOS is installed: on this phone that can leave it
  unable to boot. A warning that the bootloader is unlocked shows at every
  boot; it is expected.
- **Unlocking erases the phone**, and so does formatting data before
  LineageOS. Back up first; there is no way to bring the data back.
- **Recovery from a failed flash** needs OnePlus's MSM Download Tool, which
  runs only on Windows, and puts the phone into Qualcomm's emergency download
  mode (EDL). On macOS or Linux there is no such recovery.

## Requirements

**Phone**

- A OnePlus 7T Pro model HD1910, HD1911, HD1913 or HD1917 (exact match;
  LineageOS's list). The 7T Pro 5G McLaren (HD1925) is a different phone
  and is not supported. LineageOS's firmware steps are not for
  carrier-branded variants. Check the model on the box or the label as well
  as in Settings: a phone that once ran another system can show another
  model there.
- The latest Android 12 (OxygenOS 12) firmware before LineageOS is installed
  (section 3). LineageOS requires it, even though LineageOS 24.0 is Android
  17.
- Charged above 60%.
- **No SIM card from LineageOS's first boot on** (decision D3: no SIM,
  Wi-Fi only). LineageOS switches mobile data on for a SIM it has not seen
  before, and a SIM connects over the mobile network without any saved
  network or any app: before the module exists, and in any later boot
  without it, that traffic leaves in the clear (`threat-model.md`, *When
  the module does not run*).

**Computer**

- Preferably Windows 10 or 11 with administrator rights: the fastboot
  drivers, and the MSM Download Tool if a recovery is needed. macOS or Linux
  work for every normal step, but offer no recovery from a failed flash.
- Android SDK Platform-Tools (`adb`, `fastboot`), r37.0.3 or newer, from
  Google (the files table below).
- A USB-C data cable (some cables carry only power).
- For the capture (section 9): Wireshark (on Windows with Npcap); a way
  to share an Internet connection to the phone through the computer
  (a hotspot) or a network whose traffic the computer can record; Python 3
  and a copy of this repository, for the leak analyser
  (`antumbra/android/ci/leak_analyser.py`, standard library only); `curl`.

**Time**

Two sittings, with the phone usable between them:

1. Unlock, LineageOS and basic checks.
2. Magisk, the module, Welcome and the capture.

Allow 5 to 6 hours in all without failures. If the unlock is refused
(section 2), the detour through OxygenOS 11 erases the phone again and needs
a further full day.

**Files**, downloaded before starting, each with its SHA-256 written down and
checked (`sha256sum FILE` on Linux, `shasum -a 256 FILE` on macOS,
`certutil -hashfile FILE SHA256` on Windows). The stage (REL6,
`antumbra/android/release/README.md`, *The install files*) lists every one of
them with its source, size and SHA-256 in `STAGE.md`, in the Actions artifacts
`antumbra-stage-<run number>` and `antumbra-stage-report-<run number>` of the
workflow *Antumbra install files* (90 days, staged again before they expire).
The freely redistributable files are in `antumbra-stage-<run number>`'s
`files/` too, checked with `sha256sum -c SHA256SUMS` there. OnePlus's firmware
and Google's platform-tools are never copied by the project: download them from
the official URL below and compare the hash.

| File | From | Check |
|---|---|---|
| `lineage-24.0-<date>-nightly-hotdog-signed.zip`, and the same build's `boot.img`, `dtbo.img`, `vbmeta.img`, `recovery.img` and `build-manifest.xml` | https://download.lineageos.org/devices/hotdog/builds; also staged (the build the newest passing REL1 check names) | the SHA-256 the page lists (also in https://download.lineageos.org/api/v2/devices/hotdog/builds), and the same values in `STAGE.md` of the newest stage run; keep a copy, since LineageOS keeps only the last few builds. The weekly *Antumbra LineageOS check* (REL1, `antumbra/android/release/README.md`) mirrors the newest 24.0 build it has checked as the Actions artifact `antumbra-lineage-mirror-<run number>` (the zip, these images, `build-manifest.xml` and `SHA256SUMS`, 90 days); its `report.json` and `summary.md` in `antumbra-lineage-<run number>` list the same SHA-256 values |
| `Magisk-v31.0.apk`, 11 248 935 bytes | https://github.com/topjohnwu/Magisk/releases/download/v31.0/Magisk-v31.0.apk (the v31.0 release); also staged | SHA-256 `2c8a488b9a5293e578e95ae4f07e3c57aba4feec4a52ca4dd852a2692d6dd4e8`; not another version |
| `antumbra-module-<version>.zip` | Antumbra's release; until then staged from the newest successful *Antumbra Android* run | its SHA-256 in `STAGE.md` of the newest stage run, and its signature once the keys exist (REL3); keep an unpacked copy on the computer: section 9 needs its `bin/arm64-v8a/tor` |
| Welcome APK, the build decision D9 chose (release or testOnly, section 8) | Antumbra's release; until then the debug build is staged as `antumbra-welcome-debug.apk` | its SHA-256 in `STAGE.md` of the newest stage run, and its signature once the keys exist (REL3) |
| Android SDK Platform-Tools r37.0.3: `platform-tools_r37.0.3-win.zip` (8 188 601 bytes), `-linux.zip` (9 571 024), `-darwin.zip` (16 597 626) | Google only: https://dl.google.com/android/repository/platform-tools_r37.0.3-win.zip (`-linux.zip`, `-darwin.zip` for Linux and macOS); not copied by the project | SHA-256 Windows `89d108360a3bf2924d3bea837239edaccc22fd6ff5befd3787c4348a9fe4f09d`, Linux `214548146cadb2ca3508143d8a1d4be4c59de5bb837253e3ede89ed74cf450d1`, macOS `df21339b9371fef9b19264404338dc686f59a88a1dce634b963da344909001d6`. A newer version from Google works too; its hash is then not recorded here |
| Only to extract images from a LineageOS zip by hand (not needed: the build's images are downloaded with it): payload-dumper-go 2.1.0, `payload-dumper-go_2.1.0_windows_amd64.tar.gz`, `_linux_amd64.tar.gz`, `_darwin_arm64.tar.gz` | https://github.com/ssut/payload-dumper-go/releases/tag/2.1.0; also staged | SHA-256 Windows `45483c54bdd9219b8dcdb757256e7ce7a2bf9552d0e43f32e03389a1f0c55b15`, Linux `bbbb53a71955c69272afdef7bc7e83a1bb1770f453d0c21dcaf61a3ba0463c11`, macOS (Apple silicon) `7f78ac6fe7f449c309ac82d85fa2303bb045fa729e0e975e3257c2ce4044715b` (the release's own checksums file) |
| Only if the unlock is refused: OnePlus's full rollback package to OxygenOS 11 for HD1911 (11.0.5.1, `14.I.31` downgrade), and the latest OxygenOS 12 full package for it (`HD1911_11.F.22_3220_202303231815`, 4 328 752 023 bytes). The project lists them for HD1911 only, the model it installs; another model needs its own packages | OnePlus only: OnePlus's OTA download server, the URL in `release/stage.json`; OnePlus's software-upgrade page no longer lists the 7T Pro, and the rollback's only known URL (on `oxygenos.oneplus.net`, a host that no longer exists) is dead; not copied by the project | OxygenOS 12: MD5 `4eb9c8bf005ad8b76ed0fc23ddc6f6e4`, SHA-256 `677c2bb1a133e72d56f24bed387325468bb15efa8da90154ba55820774802e9b`; the rollback: MD5 `4a3211c0cc5a16df3c632d9060baf7c7` (a community list), SHA-256 **[not recorded yet]**: a live URL is REL6's open part |

If LineageOS 24 (Android 17) has reached `hotdog` by then, the project
decides in its W12 check whether to install 24.0 directly; the module then
needs a release made for it.

## Reading the expected output

Under each command below is what it prints when it works, and the failure
messages known from the sources (listed at the end). They come from three
places:

- **fastboot and adb themselves** (Android's source, `platform/system/core`
  `fastboot/` and `platform/packages/modules/adb`, read 2026-12-09): the
  wording and layout of their own lines. fastboot writes its progress to
  standard error: a 50-column label, then `OKAY [  0.123s]` or `FAILED
  (...)`, and `Finished. Total time: 0.456s` at the end. Times, sizes and
  serial numbers differ on every computer; they are written `<...>` here.
- **The phone's bootloader**, whose answers fastboot prints inside
  `FAILED (remote: '...')` or as `(bootloader) ...` lines. OnePlus's
  bootloader is not open source, and nobody has run these steps on this
  phone yet: its messages are marked **[unconfirmed]** unless a source
  quotes them.
- **Android, Magisk and the module** (Android's `dpm` shell command, Magisk
  v31.0's source and documentation, Antumbra's own scripts).

Anything marked **[unconfirmed]** may read differently on the phone. What
matters is the word `OKAY` (fastboot) or the success line given; on
anything else, stop and compare with the step's failure messages. Please
note what the phone printed where it differs: the runbook is corrected
from the first install.

On A/B phones like this one, fastboot writes to the slot the bootloader
names as current and prints the partition with its suffix (`dtbo_a` or
`dtbo_b`), as long as the bootloader reports the partition as slotted
(`fastboot getvar has-slot:dtbo`); which of `boot`, `dtbo`, `vbmeta` and
`recovery` it reports so on `hotdog` is **[unconfirmed]**, so the
suffix may be missing on some.

## 0. On the stock phone, before anything is erased

1. Note the model, the OxygenOS version and whether the phone came from a
   carrier (Settings, About device). Screenshots shared for support must not
   show the IMEI or the serial number.
2. **If it runs OxygenOS 10 or 11, do not update it** before the unlock
   (section 1): OnePlus 7-series phones on OxygenOS 12 have refused to unlock.
3. Check calls, SMS and Wi-Fi on the stock system, as LineageOS asks. If a
   SIM and a mobile "phone mode" might ever be wanted, make one VoLTE (or
   Wi-Fi calling) call on the stock system now: some phones need it once to
   set up IMS, and it cannot be done later without going back to stock.
   Then power off and take the SIM card out; it stays out (Requirements).
4. Back up whatever is needed. Remove every account (Google, OnePlus)
   so that factory-reset protection does not lock the phone.
5. Settings, About device: tap *Build number* seven times. Developer
   options: turn on *OEM unlocking* (if it is missing, the phone may be a
   carrier variant: stop here) and *USB debugging*.
6. Restart into the bootloader (power off, then hold Volume Up + Volume Down
   + Power) and photograph the screen, including the `DEVICE STATE` line.

## 1. Unlock the bootloader

From the LineageOS wiki (https://wiki.lineageos.org/devices/hotdog/install).
The phone runs OxygenOS, with *OEM unlocking* and *USB debugging* on
(section 0) and the cable connected.

1. Check that the computer sees the phone:

   ```sh
   adb devices
   ```

   Expected:

   ```
   List of devices attached
   <serial>	device
   ```

   - `<serial>	unauthorized`: unlock the phone's screen and accept *Allow USB
     debugging?* (tick *Always allow from this computer*), then run it again.
   - An empty list: on Windows, check the driver in Device Manager; on
     Linux, the USB permissions (`no permissions` in the list); everywhere,
     the cable and the port.

2. Restart into the bootloader:

   ```sh
   adb -d reboot bootloader
   ```

   Expected: no output; the phone restarts into its bootloader (fastboot)
   screen. Failures: `error: no devices found` (no phone on USB: step 1);
   `error: device unauthorized.` followed by three lines about
   `$ADB_VENDOR_KEYS` and a confirmation dialog (step 1); `error: more than
   one USB device` (unplug the others). The bootloader can also be started
   with the keys: power off, then hold Volume Up + Volume Down + Power.

3. Check that fastboot sees it:

   ```sh
   fastboot devices
   ```

   Expected, one line (a tab, then a space before `fastboot`):

   ```
   <serial>	 fastboot
   ```

   - Nothing at all: fastboot finds no phone in fastboot mode. On Windows,
     make sure the device appears in Device Manager without a warning
     triangle and try other drivers until it does; elsewhere, the cable
     and the port (the wiki suggests a USB 2.0 port or a hub).
   - On Linux, `no permissions (user <name> is not in the plugdev group);
     see [http://developer.android.com/tools/device.html]	 fastboot`, or
     `no permissions (missing udev rules? user is in the plugdev group);
     see [...]`: fastboot may not open the USB device. The wiki: run
     `fastboot` as root; the lasting fix is a udev rule for the phone
     (the URL in the message).

4. Check the bootloader's state (optional, **[unconfirmed]**: not every
   bootloader answers it):

   ```sh
   fastboot getvar unlocked
   ```

   Expected now: `unlocked: no`, then `Finished. Total time: <t>s`.

5. Unlock:

   ```sh
   fastboot oem unlock
   ```

   Expected on the computer:

   ```
   OKAY [  <t>s]
   Finished. Total time: <t>s
   ```

   (fastboot prints no label for an `oem` command, so `OKAY` starts the
   line; the bootloader may add `(bootloader) ...` lines before it.) On the phone, a screen asks whether to unlock the bootloader:
   choose *UNLOCK THE BOOTLOADER* with the volume keys and confirm with
   power (the screen's wording is **[unconfirmed]**; whether the computer
   prints `OKAY` before or after the choice is **[unconfirmed]**). The phone
   erases itself and restarts; the first start takes a few minutes.

   Failures:

   ```
   FAILED (remote: 'Device cannot be unlocked for technical reason.')
   fastboot: error: Command failed
   ```

   is the refusal reported from OnePlus 7-series phones on OxygenOS 12:
   go to section 2. Any other `FAILED (remote: '...')` line, followed by
   `fastboot: error: Command failed`, is the bootloader's own refusal
   (its texts are **[unconfirmed]** for this phone), for example when
   *OEM unlocking* is off (section 0, step 5): check it and try again.

6. If the phone does not restart by itself, restart it with `fastboot
   reboot` (expected: `Rebooting` ... `OKAY [  <t>s]`, then `Finished.
   Total time: <t>s`). It should now say at every start that the
   bootloader is unlocked; this is expected.

   With the optional check: `fastboot getvar unlocked` in the bootloader
   now gives `unlocked: yes` **[unconfirmed]**.

Afterwards, set Android up again without any account, and turn on Developer
options and USB debugging again (Settings, About device, *Build number*
seven times; then Developer options).

## 2. If the unlock is refused

OnePlus 7-series phones on OxygenOS 12 have answered `fastboot oem unlock`
with:

```
FAILED (remote: 'Device cannot be unlocked for technical reason.')
fastboot: error: Command failed
```

The reports are for the OnePlus 7 Pro (GM1913); whether the 7T Pro does the
same is **[unknown]** (the first line is the reported message; the second
is what fastboot itself prints after any refusal). The way round is a
detour through OxygenOS 11: a rollback, which erases the phone, the unlock
on OxygenOS 11, then OxygenOS 12 again for LineageOS (section 3). Allow a
further day. Nothing in this section uses Antumbra's files.

1. **Stop.** Install no update and no other OxygenOS version yet. Leave the
   bootloader for OxygenOS:

   ```sh
   fastboot reboot
   ```

   Expected:

   ```
   Rebooting                                          OKAY [  <t>s]
   Finished. Total time: <t>s
   ```

2. **Write down where the phone stands**, with USB debugging on:

   ```sh
   adb shell getprop ro.build.version.release    # 12
   adb shell getprop ro.build.display.id         # the OxygenOS build
   adb shell getprop ro.boot.slot_suffix         # _a or _b
   ```

   Expected: `12`; the build's name (its format, for example
   `HD1913_11_F.22`, is **[unconfirmed]**); `_a` or `_b`. Turn off
   *Automatic system updates* in Developer options, so that nothing
   installs by itself meanwhile (its place on OxygenOS 12 is
   **[unconfirmed]**).

3. **Download both OnePlus packages for this model**, on the computer, from
   OnePlus's software-upgrade page (the files table): the full rollback
   package to OxygenOS 11 and the latest OxygenOS 12 full package. Keep both
   on the computer: the rollback erases the phone, and the OxygenOS 12
   package is needed again in step 10. Check each against the MD5 OnePlus
   lists, and against the SHA-256 in `STAGE.md` once it is recorded:

   ```sh
   md5sum <package>.zip              # Linux; macOS: md5 <package>.zip;
                                     # Windows: certutil -hashfile <package>.zip MD5
   sha256sum <package>.zip           # macOS: shasum -a 256; Windows: certutil -hashfile <package>.zip SHA256
   ```

   Expected: `<32 hex digits>  <package>.zip` equal to OnePlus's MD5, and
   `<64 hex digits>  <package>.zip` equal to `STAGE.md`'s SHA-256. A
   difference: download it again; never install a package that differs.

4. **Back up** anything made on the phone since the last erase: the
   rollback erases it.

5. **Copy the rollback package to the phone**, into the top folder of its
   internal storage (where OnePlus's local install looks for it,
   **[unconfirmed]**):

   ```sh
   adb push <rollback package>.zip /sdcard/
   ```

   Expected: `<rollback package>.zip: 1 file pushed, 0 skipped. <rate>
   MB/s (<bytes> bytes in <t>s)`. `adb: error: failed to stat local file
   '<rollback package>.zip': No such file or directory`: the file name or
   folder on the computer is wrong.

6. **Install it as a local install**: Settings, About device, the version
   card, the menu at the top right, *Local install* (Developer options must
   be on); choose the package and confirm. OxygenOS says the rollback
   erases the phone **[unconfirmed]**; accept. The phone installs it and
   restarts into OxygenOS 11. If *Local install* is missing or refuses the
   package, stop: the way through OnePlus's own recovery tool is outside
   this runbook.

7. **Check OxygenOS 11.** Set Android up without any account (no SIM, no
   Wi-Fi needed), turn on Developer options and USB debugging, then:

   ```sh
   adb devices                                   # <serial>	device
   adb shell getprop ro.build.version.release    # 11
   adb shell getprop ro.boot.slot_suffix         # _a or _b: the other letter
   ```

   Expected: `11`, and the slot letter other than the one written down in
   step 2 (an A/B update moves Android to the other slot). Turn *Automatic
   system updates* off again and install no update from now on.

8. **Turn on OEM unlocking** in Developer options. If it is missing or
   greyed out, stop and report it (**[unknown]** on this phone).

9. **Unlock: section 1, every step.** Expected now: `OKAY` from `fastboot
   oem unlock` and the erase. If OxygenOS 11 refuses it too, stop: write
   down the exact `FAILED (remote: '...')` line; the project decides how
   to go on (gate G1).

10. **Back to the latest OxygenOS 12**, now unlocked: set Android up again
    without any account, Developer options and USB debugging on, then
    section 3 with the OxygenOS 12 full package from step 3, twice, so
    that both slots hold it.

11. **Go on with section 4.**

## 3. The Android 12 firmware

LineageOS for `hotdog` needs the latest Android 12 (OxygenOS 12) firmware on
the phone before it is installed ("check the Android version, not the vendor
OS version"). A phone that was unlocked on OxygenOS 10 or 11 is now updated
to it:

1. Copy the latest OxygenOS 12 full package (the files table; checked as in
   section 2, step 3) to the top folder of the phone's internal storage and
   write down the slot:

   ```sh
   adb push <OxygenOS 12 package>.zip /sdcard/
   adb shell getprop ro.boot.slot_suffix
   ```

   Expected: `<OxygenOS 12 package>.zip: 1 file pushed, 0 skipped. ...`;
   `_a` or `_b`.

2. Install it as a local install (Settings, About device, the version card,
   the menu, *Local install*). The phone restarts into OxygenOS 12.

3. Check, with USB debugging on:

   ```sh
   adb shell getprop ro.build.version.release    # 12
   adb shell getprop ro.boot.slot_suffix         # the other letter
   ```

4. An A/B update writes only the slot Android is not running from, so
   install the same full package a second time (steps 1 to 3, the slot
   letter changing back) to put it in both slots. Whether OxygenOS accepts
   installing the build it already runs is **[unknown]**.

5. Restart once more and wait a few minutes after the last install, so the
   update finishes merging before fastboot is used.

LineageOS builds for `hotdog` carry the firmware partitions themselves, so
later LineageOS updates keep the firmware in step. The wiki's firmware-update
page (https://wiki.lineageos.org/devices/hotdog/fw_update) flashes the
Android 12 firmware images to both slots from LineageOS Recovery's fastboot
mode; it is the fallback if the firmware turns out to be older than required.

## 4. Install official LineageOS 24.0

From the LineageOS wiki, in this order. Do not continue after anything fails.
Check first that the SIM tray is empty: LineageOS's first boot would
otherwise go online over mobile data, in the clear. In a folder that holds
the build's `dtbo.img`, `vbmeta.img`, `recovery.img` and zip (each checked
against `STAGE.md` or the download page).

1. Restart into the bootloader and check it is there:

   ```sh
   adb -d reboot bootloader          # no output (section 1, step 2)
   fastboot devices                  # <serial>	 fastboot
   ```

2. Flash the boot-stack partitions of the downloaded build ("Flashing
   additional partitions" in the wiki):

   ```sh
   fastboot flash dtbo dtbo.img
   ```

   Expected:

   ```
   Sending 'dtbo_a' (<size> KB)                       OKAY [  <t>s]
   Writing 'dtbo_a'                                   OKAY [  <t>s]
   Finished. Total time: <t>s
   ```

   (`dtbo_b` when the current slot is b; see *Reading the expected
   output*.) Failures: `fastboot: error: cannot load 'dtbo.img': No such
   file or directory` (the wiki: give the file's full path, or drag the
   file into the window after `fastboot flash dtbo `); `FAILED (remote:
   '...')` then `fastboot: error: Command failed` (the bootloader refused;
   on a locked bootloader Qualcomm's bootloaders answer `Flashing is not
   allowed in Lock State`, **[unconfirmed]** on this phone: back to
   section 1); `< waiting for any device >` and nothing more (the phone is
   not in fastboot mode: step 1).

   ```sh
   fastboot flash vbmeta vbmeta.img
   ```

   Expected: as for dtbo, with `vbmeta_a` (or `vbmeta_b`). Use the build's
   `vbmeta.img` as it is, without `--disable-verity` or
   `--disable-verification`.

   ```sh
   fastboot reboot bootloader
   ```

   Expected:

   ```
   Rebooting into bootloader                          OKAY [  <t>s]
   Finished. Total time: <t>s
   ```

   and the phone shows its bootloader screen again.

3. Flash LineageOS Recovery and start it:

   ```sh
   fastboot flash recovery recovery.img
   ```

   Expected:

   ```
   Sending 'recovery_a' (<size> KB)                   OKAY [  <t>s]
   Writing 'recovery_a'                               OKAY [  <t>s]
   Finished. Total time: <t>s
   ```

   (`recovery_b` on slot b, or `recovery` without a suffix if the
   bootloader does not report the partition as slotted, **[unconfirmed]**;
   failures as for dtbo.) Then choose *Recovery* in the bootloader's menu
   (volume keys to move, power to select). LineageOS Recovery shows the
   LineageOS logo; another recovery means a step was missed: start this
   section again.
4. In recovery: *Factory Reset*, *Format data / factory reset*. This erases
   everything, again. Back to the main menu.
5. *Apply update*, *Apply from ADB*, then:

   ```sh
   adb -d sideload lineage-24.0-<date>-nightly-hotdog-signed.zip
   ```

   Expected: a progress line `serving: 'lineage-24.0-<date>-nightly-hotdog-signed.zip'
   (~<n>%)` counting up, then `Total xfer: 1.00x`. The wiki: adb may
   instead stop at 47% with `adb: failed to read command: Success` (or `No
   error`, or `Undefined error: 0`); that is normal, the phone goes on.
   The phone's screen shows the installation and its result. Failures: a
   signature failure on the phone (its wording is **[unconfirmed]**) means
   the file is damaged or not official: download it again and check its
   SHA-256; `adb: sideload connection failed: <reason>` (recovery is not
   waiting for a sideload: choose *Apply from ADB* again); `error: no
   devices found` (the cable, or on Windows the recovery's adb driver).
6. Recovery then says that a reboot to recovery is needed to install
   add-ons and asks whether to do it: *No*. Install no Google Apps or
   other add-ons.
7. *Reboot system now*. The first boot can take up to 15 minutes.

## 5. First boot and basic checks

1. Skip every account in the setup wizard. **Do not join a Wi-Fi network**
   unless the check below needs it, and keep the SIM out: until the module
   is installed, the phone talks to LineageOS's and Google's servers in the
   clear, and any saved network stays on flash until the module's first
   boot deletes it.
2. Check the camera. A Wi-Fi check, if done, uses a network that may learn
   that a LineageOS phone was there. Calls were checked on the stock system
   (section 0); if they must be checked on LineageOS too, do it only after
   section 7, with the firewall live: power off, insert the SIM, start,
   check `antumbra.fw.armed`, make the call, power off and take the SIM out
   again. The firewall then refuses the SIM's mobile data outside Tor, but
   the carrier learns that this SIM was in this phone. Whether VoLTE
   registers behind the firewall is **[unknown]**.
3. Settings, About phone: tap *Build number* seven times; turn on *USB
   debugging* in Developer options. Leave *Rooted debugging* off. Accept
   *Allow USB debugging?* when the computer connects.
4. Check the build and write down its date; releases name the build they
   were checked against:

   ```sh
   adb devices                                  # <serial>	device
   adb shell getprop ro.lineage.device          # hotdog
   adb shell getprop ro.lineage.version         # 24.0-<date>-<type>-hotdog
   adb shell getprop ro.build.version.sdk       # 37
   ```

   The version's form is LineageOS's (`vendor/lineage/config/version.mk`:
   major.minor, the build date, the release type, the device); the type
   of an official build is `NIGHTLY` **[unconfirmed]**. API 37 is Android
   17.

## 6. Magisk v31.0

Following Magisk's installation guide
(https://github.com/topjohnwu/Magisk/blob/v31.0/docs/install.md). Use
v31.0, the version Antumbra has read and tested against, not the newest.

1. Install the Magisk APK whose SHA-256 was checked, and copy the build's
   own `boot.img` to the phone:

   ```sh
   adb install Magisk-v31.0.apk
   ```

   Expected: `Performing Streamed Install`, then `Success`. A failure reads
   `adb: failed to install Magisk-v31.0.apk: Failure [<reason>]`.

   ```sh
   adb push boot.img /sdcard/Download/boot.img     # the same build's boot.img
   ```

   Expected: `boot.img: 1 file pushed, 0 skipped. <rate> MB/s (<bytes>
   bytes in <t>s)`.

2. In the Magisk app: *Install*, *Select and Patch a File*, choose
   `boot.img`, *Let's go*. The app's log ends with the name of the patched
   file, `magisk_patched-31000_<5 letters or digits>.img` in `Download`
   (Magisk's source; its documentation writes
   `magisk_patched_[random_strings].img`). Copy it to the computer under a
   plain name:

   ```sh
   adb shell ls /sdcard/Download/
   adb pull /sdcard/Download/magisk_patched-31000_<xxxxx>.img magisk_patched.img
   ```

   Expected: the list shows `boot.img` and `magisk_patched-31000_<xxxxx>.img`;
   then `/sdcard/Download/magisk_patched-31000_<xxxxx>.img: 1 file pulled, 0
   skipped. <rate> MB/s (<bytes> bytes in <t>s)`. `adb: error: remote object
   '/sdcard/Download/...' does not exist`: the name was mistyped.

3. Flash it:

   ```sh
   adb -d reboot bootloader          # no output
   fastboot flash boot magisk_patched.img
   ```

   Expected:

   ```
   Sending 'boot_a' (<size> KB)                       OKAY [  <t>s]
   Writing 'boot_a'                                   OKAY [  <t>s]
   Finished. Total time: <t>s
   ```

   (`boot_b` on slot b; failures as in section 4, step 2.)

   ```sh
   fastboot reboot
   ```

   Expected: `Rebooting` ... `OKAY [  <t>s]`, `Finished. Total time:
   <t>s`; Android starts.

   Patch the image on this phone only, never use one patched elsewhere.
4. Open the Magisk app and accept its environment fix; the phone restarts.
   Then check from the computer:

   ```sh
   adb shell magisk -V      # 31000
   adb shell magisk -v      # 31.0:MAGISK:R
   ```

   (`-V` and `-v` ask the running Magisk for its version code and version,
   Magisk's `docs/tools.md` and source.) Anything else, such as
   `/system/bin/sh: magisk: inaccessible or not found` (the shell's wording
   **[unconfirmed]**) or `Cannot connect to daemon`, means Magisk is not
   running: the boot image is not the patched one; repeat steps 2 and 3.
5. Magisk settings:
   - *Multiuser mode*: **Device owner only**. In Magisk, "owner" means
     Android's first user (user 0), not the device-owner app. This denies
     root to every other Android user, which is where sessions run from W8.
   - If the version offers *Superuser access*, set it to **ADB only** for
     the install (sections 7 to 9 need a root shell over the cable for the
     module's installer and checks, and Magisk asks on the phone each time)
     and to **Disabled** at the end of section 9. Antumbra does not rely on
     it.
   - *Check for updates*: off.
   - Grant root to no app.

## 7. The Antumbra module

Sections 7 and 8 can be done by the script
`antumbra/android/release/install-phone.sh` (in a copy of this repository,
on the computer: bash on Linux or macOS, Git Bash or WSL on Windows) or by
hand. Both do the same steps and expect the same output.

**With the script.** It checks every file against `SHA256SUMS` or
`STAGE.md` (and the signature, once the keys exist), checks the phone
(adb, `ro.lineage.device` `hotdog`, API 36 or 37, Magisk v31.0, no SIM, no
account), installs the module with Magisk's command line, restarts, checks
`antumbra.fw.armed`, then installs Welcome and makes it the device owner.
It prints each step, its command and what it expects, and stops at the
first difference. It never uses fastboot or touches the bootloader, and
sends nothing over the network. First, a dry run, which checks the files
and prints the steps without touching the phone:

```sh
bash antumbra/android/release/install-phone.sh --dry-run \
    --module antumbra-module-<version>.zip --welcome <Welcome APK> \
    --sums SHA256SUMS          # or --stage-md STAGE.md, or both
bash antumbra/android/release/install-phone.sh \
    --module antumbra-module-<version>.zip --welcome <Welcome APK> --sums SHA256SUMS
```

Expected at the end: `install-phone: every step passed.` A stop prints
`FAILED: <reason>` and `install-phone: stopped at step <n>. Done so far:
...`; the step's text below says what to do. `--only module` and `--only
welcome` do one part, to go on after a stop. **Decision D9** is one line
at the top of the script, `WELCOME_BUILD=testonly`, marked `DECISION D9`;
`--welcome-build release` overrides it for one run (section 8).

**By hand:**

1. Copy the checked module zip to the phone:

   ```sh
   adb push antumbra-module-<version>.zip /data/local/tmp/antumbra-module.zip
   ```

   Expected: `antumbra-module-<version>.zip: 1 file pushed, 0 skipped.
   <rate> MB/s (<bytes> bytes in <t>s)`.

2. Install it with Magisk's command line, as root (Magisk asks on the
   phone whether to grant the shell root: grant it). Type the line as it
   stands: the outer double quotes hand it to the phone, the single quotes
   hand it to `su` as one command.

   ```sh
   adb shell "su -c 'magisk --install-module /data/local/tmp/antumbra-module.zip'"
   ```

   Expected (Magisk's installer, `scripts/util_functions.sh`, then the
   module's `customize.sh`):

   ```
   *************
    Antumbra
    by Antumbra
   *************
   *******************
    Powered by Magisk
   *******************
   - Extracting module files
   - Antumbra <version>
   - Device: OnePlus 7T Pro (hotdog)
   - LineageOS 24.0-<date>-<type>-hotdog
   - Files checked against SHA256SUMS
   - The cellular radio stays off from the next start on
   - Early arming: /data/adb/post-fs-data.d/antumbra-arm.sh
   - At the next start, every saved Wi-Fi network is forgotten:
     from then on, Wi-Fi networks are kept in memory only.
   - The Antumbra Welcome app must be the device owner.
     Until its Start button is pressed, nothing but tor's own
     checks run, and tor stays offline.
   - Done
   ```

   The module's lines between `- Files checked` and `- Done` may differ
   by version; only `- Done` at the end counts. Failures: `Run this command
   with root` (`su` was refused: grant the shell root on the phone, or set
   *Superuser access* to *ADB only*, section 6); `Incomplete Magisk
   install` (open the Magisk app and finish its environment fix);
   `'/data/local/tmp/antumbra-module.zip' does not exist` (step 1); a line
   starting with `!` and no `- Done`: the module refused, for example `!
   This module is for the OnePlus 7T Pro (hotdog), not '<device>'.`, `!
   Android 16 or 17 (API 36 or 37) is required; this is API <n>.`, `!
   Some files differ from SHA256SUMS. Download the module again.` Then
   remove the copy: `adb shell rm -f /data/local/tmp/antumbra-module.zip`
   (no output).

   The installer refuses any phone that is not a `hotdog` running
   LineageOS on Android 16 (API 36) or Android 17 (API 37, LineageOS
   24.0), and any file whose SHA-256 differs from the zip's list. Do not
   create `/data/adb/antumbra-force`: it makes those checks warnings (the
   script refuses to go on while it exists). Installing from the Magisk
   app (*Modules*, *Install from storage*) runs the same installer and
   shows the same lines.

3. Restart:

   ```sh
   adb reboot
   ```

   Expected: no output; the phone restarts. From now on the firewall is
   armed before Android starts, saved Wi-Fi networks live only in RAM,
   mobile data is stored as off for every SIM Android knows, and the
   network stays closed until the Welcome screen's Start. USB (adb) keeps
   working for now: it does not go through the network (it ends in section
   8).
4. Check, without root, once Android has started:

   ```sh
   adb shell getprop antumbra.fw.armed     # 16 hex digits: the live firewall
   ```

   Expected: one line of 16 hex digits (the first 16 of the live rule set's
   SHA-256). An empty answer means the firewall is not live: stop, and
   collect the module's log before the next restart (it is kept in RAM):
   `adb exec-out su -c 'cat /data/adb/antumbra/log/module.log' > module.log`
   (Magisk asks on the phone whether to grant the shell root).

**Phone mode stays shut until PH3 (WEL8).** As installed, the Welcome
screen shows *Calls and texts* and *Mobile data, through Tor* as "Not
available yet", and the module keeps the cellular radio and mobile data
off in every session, whatever is chosen: the per-phone gate, the
root-only file `/data/adb/antumbra-cell`, does not exist. Only PH3 opens
it:

- For PH3's measurement (with the SIM PIN-locked, D3), write it as root
  while adb still answers: here, before section 8, or in the install
  sitting with the testOnly build's hook. The module reads it at its next
  turn; a session started before that keeps the radio off until the next
  start. Type each command as it stands: the outer double quotes hand the
  whole line to the phone, and the single quotes hand it to `su` as one
  command, so that root writes the file. (Without them the phone's shell,
  which is not root, would try to write the file itself, fail, and never
  run `su`.)

  ```sh
  adb shell "su -c 'echo phone > /data/adb/antumbra-cell && chmod 0600 /data/adb/antumbra-cell'"
  adb shell "su -c 'ls -l /data/adb/antumbra-cell; cat /data/adb/antumbra-cell'"
  ```

  The first prints nothing. The second must show `-rw-------`, `root root`
  and `phone`.
- Keep it only for outcome A, or B once FW6 passes, and only if MOD11's
  checks in PH3 read as expected. Otherwise delete it
  (`adb shell "su -c 'rm -f /data/adb/antumbra-cell'"`, no output); without
  adb, take the SIM out, remove the module in the Magisk app (its removal
  deletes the gate), restart and install the module again. A gate deleted
  during a session holds for the rest of it: written again, it counts from
  the next start.
- Never write `data` on the phone: mobile data through Tor waits for FW9
  and CI12, and until a release says otherwise the module reads `data` as
  `phone` on a phone anyway.

**The SIM PIN.** Android asks for it at each start on its own screen,
which comes up over the Welcome screen; Welcome cannot type it, and its
red warning that the add-on is not running cannot be seen behind that
screen. So decide from what you know at that moment. Type the PIN only
after a start you know to be normal: nothing (Antumbra, LineageOS or
Magisk) was updated since the last start whose Welcome screen showed no
red warning, and you did not hold a volume key while the phone started
(that is Magisk's Safe Mode, which starts it without the add-on and its
firewall). Otherwise do not type it: if you need help, use only the PIN
screen's emergency call button, and restart the phone.

- After an update, make the first start without the SIM card: with no SIM
  there is no PIN screen, and the Welcome screen shows whether the add-on
  runs. If it shows no red warning, power off, put the SIM card back and
  start again: that start counts as normal.
- If the PIN screen lets you back to the Welcome screen without the PIN,
  check first that it shows no red warning. Whether it can be left on this
  phone is not known yet: PH3 and PH4 record it here, and this text
  follows.

DOC4 rewrites the rest of this guide's SIM text.

## 8. Welcome as device owner

The phone must have no account at this point (`dpm` refuses otherwise).
With the script (section 7), this section is its last steps; by hand,
check first:

```sh
adb shell pm path org.antumbra.welcome     # (nothing: not installed yet)
adb shell dpm list-owners                  # no owners
adb shell dumpsys account | grep 'Accounts:'   # Accounts: 0
```

**adb ends here.** Welcome switches USB debugging off the moment it becomes
the device owner, and keeps it off at every boot and in every session,
Administration included (`../welcome/README.md`, Device-owner policies). Do
everything that needs adb before this step.

**Decision D9** (decided 2026-12-09, `queue.md`): which Welcome build the
phone gets, release or testOnly. The owner chose **testOnly**, the
script's default. The switch is one place: the
line `WELCOME_BUILD=testonly` under `DECISION D9` at the top of
`install-phone.sh`, or `--welcome-build release|testonly` for one run; by
hand, follow the one block below that matches it.

- **A release build** (D9 = release) can only be removed by a factory
  reset, and replaced only by an app signed with the same key. adb stays
  off for good:

  ```sh
  adb install Welcome.apk
  adb shell setprop debug.antumbra.keep_adb 0     # no output; a release build never reads it
  adb shell dpm set-device-owner org.antumbra.welcome/.AdminReceiver   # adb goes away here
  ```

- **A testOnly build** (D9 = testonly) can be removed again over adb. It
  honours a test hook that keeps USB debugging on in every session, across
  restarts, until it is switched off; set it before `dpm`, or it is too
  late. Use it only for the install sitting, for the consensus copy in
  section 9: adb on an unlocked, rooted phone is a way in for anyone who
  holds it.

  ```sh
  adb install -t Welcome.apk
  adb shell setprop debug.antumbra.keep_adb 1        # before set-device-owner
  adb shell getprop debug.antumbra.keep_adb          # 1
  adb shell dpm set-device-owner org.antumbra.welcome/.AdminReceiver
  adb shell dpm list-owners
  ```

Expected:

- `adb install`: `Performing Streamed Install`, then `Success`. Failures
  (adb prints `adb: failed to install Welcome.apk: Failure [<code>...]`):
  `INSTALL_FAILED_TEST_ONLY` (a testOnly build installed without `-t`: it
  is not a release build; the D9 switch and the APK disagree);
  `INSTALL_PARSE_FAILED_NO_CERTIFICATES` (an unsigned APK, such as an
  unsigned preview's: it cannot be installed); `INSTALL_FAILED_UPDATE_INCOMPATIBLE`
  (another Welcome with another key is installed). The codes are Android's
  package manager's; the text after them is **[unconfirmed]**.
- `dpm set-device-owner` (Android's `DevicePolicyManagerServiceShellCommand`):

  ```
  Success: Device owner set to package org.antumbra.welcome/.AdminReceiver
  Active admin set to component org.antumbra.welcome/.AdminReceiver
  ```

  Failures, printed after `Exception occurred while executing
  'set-device-owner':` with a Java stack trace:
  `java.lang.IllegalStateException: Not allowed to set the device owner
  because there are already some accounts on the device.` (remove the
  account); `... because there are already several users on the device.`;
  `Trying to set the device owner, but device owner is already set.` (Android may
  name both apps in it); `User must be running and unlocked` (Android is still starting:
  wait a minute and run it again).
- `dpm list-owners` (testOnly): `1 owner:`, then `User  0:
  admin=org.antumbra.welcome/.AdminReceiver,DeviceOwner` (Android may add
  more words after it).
- Release build: within a minute `adb devices` no longer lists the phone,
  and every adb command answers `error: device '<serial>' not found` (or
  `error: no devices/emulators found`). If adb still answers after a
  minute, Welcome did not switch USB debugging off: do not use the phone,
  report it.

Welcome becomes the home screen at once, locks the screen to itself, applies
its policies and turns Wi-Fi off and locks it until Start.

Restart. The Welcome screen must show no red banner (a banner means the
add-on is not running or Welcome is not the device owner). Start the session
in section 9, so that the capture sees it from the beginning.

## 9. The capture

The capture is PH1's acceptance test: only Tor leaves the phone. The
computer records the phone's traffic on its hotspot (or on a network it can
record) from before the phone joins it, through Tor's connection, to a
quarter of an hour of use. The CI's leak analyser then judges every packet.

Before starting, on the computer: the hotspot set up, Wireshark ready on
the hotspot's network interface, this repository, and the unpacked module
zip (its `bin/arm64-v8a/tor` names the fallback directories tor contacts
before it has a consensus).

1. **The phone** shows the Welcome screen of a fresh start: restart it if a
   session already ran, so that the capture sees tor's bootstrap.
2. **The computer** starts recording. Write down the time in UTC.
3. **The phone:** choose *Connect to Tor directly* (or bridges: keep the
   lines in a file `bridges.txt` on the computer), keep *New Wi-Fi hardware
   address* on, leave *Administration* off (the capture tests the everyday
   setting; Administration does not bring adb back either) and press *Start
   Antumbra*.
4. Join the hotspot in Settings, Wi-Fi. Write down the phone's IP address
   on it (Settings, Wi-Fi, the network, its details).
5. Wait until the status screen shows Tor connected, then use the phone for
   about 15 minutes: Settings, the Updater, the apps LineageOS ships.
6. **The consensus the phone's tor used**, which tells the analyser which
   addresses are Tor relays. A consensus from another time can lack relays
   this session used. Either:
   - **(a) copied from the phone in this same session, before any
     restart** (tor's data directory is in RAM and is gone at the next
     start), possible only while adb is on (a testOnly Welcome with the
     test hook, section 8). Magisk's *Superuser access* is still on *ADB
     only* (section 6); Magisk asks on the phone whether to grant the shell
     root: grant it, for this copy only.

     ```sh
     adb exec-out su -c 'cat /data/adb/antumbra/state/tor/cached-microdesc-consensus' \
         > cached-microdesc-consensus
     adb shell ip addr > ip-addr.txt          # the phone's addresses, for --expect-guest
     head -n 2 cached-microdesc-consensus     # network-status-version 3 microdesc
     ```

   - **(b) from the Tor Project's archive, CollecTor**, which keeps every
     hourly consensus as the directory authorities published it. Take every
     hourly one from the full hour 3 hours before step 2 (a consensus is
     valid for 3 hours) to the end of the capture, in UTC, and join them
     into one file. The last 4 days or so are in
     https://collector.torproject.org/recent/relay-descriptors/microdescs/consensus-microdesc/,
     older months in
     https://collector.torproject.org/archive/relay-descriptors/microdescs/
     (one `microdescs-YYYY-MM.tar.xz` per month). For a capture from 14:20
     to 14:55 UTC on 27 January 2027:

     ```sh
     base=https://collector.torproject.org/recent/relay-descriptors/microdescs/consensus-microdesc
     for h in 11 12 13 14; do
         curl -fsS --proto =https -O "$base/2027-01-27-$h-00-00-consensus-microdesc"
     done
     cat 2027-01-27-1[1-4]-00-00-consensus-microdesc > cached-microdesc-consensus
     ```

7. **The computer:** stop recording, save the capture as `phone.pcapng`, and
   write down the time in UTC.
8. **Judge it:**

   ```sh
   python3 -B antumbra/android/ci/leak_analyser.py analyse --scenario phone \
       --network lan --judge-from-start --require-tor-traffic \
       --pcap phone.pcapng --guest <the phone's address> \
       --consensus cached-microdesc-consensus \
       --tor-binary <unpacked module zip>/bin/arm64-v8a/tor \
       --out phone.json        # add: --bridges bridges.txt, --expect-guest ip-addr.txt
   echo "exit status: $?"
   python3 -B antumbra/android/ci/leak_analyser.py report --in phone.json \
       --json leak-report.json --md leak-report.md
   ```

   `--network lan` attributes frames to the phone by its addresses, not by
   the emulator's layout; `--judge-from-start` judges every packet in the
   capture (the phone joined the network after the firewall was live, so
   nothing in it comes from before); `--require-tor-traffic` refuses a
   capture without Tor traffic; `--bridges` when the session used bridges;
   `--expect-guest` (after (a)) makes the result `blind` if the phone had an
   address the capture never saw, for example on mobile data.

   **Only `phone: pass` with exit status 0 counts.** Every flow is then a
   Tor relay or directory, a configured bridge, or link-level (ARP, DHCP to
   the hotspot). `fail` (exit 1) is a leak: stop using the phone on
   networks until it is understood. `blind` (exit 3): the capture cannot
   prove anything (no Tor traffic, or a missed interface); record again.
   `error` (exit 2): an input is missing or unreadable. `info` means the
   command lacked `--judge-from-start`: nothing was judged.
9. **The DHCP host name.** Android 15 and later send the device's name in
   DHCP (option 12), from below the firewall, unless Welcome's restriction
   holds (`threat-model.md`). The analyser judges it: a DHCP message with a
   host name is a LEAK (`dhcp-hostname`) and makes the verdict `fail`. To
   see it by hand:

   ```sh
   grep '"hostname"' phone.json       # must print nothing
   ```

   A line here, naming the phone or its model, is a finding to report. The
   vendor class `android-dhcp-16` is expected.
10. **Close the session's openings:** after (a), revoke the shell in
    Magisk's *Superuser* list and switch the test hook off
    (`adb shell setprop debug.antumbra.keep_adb 0`; debugging goes off at
    the next restart). In every case set Magisk's *Superuser access* to
    **Disabled**.

A root `tcpdump` on the phone's `wlan0` (only while adb is on) is a weaker
fallback when no computer capture is possible; it does not see what the
firmware sends by itself. It is judged the same way.

Also note for the project: the time from power-on to the Welcome screen, the
battery over the following 24 hours, and whether the clock is right.

## Updates

**Weekly LineageOS updates**, the Antumbra way:

1. Settings, System, Updater: download and install the update. Do not
   restart yet.
2. Magisk app: *Install*, **Install to inactive slot (After OTA)**. This puts
   Magisk, and with it the module and the firewall, into the slot the update
   was written to.
3. Restart from the Magisk app.
4. Before joining a network, check that the Welcome screen shows no red
   banner: Welcome reads `antumbra.fw.armed` (section 7), and adb is off
   once Welcome is the device owner.

Restarting after step 1 without step 2 starts the phone without the module,
and so without the firewall. The phone then has no saved network and Welcome
keeps Wi-Fi off, but a network joined by hand connects in the clear, and so
would a SIM with mobile data on (Requirements). Until Welcome has an update
flow of its own, the Magisk app must be reachable for step 2: it is, after
Start.

**Major upgrades** (for example 24 to 25) are not offered by the Updater;
they go through `adb sideload` from a computer, in LineageOS Recovery, whose
adb does not depend on Android's USB debugging
(https://wiki.lineageos.org/devices/hotdog/upgrade/). The sideload replaces
the boot image, so Magisk and the firewall are gone until Magisk is
installed again (section 6, with the new build's `boot.img`) in the same
sitting, before any network is used. With Welcome as device owner, Android's
adb is off: move `boot.img` and the patched image with USB file transfer
instead of `adb push` and `adb pull`. The module needs a release made for
the new Android version.

**Module updates** are installed by hand from Antumbra's release (section
7), after checking the SHA-256 and the signature. Magisk never fetches them.

## If something goes wrong

- **The phone does not boot after the module was installed:** while USB
  debugging is on (before section 8, or with the test hook),
  `adb shell magisk --remove-modules` removes every module and restarts
  (no output; the phone restarts at once; Magisk allows it from the adb
  shell without root).
  Otherwise Magisk's Safe Mode (Magisk's FAQ: hold Volume Down from some
  seconds before the boot animation and release it when the animation
  appears) disables every module. **The Safe Mode boot has no firewall**
  (Magisk runs no module and no boot script in it). The modules stay
  disabled for later boots too; those boots are armed by the module's early
  arm script and have no network at all until the module is on again. Use
  Safe Mode only to remove or fix the module, then turn the module back on
  in the Magisk app and restart. Keep the phone off every network meanwhile.
- **Back to stock LineageOS:** two steps, since Welcome stays the device
  owner when the module goes, and without `antumbra.fw.armed` it keeps Wi-Fi
  off and locked: the phone has no Wi-Fi at all, not stock behaviour, until
  Welcome is removed.
  1. Remove the module in the Magisk app and restart; the module's removal
     script puts back the Settings it changed. Saved Wi-Fi networks are not
     restored (there are none on flash), and mobile data stays off for each
     SIM Android knew (switch it on in Settings if wanted).
  2. Remove Welcome. A testOnly build, while the test hook keeps adb on:

     ```sh
     adb shell setprop debug.antumbra.keep_adb 0
     adb shell dpm remove-active-admin org.antumbra.welcome/.AdminReceiver
     adb uninstall org.antumbra.welcome
     ```

     A release build, or a testOnly build without adb: only a factory reset
     (Settings, System, Reset options, *Erase all data*, or LineageOS
     Recovery's *Factory reset*). It also erases the Magisk app and every
     module; Magisk's patched boot image stays until the build's own
     `boot.img` is flashed (`fastboot flash boot boot.img`).
- **A failed flash:** do not relock the bootloader. LineageOS Recovery and
  fastboot can usually repair it; otherwise the MSM Download Tool on Windows.

## Sources

- https://wiki.lineageos.org/devices/hotdog/ and its install, firmware-update,
  update and upgrade pages
- https://download.lineageos.org/api/v2/devices/hotdog/builds
- Magisk v31.0: `docs/install.md`, `docs/guides.md`, `docs/tools.md` and
  `docs/faq.md` in its repository, its changelog, and its source at the
  v31.0 tag (`scripts/util_functions.sh`'s `install_module`,
  `native/src/core/magisk.rs` and `daemon.rs` for `magisk -v`, `-V`,
  `--install-module` and `--remove-modules`, `scripting.cpp`, the app's
  `MagiskInstaller.kt` for the patched file's name)
- fastboot's and adb's output: Android's source,
  https://android.googlesource.com/platform/system/core/+/refs/heads/main/fastboot/
  (`fastboot.cpp`, `fastboot_driver.cpp`, `task.cpp`, `util.cpp`),
  https://android.googlesource.com/platform/system/core/+/refs/heads/main/diagnose_usb/diagnose_usb.cpp
  and https://android.googlesource.com/platform/packages/modules/adb/
  (`client/commandline.cpp`, `client/adb_install.cpp`,
  `client/file_sync_client.cpp`, `client/adb_client.cpp`, `transport.cpp`),
  read 2026-12-09
- `dpm`'s output: Android's
  `services/devicepolicy/java/com/android/server/devicepolicy/DevicePolicyManagerServiceShellCommand.java`
  and `DevicePolicyManagerService.java` (frameworks/base), and
  `BasicShellCommandHandler.java` (frameworks/libs/modules-utils), read
  2026-12-09
- The LineageOS wiki's source, https://github.com/LineageOS/lineage_wiki
  (`_data/devices/hotdog.yml`, `_includes/templates/device_install.md`,
  `recovery_install_fastboot_nexus.md`, `recovery_install_fastboot_generic.md`,
  `device_specific/before_recovery_install_boot_stack.md`, the sideload
  tips), read 2026-12-09; `ro.lineage.version`'s form:
  `vendor/lineage/config/version.mk` (lineage-24.0)
- The unlock refusal and the OxygenOS 11 detour: the archived Debian
  project's research (`../../docs/flashing.md`)
- Antumbra's parts: `../module/README.md`, `../welcome/README.md`,
  `../ci/README.md`, `../ci/leak_analyser.py` (its usage text)
- Tor consensuses: CollecTor,
  https://collector.torproject.org/recent/relay-descriptors/microdescs/consensus-microdesc/
  and https://collector.torproject.org/archive/relay-descriptors/microdescs/
  (both listed on 2026-10-11)
