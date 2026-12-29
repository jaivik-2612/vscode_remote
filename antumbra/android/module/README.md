# The Antumbra module

The Magisk module `antumbra` is the part of Antumbra that runs as root on
the phone (stage 1 of the design: official LineageOS 23.2 plus Magisk). It
starts the firewall before Android, starts tor and the DNS filter as their
own unprivileged users, keeps Wi-Fi's saved networks and the DHCP lease
memory in RAM, sets fail-safe Android settings, keeps the cellular radio
off unless the session chose Phone mode and this phone's Phone-mode gate
allows it (and never switches it off during a call), and switches tor's
network on only after the Welcome screen's Start, the way the person chose
there.
It follows the shared contract (`antumbra/android/docs`); the module ID is
`antumbra`, installed at `/data/adb/modules/antumbra`.

The format is also KernelSU's (same scripts, `customize.sh`, `system/`
folder). It has not been run under KernelSU.

| File | What it is |
|---|---|
| `module.prop` | Magisk's metadata. No `updateJson`: updates are installed by hand (or later by Welcome after a signature check), never fetched by Magisk. |
| `customize.sh` | Install-time checks and set-up. |
| `post-fs-data.sh` | Boot, before zygote: arm the firewall, RAM directories, sysctls. |
| `service.sh` | Boot, late: the filter, tor, the full firewall, Settings, the cell radio, Welcome's Start, and supervision until shutdown. |
| `uninstall.sh` | Puts the Settings back. |
| `lib/antumbra.sh` | Functions shared by the three boot scripts. |
| `lib/torctl.sh` | Talks to tor's control socket, as uid 2950. |
| `lib/settings.conf` | The Settings.Global values and the reason for each. |
| `lib/time-sources.conf` | The HTTPS servers, in pools, whose Date headers set the clock over Tor (MOD2). |
| `lib/emu-install.sh` | Installs the module on the CI emulator as Magisk would. |
| `helper/antumbra-run.c` | Starts a program as another uid with no capabilities. |
| `overlay/` | A static resource overlay that switches keepalive offload off. |
| `META-INF/` | Recovery stub; the Magisk app replaces it. |
| `build-module.sh` | Builds the zip, or installs on a running emulator. |
| `tests/` | Unit tests, an end-to-end sandbox test, its stand-ins, `build-test-tools.sh`, which builds its toybox, mksh and busybox from pinned sources, and `ph3-snapshot.sh`, PH3's measuring kit (not in the zip; below, "PH3's measuring kit"). |

## What runs when

### Installation (`customize.sh`)

Magisk's (or KernelSU's) installer unpacks the zip into the module
directory and sources `customize.sh`, which:

1. maps the CPU to `arm64-v8a` (the phone) or `x86_64` (the emulator) and
   refuses anything else;
2. requires API 36 or 37 (Android 16, or Android 17: LineageOS 24.0);
3. requires the OnePlus 7T Pro (`ro.product.device`, `ro.lineage.device`
   or `ro.product.vendor.device` is `hotdog`) running LineageOS
   (`ro.lineage.version`), or the Android emulator (`ro.boot.qemu=1`,
   `ro.kernel.qemu=1` or `ro.hardware=ranchu`);
4. checks every file against `SHA256SUMS`;
5. keeps `bin/<abi>/*` for this CPU in `bin/` and deletes both ABI folders;
6. sets owner root and modes 0644/0755 (programs 0755), label `system_file`;
7. records the current values of the keys in `lib/settings.conf` in
   `settings.orig` (0600), or carries over the record of the installed
   version on an update and adds the keys that version did not have (an
   earlier version never set them, so their current values are the ones
   from before; from recovery, `null` and Android's default radio list);
   then, while Android runs, stores `enable_cellular_on_boot=0`, so that
   the first start with the module already has the cellular radio off
   (below);
8. writes `/data/adb/post-fs-data.d/antumbra-arm.sh` (root, 0755), which
   only arms the firewall (below);
9. warns when other modules or `post-fs-data.d` scripts share Magisk's
   post-fs-data window.

Every script sets `umask 022` before it creates anything, whatever umask
it was started with (adb's root shell, which starts them on the CI
emulator, has 0).

Checks 2 and 3 can be overridden with `ANTUMBRA_FORCE=1` in the installer's
environment (for example `ANTUMBRA_FORCE=1 magisk --install-module zip`
from a root shell) or by creating `/data/adb/antumbra-force` as root. The
boot order and the firewall have not been checked on other devices.

**Installing the module forgets every saved Wi-Fi network** at the next
start (see below).

### Boot, early arming (`post-fs-data.d/antumbra-arm.sh`, blocking)

Magisk v31.0 runs the scripts in `/data/adb/post-fs-data.d` first, then
each module's `post-fs-data.sh`, in directory order, all within one
40-second budget. The early script runs `antumbra-fw arm` (with its lock in
`/dev/antumbra-fw`) before any module, so a slow module or script cannot
delay the arming, and it also runs when the module carries a `disable`
flag (Magisk app, switch off): such a boot is armed and stays without
network, because nothing loads the full rule set. It does nothing when the
module is being removed in this boot (`remove` flag) or is gone. Magisk
Safe Mode runs neither it nor the module (gaps).

### Boot, post-fs-data (`post-fs-data.sh`, blocking)

Magisk runs this at init's `post-fs-data` trigger and holds the boot until
it ends (at most 40 s, shared with the scripts before it). `/data` is mounted and decrypted; init's own
`post-fs-data` block has already run (it creates
`/data/misc/apexdata/<apex>` in `perform_apex_config`); netd, zygote and
everything that uses the network start after it. It takes well under a
second (measured in the sandbox test).

1. **`antumbra-fw arm`**, the first command (again, after the early
   script). Only loopback traffic moves, IPv4 and IPv6, for every uid. The
   firewall's lock goes in `/dev/antumbra-fw` (RAM), because the runtime
   tmpfs does not exist yet.
2. **The runtime directory**: a new tmpfs (128 MB limit, `nosuid,nodev,
   noexec`) over `/data/adb/antumbra`, laid out as in the table below.
   `/data/adb` gets mode 0711 (Magisk sets 0700 at every boot), so that
   uids 2950 and 2951 can pass through it; SELinux keeps apps out anyway.
3. **Wi-Fi's shared configuration store**
   `/data/misc/apexdata/com.android.wifi` (`WifiConfigStore`: saved
   networks, which are shared by default, their MAC settings, Wi-Fi's own
   settings; the Wi-Fi APEX's device-protected directory,
   `getWifiSharedDirectory()` in Android 16): whatever is on flash is
   deleted, then a tmpfs is mounted over it with the directory's owner,
   mode and SELinux label (`apex_system_server_data_file` on LineageOS
   23.2). New files inherit that label; SELinux allows any file type on a
   tmpfs (`allow file_type tmpfs:filesystem associate`). Saved shared
   networks therefore never reach flash, and a boot without the module has
   none to join. Wi-Fi's per-user store is credential-encrypted
   (`getWifiUserDirectory()`: `/data/misc_ce/<user>/apexdata/com.android.wifi`),
   still locked at this point, and not covered (gaps); Wi-Fi keeps nothing
   in `/data/misc_de`.
4. **NetworkStack's IpMemoryStore**: `IpMemoryStoreV2.db` (earlier
   `IpMemoryStore.db`) in
   `/data/user_de/0/com.android.networkstack/databases` (NetworkStack is
   direct-boot aware and keeps its data in device-encrypted storage;
   Android 16 source). The database is deleted and the directory put on a
   tmpfs, with its owner (1073) and label. Without it, Android asks the
   router for the previous session's IP address (DHCP INIT-REBOOT) and
   links a new MAC address to the old one. The Google and in-process
   package names are covered too.
5. **sysctls**: `accept_ra=0` and `disable_ipv6=1` for `all`, `default`
   and every interface but `lo` (Android uses `::1`). Qualcomm's crash-dump
   mode off: `download_mode=0` in `/sys/module/msm_poweroff/parameters`
   (the hotdog kernel has `CONFIG_QCOM_DLOAD_MODE=y`).
6. **Wi-Fi calling and video calling off** (MOD7; `ims_off` in
   `lib/antumbra.sh`): `persist.dbg.wfc_avail_ovr` and
   `persist.dbg.vt_avail_ovr` to 0, and their per-slot forms (`...0`,
   `...1`) where they have a value, in memory only (`resetprop -n`, never
   `-p`), before zygote and so before the phone process starts. The values
   found are recorded first in `state/module/ims-off.orig` (kept if it
   exists: the first of the boot) for `uninstall.sh`.
   `persist.dbg.volte_avail_ovr`, which VoLTE on this phone depends on, is
   never touched. See "Wi-Fi calling and video calling off" below.

Problems are written to `state/module/problem` and shown in `status.json`.

### Boot, late (`service.sh`, runs until shutdown)

Magisk starts it without waiting, while Android finishes booting.
Schedules use the time since boot (`/proc/uptime`), never the clock, which
the person may set by hand for tor and the module sets over Tor (MOD2).

0. **The firewall's state** from `antumbra-fw status`: `armed` after
   post-fs-data, or `open` if arming failed there (then step 3 tries
   again, and switches the radios off if that fails too: step 3).
1. **The DNS filter** as uid/gid 2951, first, so that it holds
   `127.0.0.1:5335` before an app can bind that port. (It was 5353 until
   the emulator showed Android's mDNS holding `0.0.0.0:5353` at boot.)
2. **tor** as uid/gid 2950 with `etc/torrc` (rendered from
   `tor/torrc.in`), `DisableNetwork 1`.
3. **`antumbra-fw apply`**, then `antumbra-fw status`, then the port check
   (below): only if the status is live, its hash equals the one `apply`
   printed and no other uid holds a service port does the module run
   `resetprop -n antumbra.fw.armed <first 16 hex digits>`. On failure the
   firewall is back in the armed state and the property is removed. If
   even that leaves it `open` (not even the arm set loads), Wi-Fi and
   mobile data go off as soon as the framework answers (`cmd wifi
   set-wifi-enabled disabled`, mobile data off as below), and the cellular
   radio (airplane mode) and Bluetooth (`cmd bluetooth_manager disable`)
   as soon as no call holds them (below, "The cell radio: off from
   power-on", holds); `status.json` says so, never why it waits.
4. **`run/status.json`** (below).
5. **IPv6 guard**: NetworkStack switches IPv6 back on for every network it
   brings up. A background loop switches it off again on every interface
   whenever `ip monitor` reports a link or address change, and every 10
   seconds in any case (with PH3's IMS switch on, not on the interfaces of
   IMS and EIMS networks without INTERNET; below, "PH3's IMS switch"). **Wi-Fi calling and video calling** (MOD7): their
   two force-on properties read in the loop's first turn and every 30
   seconds, and set to 0 again, in memory only and without a record, if
   something wrote another value after post-fs-data (stored values are
   already loaded when `post-fs-data.sh` runs); such a write waits while
   the cell radio's watch holds its steps (a call, callback mode, the 5
   minutes after a call, a state it cannot read), so that IMS is not
   reconfigured during or right after a call. The hold and the write are
   each logged the first time of the boot.
6. Once boot has completed and the settings provider answers: **the
   Settings.Global values in `lib/settings.conf`** (among them
   `enable_cellular_on_boot=0` and `mobile_data_always_on=0`), **mobile
   data off** for every SIM Android knows (below), and
   `cmd wifi set-scan-always-available disabled`. Welcome's Show my position
   (WEL10) refuses unless `assisted_gps_enabled` reads 0 and Wi-Fi scanning
   for location is off, and never writes either: these lines are what lets
   it run. Then, at every turn of
   the loop, **the cell radio's watch** (below, "The cell radio: off from
   power-on"): airplane mode's radio list is narrowed to the cell radio
   once airplane mode has read off for 30 seconds; whenever something else
   switched the radio on (the person with airplane mode, an emergency call
   or text), it is switched off again with airplane mode, unless a call,
   emergency callback mode, the 5 minutes after either, or a state it
   cannot read holds it. Mobile data off is written again after every
   switch-on and whenever a SIM's state changes; `enable_cellular_on_boot`
   is kept at 1 while a hold lasts (so that a restart of the phone process
   does not switch the radio off then) and written 0 again when it ends,
   just before the switch-off. After each look the module tells Welcome,
   and Welcome alone, what the calls of the last 5 minutes were (below,
   "The module's word to Welcome: the last calls"; outside Phone mode
   every call reads `unknown`). At every turn it also reads this phone's
   Phone-mode gate (below, "The Phone-mode gate") and, when the gate, what
   it carries out or the radio changed, and every 5 minutes, tells
   Welcome (below, "The module's word to Welcome: the cell radio"). And
   the apps with carrier privileges, from the telephony registry's dump
   every 5 minutes and soon after the SIM or the installed apps change,
   go to Welcome when they change (below, "The module's word to Welcome:
   the apps with carrier privileges"; MOD10). A turn that looked, read
   that list or told Welcome checks the ports again at once (step 8).
7. **Welcome's Start**: every 2 seconds for the first 3 minutes after the
   framework answers, then every 5,
   `content query --user 0 --uri content://org.antumbra.welcome.state/session
   --projection started:tor_mode:mac:session_id:cell`. A Welcome from
   before WEL8 answers `java.lang.IllegalArgumentException: Unknown column:
   cell` on standard error (and nothing on standard output): while Welcome
   is the device owner, that Welcome process's row is read without the
   column, logged once, its sessions keep the cell radio off, and the gate
   told to Welcome is `off` meanwhile. Before Start, a row with another
   `session_id` (a new Welcome process, an updated Welcome perhaps) is
   asked again with the column. Any other answer
   without a row (Welcome not up yet, a Java start that failed) is still
   waiting, so a passing failure never makes a Phone session keep the radio
   off. The first row with
   `started=1` and valid values counts only while Welcome is the device
   owner (`cmd device_policy list-owners` shows
   `admin=org.antumbra.welcome/…,DeviceOwner` for user 0; below). It is
   kept for the rest of the boot (if Welcome's process dies it starts a
   new, unstarted session, which is ignored), in the root-only
   `state/module/session`. For `tor_mode=bridges`, a second query
   (`--projection session_id:bridges`) reads the bridge lines; the session
   ID in front shows they belong to the same session. Then:
   - `offline`: tor's network stays off;
   - `direct`: `SETCONF DisableNetwork=0`;
   - `bridges`: the lines are checked (the same rules as Welcome's
     `Bridges.kt`) and sent in one `SETCONF UseBridges=1 Bridge="…" …
     DisableNetwork=0`, which tor applies whole or not at all. Lines with
     a pluggable transport also set `ClientTransportPlugin` to
     `bin/lyrebird`; without lyrebird in the module they are refused.
   - `mac=keep`: `non_persistent_mac_randomization_force_enabled=0` (the
     boot default is 1: a new MAC address for every connection);
   - the cell radio: `session_cell` in `service.sh` reads the row's `cell`
     (WEL8): `off`, `phone` (calls and texts) or `data` (mobile data
     through Tor, which comes with calls and texts); anything else, and
     `data` with `offline`, is an invalid row (still waiting). The gate in
     force at Start is kept with it (`state/module/session` gets `cell=`
     and `gate=`), and the module carries out the lowest of the choice, the
     gate at Start and the gate now (below). With `phone` or `data` carried
     out, the radio is switched on at Start and never before (decision
     D12): mobile data off for every SIM first, then Android's
     airplane-mode path (`enable` and `disable`, or only `disable` when
     airplane mode is on). With `data`, mobile data then comes on for the
     default data SIM (`cmd phone data enable`) once the radio reads on and
     the firewall is live. In every other session mobile data is switched
     off again whenever a look finds it stored on.

   The network is switched on only while the firewall is live and no
   other uid holds a service port; otherwise it is tried again at every
   turn of the loop. A refused `SETCONF` (55x) fails the session's network
   for good, except `553 … Failed to bind one of the listener ports`,
   which is tried again once the port is free.
8. **Supervision**, every 2 seconds while something changes, else every 5:
   - **who holds the service ports**, at every turn, and again right after
     a turn's look at the cell radio and the word to Welcome (below): while
     another uid does, the
     property is removed and the firewall goes back to armed, and the full
     rule set is loaded again as soon as the port is free;
   - the filter and tor are restarted if they stop (pause doubling from 2
     to 64 s), and a restarted tor gets the session's choice again;
   - the firewall is checked every 30 seconds with `status`, and if it is
     not live the property is removed at once and `apply` runs again;
   - tor's bootstrap progress is asked while it connects;
   - **the look** (UI2): every 5 seconds the user in the foreground
     (`cmd activity get-current-user`), and Antumbra's Material You
     palette written once for a user not yet handled in this boot (see
     "The look: Antumbra's palette in every session" below); a turn that
     asked the settings provider checks the ports again too;
   - **LineageOS's lock-screen switches** (UI5 part 4): on LineageOS,
     USB data off while locked (`trust_restrict_usb` 1) once per boot and
     the scrambled PIN pad (`lockscreen_scramble_pin_layout` 1) once per
     user in the foreground; on any other Android (the CI's emulator)
     nothing is asked and one line is logged;
   - **the auto reboot** (UI5 part 4): every 10 seconds the lock state
     (`dumpsys trust`), and a restart (`svc power reboot`) once the phone
     has stayed locked for 18 hours, never during a call, callback mode
     or the 5 minutes after a call (see "LineageOS's lock-screen switches
     and the auto reboot" below);
   - **time over Tor** (MOD2): once per tor process, when it is at 100%
     with its network on over the live firewall, the Date headers of one
     server per pool of `lib/time-sources.conf`, fetched through Tor in
     the background as uid 2952, and the clock set through AlarmManager
     only when the pools agree, never during a call, callback mode or the
     5 minutes after a call (see "Time over Tor" below); a turn that asked
     tor or Android checks the ports again;
   - `status.json` is rewritten when something changed, and at least once
     a minute;
   - when Android begins to shut down (`sys.shutdown.requested`, which
     ShutdownThread sets first), the fail-safe Settings are put back and
     mobile data is switched off again, so that a start without the module
     does not inherit a session's MAC "keep" or mobile data (best effort:
     a crash or a forced power-off skips it). If airplane mode is on (the
     module's run-time switch-off), `cell_on=1` and `airplane_mode_on=0`
     are written directly, without the airplane-mode broadcast, unless a
     call holds it: nothing switches now, and the next start has the radio
     off (`enable_cellular_on_boot=0`) and Wi-Fi under Welcome's control.
     The cell radio's watch stops there.

   A call to tor's control socket is bounded (5 s of silence, 10 s in
   all), and nothing in the loop waits for tor, so a hung tor cannot hold
   up the port and firewall checks.

### Removal (`uninstall.sh`)

Magisk runs it early in the boot after the module was marked for removal
(the module's other scripts do not run in that boot, and system_server
does not exist yet), or at once when Magisk itself is uninstalled. It
copies `settings.orig` to `/data/adb/antumbra-restore.conf` and writes the
one-time script `/data/adb/service.d/antumbra-restore.sh`, which waits
for boot to complete, puts each value back (`null` = delete the key), and
deletes itself and its data. While Android runs, the module's `service.sh`
is stopped first (its cell radio watch would write the radio's values
again; it checks that the recorded process ID is that script), and the
script is run at once; tor, the filter and the firewall stay until the
restart. It also deletes the early arm script, the Phone-mode gate
(`/data/adb/antumbra-cell`) and the auto reboot's hours
(`/data/adb/antumbra-reboot`). LineageOS's scrambled PIN pad and USB
restriction, which the module set at each boot, stay as they are: they
are LineageOS's own switches, in Settings. Wi-Fi calling's and video calling's
properties (MOD7) were never stored: during a boot nothing is needed (the
module's `post-fs-data.sh` does not run in that boot, so they are
LineageOS's own), and while Android runs the values `post-fs-data.sh`
found at this boot's start are put back once `service.sh` is stopped
(`ims_off_restore`: only the wfc and vt names, values of digits or none;
none removes the property). Saved Wi-Fi networks are not
restored: there are none on flash. Mobile data stays off for each SIM
Android knew (the per-SIM values are not recorded); switch it on in
Settings. `enable_cellular_on_boot`, `mobile_data_always_on` and
`airplane_mode_radios` are put back like the other keys (without a record:
deleted, and Android's default list `cell,bluetooth,uwb,wifi,wimax`), so
the cellular radio comes back at the next start, or when airplane mode is
switched on and off. Airplane mode itself is not touched.

## Files on the phone

Everything under `/data/adb/antumbra` is on a tmpfs: it disappears at
power-off.

| Path | Owner, mode | Content |
|---|---|---|
| `/data/adb/antumbra` | root, 0711 | tmpfs |
| `run/` | 2950:2950, 0751 | tor's control socket and cookie; `status.json` (0644) |
| `state/` | root, 0711 | `fw-exempt.conf`, `fw-relays.conf` (not written in v0) |
| `state/tor/` | 2950:2950, 0700 | tor's DataDirectory |
| `state/module/` | root, 0700 | process IDs, the time check's output while it runs (`timecheck.out`, `timecheck.done`), the session (`session`, 0600: session ID, tor mode, MAC, cell radio chosen, the Phone-mode gate at Start) and its bridges, the firewall's lock and hash (`fw/`) |
| `lists/` | root, 0755 | updated block list and DoH list (none in v0: the module's copies in `MODDIR/lists` are used) |
| `log/` | root, 0755 | `module.log`, `firewall.log`, `dnsfilter.log`, `timecheck.log` (the time check's errors, no host names), `tor.stderr`, `tor.log` (2950, 0600) |

Logs never contain bridge lines or addresses.

Outside the tmpfs, on flash: `/data/adb/antumbra-cell` (root, 0600), the
Phone-mode gate (below, "The Phone-mode gate"), written only by the
install's PH3 step (or CI as root on the emulator), never by the module,
and deleted by `uninstall.sh`; as installed it does not exist. And
`/data/adb/antumbra-reboot` (root, 0600), the auto reboot's hours, written
by hand if at all (below), deleted by `uninstall.sh`.

### status.json

Written for display: the filter serves it under `"module"` on
`http://127.0.0.1:5380/status`, and Welcome shows `firewall.state`,
`firewall.hash`, `tor.bootstrap`, `tor.summary`, `tor.network` and
`tor.error`. Every app can read that page, so the file holds nothing more:
no session ID and no tor mode (whether the session uses bridges would tell
an app that the person is on a censored network), and nothing about calls,
callback mode or IMS registration (the module's word on the last calls
goes to Welcome alone, below). `tor.error` can still say that bridges were
refused.

```json
{"schema":1,
 "module":{"version":"0.1.0","updated":"2026-10-11T07:51:51Z","problem":null},
 "firewall":{"state":"live","hash":"9a4d326ea2eee9bf"},
 "tor":{"running":true,"network":"enabled","bootstrap":5,
        "summary":"Connecting to a relay","error":null},
 "dnsfilter":{"running":true},
 "welcome":{"started":true}}
```

`firewall.state` is `armed` (before the first apply), `live`, `failed`
(the full rule set is not live; the arm set is in place, so nothing
leaves) or `open` (not even the arm set could be loaded; Wi-Fi and mobile
data are switched off, then the cellular radio and Bluetooth; while a
hold keeps those two on, the problem says "cellular radio and Bluetooth
off shortly", never why); `tor.network` is `enabled` or `disabled`;
`tor.error` says why the session's network could not be switched on;
`module.problem` joins the boot's problems with the current ones, for
example `service port taken: 9040/tcp held by uid 10187` or
`org.antumbra.welcome is not the device owner: Start is not trusted`.
tor's uid can rewrite this file, so nothing may base a decision on it: the
firewall's word is the property `antumbra.fw.armed`, which only root can
set.

## Trust and privileges

- **tor owns `run/`.** tor refuses a control socket in a directory it does
  not own. A root process must therefore never open, write or follow a
  path in `run/`: tor could have replaced it with a symbolic link to any
  file. The module reads the control cookie, talks to the socket and
  writes `status.json` through processes running as uid 2950 itself.
- **The firewall's own files** (its lock and the recorded hash, in a
  root-only directory under `$ANTUMBRA_DIR`, never in `run/`) are kept
  under `state/module/fw`, by calling `antumbra-fw` with
  `ANTUMBRA_DIR=/data/adb/antumbra/state/module/fw` and the three input
  files named explicitly (`ANTUMBRA_FW_EXEMPT`, `ANTUMBRA_FW_RELAYS`,
  `ANTUMBRA_FW_DOH`). Run by hand,
  `ANTUMBRA_DIR=/data/adb/antumbra/state/module/fw antumbra-fw status`
  shows the live state.
- **tor and the filter** run with every capability gone (permitted,
  effective, inheritable, ambient and the bounding set), locked
  securebits, `no_new_privs`, no file descriptors but 0-2, a clean
  environment, their own session, and supplementary group 3003 (`inet`,
  which kernels with Android's old "paranoid network" check require). The
  filter refuses to run otherwise.
- **SELinux**: both run in Magisk's `magisk` domain, which Magisk
  describes as effectively permissive. See the gaps below.
- **The service ports.** Only tor may hold `127.0.0.1:9040` (TCP) and
  `:9053` (UDP, and TCP), only the filter `:5335` (UDP and TCP) and
  `:5380` (TCP). See "Who holds the service ports" below.
- **Welcome's provider** is trusted only while Welcome is the device
  owner (below), and the module gives it the word on the last calls only
  then. Welcome takes that word from uid 0 alone: no app, and not the
  shell, can give it one (below, "The module's word to Welcome").

## Decisions

### Starting programs as uid 2950 and 2951: `antumbra-run`

The options were Magisk's busybox `setuidgid`, toybox `setpriv`, Magisk's
`su`, or a small helper. Android 16's toybox (0.8.12, AOSP
`android16-release`) has no `setpriv` or `setuidgid`; busybox's
`setuidgid` exists only under Magisk and does not empty the bounding set
or set `no_new_privs`; Magisk's `su` exists only under Magisk and since
v30.7 keeps every capability unless `--drop-cap` is given. None works on
the CI emulator, which has no Magisk. `helper/antumbra-run.c` (about 370
lines of C, built with the NDK for API 34) does the same thing everywhere,
checks the result before it runs the program, and is tested on the host
(see Tests).

### Talking to tor: POSIX sh with toybox `nc -U`

Android 16's toybox netcat connects to Unix sockets (`-U`; checked in AOSP
`external/toybox` at `android16-release`). After the end of its input it
half-closes the connection and reads until tor closes it. `-q 5` bounds
that wait: the help text says "quit SECONDS after EOF on stdin", and
`pollinate()` in toybox's `lib/net.c` makes it the poll timeout once stdin
has ended, so nc gives up after 5 seconds in which tor sent nothing.
`timeout 10` bounds the whole call. `lib/torctl.sh` sends
`AUTHENTICATE <cookie hex>`, the commands, and `QUIT`; if authentication
fails, tor answers 515 and closes, so no command runs. No Go helper was
needed.

### Who holds the service ports

The firewall redirects every app's TCP to `127.0.0.1:9040` and every DNS
query to `127.0.0.1:5335`. tor holds no TransPort or DNSPort while its
network is off (before Start, in an offline session, while it restarts),
and the filter's ports are free while it restarts: then any app could bind
them. The firewall drops the answers of a socket that is not the owner's
(its `ANTUMBRA_SQUAT` chain), so no handshake completes, but it cannot keep
a squatter from receiving SYNs and UDP queries, with the names in them;
and a squatter on 9040 or 9053 makes tor's `DisableNetwork=0` fail (553).

So `listeners_ok()` reads `/proc/net/{tcp,tcp6,udp,udp6}`: sockets bound
to `127.0.0.1`, `0.0.0.0`, `::` or `::ffff:127.0.0.1` (the ones that receive
what is sent to 127.0.0.1); TCP listeners on 9040 and 9053 must be uid
2950's and on 5335 and 5380 uid 2951's; UDP sockets in any state on 9053
must be 2950's and on 5335 2951's. No listener at all is fine. If
`/proc/net/tcp` cannot be read, that counts as a failure. It runs before
the full rule set is published (in `fw_publish`, before `apply` and after
`status`), at every turn of the loop, and before tor's network is
switched on. While another uid holds a port, the property is removed, the
firewall goes back to armed (no redirect at all, so the squatter is sent
nothing and nothing leaves), tor's network stays off, and `module.problem`
names the port and the uid; once the port is free, the full rule set is
loaded again at once. What remains: between a squatter's bind and the next
turn (at most about 5 s) it can receive UDP queries to 5335 (names, no
answers) and TCP SYNs.

The complete fix, tor holding 9040 and 9053 from boot (`DisableNetwork 0`
with the firewall keeping uid 2950 from the Internet until Start), changes
the contract of tor and the firewall and was not taken in v0.

### Welcome's provider: only from the device owner

Any app could declare the authority `org.antumbra.welcome.state` while
Welcome is not installed (between installing the module and Welcome, or if
Welcome were ever removed) and answer `started=1` with `tor_mode=direct`
or bridges of its choosing. The module therefore acts on a started row
only while `org.antumbra.welcome` is the device owner of user 0 (`cmd
device_policy list-owners`). A device owner cannot be uninstalled, an
authority belongs to one package only, and the device owner is set by the
person over adb at installation; no app can make itself one afterwards.
So while Welcome is the device owner, the authority is Welcome's.
Pinning Welcome's signing certificate as well was not done: a shell cannot
compute an installed APK's certificate digest (`dumpsys package` prints
only a hash code), and Welcome has no release key yet.

### Mobile data off: stored per SIM

A SIM connects whatever Wi-Fi's store holds, and LineageOS starts with
mobile data on. Android 16 keeps the choice per subscription in
Settings.Global (`mobile_data<subId>` in dual-SIM mode, which the hotdog's
two slots use; `mobile_data` with one slot; `GlobalSettingsHelper` and
`DataSettingsManager` in `frameworks/opt/telephony`, `android16-release`)
and reads it when the SIM comes up, also in a boot without the module. At
every boot the module sets `mobile_data=0` (`settings.conf`) and
`mobile_data<subId>=0` for every subscription it finds (the
keys already in Settings.Global and the IDs in
`content://telephony/siminfo`), and runs `cmd phone data disable` for the
default data SIM now; again at shutdown, after every switch-on of the cell
radio, whenever a SIM's state changes (`gsm.sim.state`), and before the
module itself switches the radio on (Phone mode). Mobile data is a
choice made at Start (Welcome's Internet: mobile data through Tor, where
the gate allows it; WEL8): in such a session the module switches it on
for the default data SIM over the live firewall, and again after each of
its own off writes; in every other session a look that does not read the
radio off and finds `mobile_data` or a `mobile_data<subId>` stored 1 (the
person in Settings, an app allowed to, a new SIM's default) switches it
off again (`settings list global`, native: no Java start).
On the emulator too (until the cell radio work it was left alone there):
CI switches its simulated mobile data off itself, and a start without the
module must find it stored off. A SIM Android has never seen has no
stored value and starts with mobile data on (`ro.com.android.mobiledata`,
default true): gaps.

### The cell radio: off from power-on

The cellular radio stays off unless the session chose Phone mode at
Start (WEL8: calls and texts, or mobile data, which comes with them) and
this phone's gate allows it (below, "The Phone-mode gate"; no phone as
installed), and in Phone mode it comes on at Start only (decision D12). Android 16 sources read for
this (`android16-release`, and the same places on `android16-qpr2-release`,
which LineageOS 23.2 is): `ServiceStateTracker`, `PhoneGlobals`,
`RadioOnHelper`, `TelephonyConnectionService`, `EmergencyStateTracker`,
`ConnectivityService`, Wi-Fi's `WifiSettingsStore` and `ActiveModeWarden`,
Bluetooth's `RadioModeListener`, `TelephonyRegistry`, Telecom's
`CallsManager` and `Analytics`.

**Off from power-on: three stored values.** The phone process reads
`enable_cellular_on_boot` once, when it starts, and with 0 keeps the radio
off ("off by the user"); with airplane mode stored off and `cell_on=1`,
`PhoneGlobals` does nothing at its start either (with `cell_on=2` it would
switch the radio on). `settings.conf` sets the first at every boot and
shutdown, `customize.sh` at installation, and the watch again after every
switch-on (Android's airplane-mode path sets it back to 1) once no hold
lasts (below). This holds on a start without the module too.

**Why airplane mode is never left on across a restart.** Wi-Fi copies
airplane mode once, when it starts (`WifiSettingsStore`), and updates that
copy only on an airplane-mode change while the list of airplane-mode
radios names Wi-Fi. While the copy says "on", Android lets only privileged
callers switch Wi-Fi, and a device owner is not one: Welcome could not
switch Wi-Fi on at Start, or off, for the whole boot. So the module stores
airplane mode off at shutdown (above), and narrows the list only once
airplane mode has read off for 30 seconds (Wi-Fi must have handled the
last airplane-off first; otherwise its copy would stay "on").

**Off at run time: airplane mode, for the cell radio only.** With
`airplane_mode_radios=cell`, `cmd connectivity airplane-mode enable`
switches the cell radio off and leaves Wi-Fi and Bluetooth as they are.
It is Android's own path, and the only one used, because Android's
emergency-call path undoes it by itself: `RadioOnHelper` switches the
radio on and airplane mode off, `ServiceStateTracker` clears every reason
the radio was off for (so `enable_cellular_on_boot=0` cannot block it
either), and `PhoneGlobals` switches airplane mode back off if it is
switched on during an emergency call.

| Way to switch the cell radio | Verdict |
|---|---|
| Airplane mode with the list narrowed to `cell` | used at run time; undone by the emergency path |
| `enable_cellular_on_boot=0` with airplane mode off and `cell_on=1` | used for "off from power-on"; undone by the emergency path |
| `cmd phone` | has no radio-power command in Android 16 |
| `service call phone <n>` | never: transaction numbers change between releases, and a wrong one calls another method |
| Switching a modem or a SIM slot off, SIM power, the multi-SIM setting, stopping the RIL or the phone process, modem restarts, `remoteproc` or `sysfs`, thermal mitigation, carrier-config overrides, `DISALLOW_AIRPLANE_MODE` | never: the emergency dialer cannot undo them, or they could hide a call |

**Holds.** No airplane step and no radio-off step (the run-time
switch-off, Phone mode's whole switch-on, `enable` and `disable` alike,
the fail-safe's cell radio and Bluetooth, the shutdown reset) while:

- Telecom lists a call in any state (`dumpsys telecom`, `mCalls`: ringing,
  dialing, connecting, active, on hold, disconnecting; VoIP calls too), or
  the telephony registry shows a phone that is not idle (`dumpsys
  telephony.registry`: `mCallState`, and the precise ringing, foreground
  and background states);
- emergency callback mode, for calls or texts, is on (the property
  `ril.cdma.inecmmode`, which both of Android 16's paths set, or the
  registry's callback-mode durations);
- less than 5 minutes have passed since a look that saw either, since the
  look that saw it end, since Telecom's call counter moved (`TC@<n>` in
  its Analytics: a call that began and ended between two looks), or since
  the radio came on or airplane mode went off without the module doing it
  (an emergency text switches the radio on and starts no call);
- any of it cannot be read (a missing service, a timeout, a layout the
  parsers do not know, `/proc/uptime` unreadable): a hold as if in a
  call, and 5 more minutes once it can be read again.

Wi-Fi off and mobile data off never wait. While a hold lasts and the
radio is not off, the watch keeps `enable_cellular_on_boot=1`: the phone
process reads it whenever it starts, and if it restarted then (a crash,
or a restart of system_server), 0 would switch the radio off during a
call, callback mode or the 5 minutes after, and no callback could reach
the phone. It writes 0 again once the hold ends, just before the
switch-off.

The watch looks (two dumps, each bounded at 3 s by `dumpsys -t` and at 4 s
in all, so a look takes at most 8 s) every 10 seconds while the radio is
on or a hold lasts, every 60 otherwise, 30 seconds after a look that could
not read the state, and at once when airplane mode, the callback-mode
property or a SIM's state changes, or when something else sets
`enable_cellular_on_boot` (a switch-on). A step that nothing holds is
taken only on a look from the same turn of the loop, never on one from an
earlier turn, and is tried at most once in 10 seconds. After its own
airplane step the watch takes the airplane mode it asked for as read, so
that airplane mode switched off again before its next turn (the
emergency path, the person) still counts as switched off by something
else. The dumps go through pipes only: the registry prints the incoming
number. The module's log names the hold (`held: call`, `callback`,
`recent`, `unknown`); `status.json` never does.

**Phone mode** (`cell_effective` = `phone` or `data`: the session's
choice, from `session_cell`, as far as the gate allows): before Start
the radio is off whatever the choice; at Start, mobile data off for every
SIM, then the switch-on above; afterwards airplane mode switched on by the
person is left alone, and if the phone process restarts outside a hold
(it then reads `enable_cellular_on_boot=0` and the radio goes off) the
module switches it on again, with the same holds (during a hold it reads
1 and the radio stays on). With mobile data off, Android still allows
the IMS and emergency bearers and SUPL during an emergency call or
callback mode (`DataNetworkController`); whether the carrier's IMS
registers so is PH3's. A mobile-data session (`data`) adds one step
(`cell_data_step`): once the switch-on is done, the last look read the
radio on, the firewall is live and the fail-safe holds no radio,
`cmd phone data enable` for the default data SIM, logged once ("mobile
data on"); after each of the module's own mobile-data-off writes (a radio
switch-on, a SIM's change) it comes on again. It is not a radio-off step:
no hold applies and it never waits for one. The person switching mobile
data off in Settings is respected until the module's next own write. A
gate lowered from `data` to `phone` during the session switches mobile
data off at once and keeps the radio on; lowered to `off`, the radio goes
off after the holds. Either way the lower gate holds until the next start,
even if the file says more again.

### The Phone-mode gate (WEL8)

PH3 is the gate for Phone mode on the phone ("Phone mode is enabled only
for A, or for B after FW6 passes"), and the SIM's mobile data through Tor
(FW9, CI12) waits for PH3. So the module carries out a session's Phone
choice only as far as a per-phone gate allows: the root-only file
`/data/adb/antumbra-cell`, a regular file (not a link) of root's that
neither group nor others may write, whose first line is exactly `phone`
or `data`. Anything else, or no file, is `off`; `/data/adb` is root's
alone, so no app can write it (the precedent is `/data/adb/antumbra-force`).

- **As installed, on every phone: no file, `off`.** Every session keeps
  the radio and mobile data off whatever Welcome's row says, and Welcome
  shows calls and texts and mobile data as "Not available yet", with the
  reason. Nothing in the module or Welcome writes the file.
- **The install's PH3 step** writes `phone` by hand (`install.md`), keeps
  it only for outcome A, or B once FW6 passes, and deletes it for C.
- **`data` counts on the emulator only** until FW9 and CI12 have passed:
  on a phone (`is_emulator` false) the module reads a `data` file as
  `phone` while `CELL_DATA_ON_PHONE` is 0, and a later queue item sets
  it to 1. Until then no phone switches mobile data on for a session,
  whatever the file says.
- **CI's emulator** writes the same file as root (`off`, `phone`, `data`
  in turn; `ci/emulator-antumbra.sh`), exactly as the install would; the
  e2e sandbox writes it in its own `/data/adb`. There is no build flag,
  property or test hook: the zip CI tests is the zip a release ships, and
  a release does exactly this (no file: off; `phone`: calls and texts;
  `data`: calls and texts on a phone, mobile data too on the emulator).
- It is read at every turn (a `stat` and a `read`, no Java start), and a
  change is logged once ("cell: Phone-mode gate now phone"). The gate in
  force at Start is kept for the session, and after Start it can only go
  down: a gate lowered during a session takes effect at once (the radio off
  with every hold above) and holds for the rest of the session (logged
  once); a gate raised during a session changes nothing until the next
  start, so the radio never comes on in the middle of a session started
  with it refused, or after the gate was taken away.
- It survives module updates (the PH3 outcome belongs to the phone and
  its SIM, not to a release); `uninstall.sh` deletes it.
- **Rejected:** a `settings.conf` line (those are Settings.Global values,
  readable by every app and restored by `uninstall.sh`); a property
  (every app reads them, and the shell can set `debug.` ones); a Welcome
  debug flag (a release Welcome would differ from the tested one, and
  Welcome cannot hold the radio anyway); a file in the module's directory
  (replaced at every update).

Emergency calls get nothing new in any session: no call or SMS
restriction (`DISALLOW_OUTGOING_CALLS` and `DISALLOW_SMS` are never set),
and no radio step but MOD6's airplane mode with its holds, which the
emergency path undoes. Wi-Fi calling and video calling are off for the
whole phone (MOD7, below); outside Phone mode every call still reads
`unknown` (MOD11's gap below stays true).

### The module's word to Welcome: the cell radio (WEL8)

So that Welcome offers only what the module will carry out, and can say
whether the cellular radio is on (Welcome may not ask for the radio's
power: that needs a privileged permission), root tells Welcome's provider,
while Welcome is the device owner:

```sh
content call --user 0 --uri content://org.antumbra.welcome.state --method module_cell \
    --extra v:i:1 --extra gate:s:phone --extra cell:s:none --extra radio:s:off --extra at:l:1234
# Result: Bundle[{v=1}]
```

`gate` is the gate now (`off`, `phone`, `data`; `off` while the module
reads an older Welcome's row without the `cell` column), `cell` what the module
carries out (`none` before it read a Start, then `off`, `phone` or
`data`), `radio` the registry's `mRadioPowerState` at the last look (`on`,
`off`, `wait` for unavailable, `unknown`) and `at` that look's time since
boot (0 before the first look). Exactly these five, with these types:
anything else is malformed, and Welcome then forgets the word it held
(the safe side: no Phone choices, the radio "Not known"). Told when the
gate, the cell or the radio changed (the first turn included), when
Welcome's process started again before Start (a new `session_id`), and
every 5 minutes, so that Welcome can tell a live reading from an old one
(it trusts a word for 10 minutes). While Welcome does not take it, it is
tried again after 30 s, then after twice as long each time, up to 5
minutes (a Welcome from before WEL8 answers "Unknown method"); the refusal
and the recovery are logged once each. Taken from uid 0 only, like the
word on the calls; nothing of it goes into `status.json`, a property, a
file or the log (the log names the gate and the session's cell choice, as
it names "cell radio off", never the word). It is a separate method, so
MOD11's word is unchanged. Cost: one `content call` (a Java start, up to
10 s, then the port check again) per change and per 5 minutes, about 12
an hour when nothing changes, plus `cmd device_policy list-owners`
(native) before each.

### The module's word to Welcome: the last calls (MOD11)

Welcome's Quick power off must never cut an emergency call short or switch
the phone off while the emergency service may call back, and Welcome
cannot tell an emergency call from any other (the APIs that can are system
APIs). So it waits during any call, in callback mode and for 5 minutes
after any call. Root can read Telecom's own record of each call, so after
each look the module tells Welcome what the calls of the last 5 minutes
were, and Quick power off skips its 5-minute wait only after a call the
module positively knows was not an emergency call. Everything else waits
as before. That can only be known in a Phone-mode session (WEL8, as far
as the phone's gate allows it: `cell_effective` `phone` or `data`):
outside it the cell radio is off by design, so a carrier call there is an
emergency call, a Wi-Fi call (MOD7 switches Wi-Fi calling off and the
firewall stops it, both unverified on the phone) or follows a switch-on
by something else, which the module cannot tell apart,
and every call reads `unknown`. On a phone without the gate (every phone
until PH3) every session is outside Phone mode, so the word is never
`ordinary` and Quick power off waits after every call, exactly as before
MOD11.

**Where the answer comes from.** Telecom's call analytics, in the
`dumpsys telecom` the holds already read (sources: `Call.java`,
`Analytics.java`, `TelecomServiceImpl.java` in Telecom and
`Connection.propertiesToStringShort` in the framework, on
`android16-qpr2-release`, which LineageOS 23.2 is): one entry per call,
`Call TC@<n>: {` to `}`, with `endTime:`, `isEmergency: true|false` and
`callProperties: [...]`. Telecom sets `isEmergency` when the call is
created, from Android's own emergency-number list
(`TelephonyManager.isEmergencyNumber`: the SIM's, the network's, the
modem's and the database's numbers; nothing in Antumbra names a number),
again when the call's number changes (it can turn true later in the call),
and never back to false; `callProperties` collects every property the call
had: `ecall` (the network identified it as an emergency call, at any time
in the call) and `ecbm` (made in callback mode) count as emergency signs,
as they do in a listed call's `prop=[...]`. `endTime` stays 0 until the
call is disconnected (`Call.setState`); a call dropped before Telecom
listed it keeps 0. Only these exact keys and whole words are read
(`missedReason: [emergency]`, a call missed because of an emergency call,
is not). Telecom keeps the last 100 entries.

**When Telecom's own check fails.** Telecom asks the phone process
(`com.android.phone`) whether the number is an emergency number. If that
process is not running, not ready yet or dies meanwhile, Telecom records
`isEmergency: false` and never asks again, while Telephony, in the phone
process, checks the number again and places the call as an emergency call
(Telecom's `Call.setHandle`, the framework's
`TelephonyManager.isEmergencyNumber`, Telephony's
`TelephonyConnectionService`); the only trace is a line in the system log.
So at every look the module also reads the phone process's pid and start
time (`toybox pidof com.android.phone`, then field 22 of `/proc/PID/stat`):
not running, or another process than at the last look, is a doubt
(`unknown`), which lasts until 5 minutes after the calls around it end. Not
seen: a binder call from Telecom to a live phone process that fails without
the process restarting (below, "Known gaps").

**Which calls.** `telecom_state` classifies the calls in scope at each
look: the calls listed now; those not over at the last look (listed then,
or with an entry that had not ended); those numbered since it (Telecom's
`TC@<n>` counts up within a boot; every call on the module's first look);
and those first counted at the last look, which are read once more.
Telecom prints its call list before Analytics, without a lock, so a look
can see an entry whose call is not listed (not yet added, waiting for the
person to confirm, still being filtered), and the network's `ecall` or a
new number's `isEmergency` can come later in the call. So a call read
again that is not listed now must have an entry that says it ended
(`endTime` not 0); until it does, it stays in scope and reads `unknown` at
every look, whatever its entry says so far, and once it is listed its
entry decides. Every call is therefore read at the look that first counts
it and at the next, and leaves the scope only after a look that read it
not listed and its entry ended: the last reading is of its final entry,
however many looks it took. A call Telecom drops before listing it (no
account to place it) never ends: it reads `unknown` until its entry
leaves Telecom's last 100. Emergency signs win; then anything the module
cannot tell; then ordinary.

| Word | The module says it | Welcome |
|---|---|---|
| `emergency` | an emergency call in scope, or callback mode (calls or texts, `ril.cdma.inecmmode` or the registry) now; until 5 minutes after the look that saw the sign, or the look after it, or the last call-like event since (a call or its end, the call counter moving, the radio or airplane mode switched by something else) | waits as before, and at least until the word's end (at most 5 minutes after the look), even for a call it did not see |
| `unknown` | any call outside a Phone-mode session (before Start, a session that keeps the radio off, before the module's switch-on, while the fail-safe holds the radios: the cell radio is off there, so a carrier call is an emergency call, a Wi-Fi call or follows a switch-on by something else, and the dump cannot tell a carrier call from a VoIP call at every moment); anything it cannot read or classify: the state unreadable, a dump cut short included (Telecom prints the newest entry last, so its dump counts only up to the end of Analytics, `Hardware Version:`, and never when `dumpsys` says it gave up); a call without its entry; an entry without exactly one `endTime: <number>`, one `isEmergency: true` or `false` and one `callProperties` line; a call read again that is not listed now and whose entry has not ended (at every look until it is listed or ended, or its entry is gone); a listed call whose id is not `TC@<number>` or without `prop=`; not one entry per number since the look before the last; entries Telecom did not number appearing (a conference part, some VoIP calls); Telecom restarted; a call in the registry that Telecom does not list; the radio switched on, or airplane mode off, by something else (an emergency text switches the radio on and starts no call); the phone process not running, or restarted; the time since boot unreadable; until 5 minutes after the look after it, or after the last call-like event since. On Android 17, also every case that section below names | exactly as before |
| `ordinary` | in a Phone-mode session only: a call in the last 5 minutes, every call at every look classified as an ordinary call (each read again after it ended), and none of the above | skips the 5-minute wait after the call it saw end, but only while the word is at most 30 s old and its look came after that end |
| `none` | none of this in the last 5 minutes | exactly as before |

A sign or a doubt is renewed by every call-like event while it is kept,
so it lasts until 5 minutes after the look that saw the last call end,
however long the calls go on: once a doubt is raised, the word goes
`unknown` and then `none`, never `ordinary`, until a 5-minute window opens
with no doubt in it.

What does not change in Welcome: it waits during any call, ordinary or
not (a word cannot be matched to the call in progress), and in callback
mode. A stale, missing, refused or malformed word, or none at all (the
module not running), waits as before; a later word never shortens an
emergency word's wait. Welcome's texts are unchanged.

**Wi-Fi calling and VoIP.** Wi-Fi calling is the carrier's IMS over Wi-Fi:
Telecom's `TelephonyConnectionService`, an entry like any SIM call
(`isEmergency: true` for an emergency call over Wi-Fi), `MODE_IN_CALL`; it
is handled like any call. MOD7 switches Wi-Fi calling off and the
firewall stops it, but neither is verified on the phone yet, and where it
runs it also works with the cell radio off: Telephony refuses an ordinary call
only while the phone's voice service reads powered off, and IMS registered
over Wi-Fi counts as in service (`GsmCdmaPhone`'s
`mergeVoiceServiceStates`), so outside Phone mode a carrier call is not
always an emergency call; it reads `unknown` there like every call. VoIP
apps through Telecom are listed and have entries (`isEmergency: false`:
Telecom never places emergency calls through them) and count as ordinary
calls in Phone mode (outside it every call reads unknown, these too: their
entry cannot be told from a carrier call's at every moment); those using
Telecom's newer call API get ids without `TC@`, which read unknown. They
use `MODE_IN_COMMUNICATION`, which any app may set, so Welcome has never
waited for them. VoIP apps outside Telecom are invisible to both; an
emergency number dialled in such an app is not an Android emergency call
(no callback mode, no Android routing).

**The channel: Welcome's provider, from root.** After a look, while
Welcome is the device owner (the authority is then Welcome's):

```sh
content call --user 0 --uri content://org.antumbra.welcome.state --method module_word \
    --extra v:i:1 --extra calls:s:ordinary --extra at:l:1234 --extra until:l:0 \
    --extra ims:s:off --extra ims_at:l:0
# Result: Bundle[{v=1}]
```

`at` is the look's time since boot (`/proc/uptime`, the same clock as
Welcome's `elapsedRealtime`, both `CLOCK_BOOTTIME`), `until` the end of an
emergency word's wait (0 otherwise), `ims` and `ims_at` the IMS reading
(below). Told when the word changes (once at the first turn, replacing a
word an earlier run left), after every look while it is `emergency` (its
end moves on), after every look while it is `ordinary` outside a call,
and every 5 minutes while there is an IMS reading. During a call an
unchanged `ordinary` is not told again: Welcome waits during a call
whatever the word says, and a word from a look before the call's end
covers nothing; the first look after the call tells it again. While
Welcome does not take the word (a Welcome without `module_word` answers
`Result: null`), it is tried again every 5 minutes, and at once when it is
`emergency` or of another kind than the last try (Welcome may still hold
an earlier word). `content` reports a refusal on standard error and exits
0, so only the exact `Result:` line counts.

- **No other app can read it.** It exists in root's `content` command
  line (`/proc` is mounted `hidepid=2`: an app sees only its own
  processes), in one binder transaction from root to Welcome, and in
  Welcome's memory; the provider answers only `{v=1}` and has no way to
  read the word back. Nothing goes into `status.json` or a property (every
  app can read both), a file or the log: the log says only "Welcome did
  not take the module's word" and "Welcome takes the module's word again".
- **No other app can forge it.** Welcome takes the word only when
  `Binder.getCallingUid()`, which the binder driver fills in from the
  caller's credentials, is 0, and refuses everyone else before reading
  anything, the shell (uid 2000) included; the word it holds stays as it
  was. No app gets root (Magisk's "Device owner only"; anything with root
  is the module's equal and could switch the firewall off anyway). Nor can
  an app make the module say "ordinary" over an emergency call: an app's
  VoIP calls are ordinary entries and emergency wins; clearing Telecom's
  analytics or pushing an emergency call's entry out (more than 100 calls
  between two looks) reads unknown.
- **Rejected:** `status.json` and an `antumbra.*` property (every app reads
  both; a Magisk module cannot add `property_contexts`, and a label of its
  own would still be readable by every app in Welcome's SELinux domain);
  a file in Welcome's data directory (on flash; root writing where another
  uid controls); a root socket Welcome asks (a root daemon parsing input
  from apps).

**IMS registration** (for WEL8's VoLTE line) goes the same way, not into
`status.json`: nothing else needs it, and its changes could hint at the
radio coming on (an emergency call or text outside Phone mode) or at Wi-Fi
calling. It is read only in a Phone-mode session, once the module's
switch-on is done, with the radio on and no hold, at most every 5 minutes,
from the phone process's own dump (`dumpsys activity service
com.android.phone/com.android.phone.TelephonyDebugService`, served by the
service `PhoneGlobals` starts): `mImsMmTelRegistrationState = 2` with the
Registration Log's last `handleImsRegistered ... imsTransportType=WWAN`
(`cell`) or `=WLAN` (`wifi`), else `registered`; 0 or 1 `none`; anything
else `unknown`. No `cmd phone` command reports it, and the public API
needs a privileged permission. Outside Phone mode `off`. Welcome shows
it as the VoLTE line in a Phone-mode session; the e2e `phone` scenario
reads it from a stand-in dump, and on a phone it waits for the gate.

**Records.** In `service.sh`'s memory (RAM, root): the times of the last
look that saw an emergency sign and of the last doubt (renewed by each
call-like event while kept), and MOD6's last call-like event, each
forgotten once 5 minutes have passed; the numbers of the calls not over
at the last look (listed, or with an entry that had not ended), a count
of Telecom's unnumbered entries (on Android 17, of unnumbered event-log
records, and the zones of the calls in scope with the end of the last
readable dump), the last word told
and the time and kind of the last try Welcome refused. `CELL_ID`,
Telecom's own call counter, its value at the look before (`CELL_FROM`),
and the phone process's pid and start time (`CELL_PHONE`) stay for the
boot; none of them says what a call was. After the 5 minutes the module
sends one `none` and keeps nothing about those calls; Welcome keeps the
last word and the end of the longest emergency wait in memory only.
Android's own copies (Telecom's analytics and event log, the registry, the
call log) are unchanged.

**Android 17** (LineageOS 24.0, OS1; MOD15). Telecom keeps no call
analytics there: `dumpsys telecom` prints no `Analytics:` section and
`dumpCallAnalytics()` returns an empty list (`TelecomServiceImpl` on
`android17-release`). The replacement is Android's call log, read with
Telecom's own event log. From API level 37 (`ro.build.version.sdk`, read
once; an unreadable level takes the Android 16 path, whose parser refuses
Android 17's dump, so the state reads unknown and every hold holds),
`cell_look` reads the calls with `telecom_state17`, which prints
`telecom_state`'s line, so the holds and the word are decided as above.
It reads:

- **Telecom's dump**, to its end. Telecom prints its event log last and
  nothing after it, so `cell_telecom17` adds a line of its own once
  `dumpsys` has finished; a dump without that line, with anything after
  it, with `DUMP TIMEOUT`, or with an `Analytics:` section (a format this
  path does not know) reads unknown. In the dump: the calls listed now
  (`mCalls`, read as on Android 16: `ecall` or `ecbm` in `prop=` is an
  emergency sign, another id than `TC@<n>` or no `prop=` a doubt), and
  the event log, `Historical Events:` (the last 10 calls, each a heading
  `CallTC@<n> [...]` and its events). A call's record gets `LOG_CALL` when
  Telecom writes the call to the call log, `SKIP_CALL_LOG` when it does
  not (`CallLogManager.logCall`: an emergency call, unless the carrier
  configuration's `allow_emergency_numbers_in_call_log_bool` is true, or
  an unloggable number), and `DESTROYED` once Telecom has removed it. The
  records stand in for the analytics' entries: they give Telecom's highest
  call number and one record per number, a call "ended" is one not
  listed whose record has `DESTROYED`, and the scope is the one above.
- **The call log**, as root: `content query --user 0 --uri
  content://call_log/calls --projection date:duration:number --where
  "date>=<ms>"`, then a line of the module's once `content` has finished.
  Telecom writes each ended call it logs with its start (`date`, the
  call's creation, in milliseconds) and its duration (seconds).
- **The emergency number list**: the telephony registry's
  `mEmergencyNumberList` (the map `TelephonyManager.getEmergencyNumberList`
  gives: each phone's `EmergencyNumberTracker` list, the SIM's, the
  network's, the modem's and the database's numbers), from the registry's
  `last known state`.

**How a call is matched.** Each call gets a zone at the look that first
counts it: from the end of the last readable look's dump to the start of
this one, in whole wall-clock seconds. A call counted then can only have
started in that time, and two looks' zones never overlap while the clock
runs on (a clock set back gives no zone). An ended call reads ordinary
only if all of these hold: its record has exactly one `LOG_CALL`, no
`SKIP_CALL_LOG` and `DESTROYED`; it was the only call number its look
first counted; its zone is known (not the module's first look of the
boot, a clock readable before and after); the emergency number list reads
(one line, at least one number); the call log reads to its end; exactly
one row starts in the zone; that row's number is a phone number (digits,
`+`, `*`, `#` and the separators ` -().` only) and neither equal to a
listed number nor ending in one; and the row's end (`date` plus
`duration`) is not after the look. Anything else reads unknown: an
emergency call Telecom did not log (the default), one logged by a carrier
setting (its number is on the list), no row or two in the zone, a row
outside it (a few seconds off is enough), an unreadable call log or list,
a call that is not listed and has not ended (read again at every look, as
on Android 16), a call whose record is gone (more than 10 calls since),
two calls first counted at one look. The call log and the list are read
only when a call may be ordinary, at the look that reads it ended and at
the next, so up to twice per call. A listed call is read as on Android 16
while it lasts and decided again once it has ended; an emergency call in
progress holds as any call does. Ordinary, and its end from the row, is
only ever known after the call; the word then follows the rules above
(Welcome counts an `ordinary` only from a look after the end).

**Numbers.** The call log's and the list's numbers are compared inside
the pipe and `awk` (`cell_match17`), which prints only the call numbers
Telecom gave (`TC@<n>`'s n) and a letter each; `awk`'s errors are dropped.
No phone number is kept, logged, written or told to Welcome. The module
keeps, for the calls in scope, Telecom's call numbers and their zones
(wall-clock seconds), and the time the last readable dump ended.

### `restricted_networking_mode`: on LineageOS only

Checked in the sources: netd's eBPF program returns PASS for every uid
whose app ID is below 10000 before it looks at any firewall chain
(`is_system_uid()` in Android 16's `bpf/progs/netd.c`), so tor (2950), the
filter (2951), root and the system are never affected. On LineageOS 23.2,
`NetworkPolicyManagerService` gives every uid restricted-mode access
unless its policy has `POLICY_REJECT_ALL`, which is what each app's
"Network access" switch sets: the mode enforces those switches, which
Welcome uses for apps that need no network (design layer L3). On plain
Android (the CI emulator) the same mode blocks every app without a
privileged permission, including loopback traffic to tor's TransPort (only
the background chain exempts `lo`), so the module sets it on LineageOS
only. It adds little when the module is absent: apps whose switch is on
still go online.

### The look: Antumbra's palette in every session (UI2)

D14 kept LineageOS's own modern look; UI2 gives the system UI (status
bar, quick settings, lock screen), the launcher and Settings Antumbra's
Material You colours, the way Android's "Wallpaper & style" picker sets a
preset colour. SystemUI's `ThemeOverlayController` reads one value per
Android user, Settings.Secure `theme_customization_overlay_packages`, and
builds the system palette from it (keys in `ThemeOverlayApplier`; both
read the same way in AOSP `android16-release` and `android17-release`).
The module writes, for the user in the foreground:

```json
{"android.theme.customization.system_palette":"4D2C9E",
 "android.theme.customization.accent_color":"4D2C9E",
 "android.theme.customization.theme_style":"TONAL_SPOT",
 "android.theme.customization.color_source":"preset"}
```

(one line on the phone). `4D2C9E` is Welcome's `SEED` (`ui/Theme.kt`;
a unit test keeps the two equal), so Welcome's own colours and the
system's agree: where Welcome takes the dynamic colour, it now reads this
palette. `system_palette` is parsed as `#RRGGBB`; `TONAL_SPOT` is the
picker's default style (an unknown style falls back to it); `preset`
keeps it when the wallpaper changes (SystemUI replaces the colour from the
wallpaper only for another source). Light or dark stays as the system is
set: `ui_night_mode` is never written.

- **Who writes it:** the module, as root, with `settings --user <id> put
  secure …`. Welcome cannot: `DevicePolicyManager.setSecureSetting` takes
  only a short list of keys for a device owner (`DevicePolicyManagerService`,
  `SECURE_SETTINGS_DEVICEOWNER_ALLOWLIST`: the default input method, first-use
  hints, unknown sources, location mode), and this key is not on it.
- **When:** looks are per Android user, so the module asks every 5 seconds
  which user is in the foreground and handles each user once per boot:
  user 0 now, each session's throwaway user once sessions run in one
  (AM1), as soon as Android switches to it. SystemUI watches the value for
  all users and applies it at once for the current user once that user's
  setup is complete (otherwise when setup completes); no restart or user
  switch is needed. Applying it is an ordinary configuration change:
  open activities, Welcome's included, are recreated, as with a new
  wallpaper.
- **What is kept:** a value that already names a preset colour (Antumbra's,
  or one the person picked), a value with any key besides the colour keys
  SystemUI itself writes (a font, icon or shape choice), and anything that
  is not a JSON object. Written: no value, or colours taken from the
  wallpaper alone. A person who picks another colour in a session keeps it
  until the next start, when the module writes Antumbra's again only if the
  choice was a wallpaper's colours.
- **Failure:** a write or read that fails is tried twice more, 30 seconds
  apart, then left for that user until the next start, with one line in
  the module log (`look: …`, the user number only, never the value).
  Nothing else waits for it or depends on it: the firewall, tor, DNS,
  the cell radio, Welcome's policy and the emergency paths are untouched.
- Uninstalling leaves the value in place (`uninstall.sh` runs before the
  settings provider answers); it is an ordinary preset in "Wallpaper &
  style", which the person can change there.

### No `sepolicy.rule`

Nothing the module does needs a policy change: its scripts and the
programs they start run in Magisk's `magisk` domain, and Welcome (an
`untrusted_app`, which is a `coredomain`) may read the `default_prop`
label that `antumbra.fw.armed` gets (`get_prop(coredomain, default_prop)`
in AOSP Android 16 and LineageOS 23.2 `private/coredomain.te`, marked as a
TODO to remove upstream). A confining domain for tor and the filter is
later work (gaps).

### Keepalive offload off: a static overlay

An app can ask Android for NAT-T or TCP keepalives that the Wi-Fi firmware
then sends by itself, from the real address, below iptables. The overlay
`system/product/overlay/AntumbraConnectivity.apk` targets
`com.android.connectivity.resources` (overlayable group
`ServiceConnectivityResourcesConfig`, policy product/system/vendor) and
sets `config_networkSupportedKeepaliveCount` to `0,0` and `1,0` (no
offload slots on cellular or Wi-Fi; AOSP's default is 1 and 3, and the
hotdog tree does not change it). `KeepaliveResourceUtil` accepts 0, so
every request fails with `ERROR_UNSUPPORTED`. An app cannot replace a
static overlay with an update.

### The module's word to Welcome: the apps with carrier privileges (MOD10)

Android gives an app carrier privileges from three sources
(`CarrierPrivilegesTracker`): the SIM's own access rules (an eSIM
profile's among them), the carrier configuration's certificate list, and
test overrides. Such an app can read the SIM's identifiers and change
carrier settings, so WEL9 refuses every app the person installed that has
them. Welcome, as the device owner, can read only the carrier
configuration; the other two are exposed only through `@SystemApi`. Root
can read the tracker's whole set: it sends it, package names and uids, to
the telephony registry, whose dump prints it for each phone
(`TelephonyRegistry.dump`, `android16-release`):

```
    mCarrierPrivilegeState=<packages=[a.b, c.d], uids=[10123, 10124]>
```

The names are in clear on a debuggable build (LineageOS's userdebug
builds, the emulator) and `[***, size=N]` otherwise; the uids always. So
`priv_step` reads that dump (`priv_state`), maps the uids of a phone whose
names are hidden to every package of their app id through
`/data/system/packages.list` (`priv_list`; PackageManager writes it as
`NAME UID ...` for native code), and tells Welcome the sorted list:

```sh
content call --user 0 --uri content://org.antumbra.welcome.state --method module_carrier \
    --extra v:i:1 --extra packages:s:a.b,c.d --extra at:l:1234
# Result: Bundle[{v=1}]
```

- **When.** At the first turn once the framework answers, every 5 minutes,
  and 15 s after the SIM's state (`gsm.sim.state`, which the cell radio's
  watch already reads at every turn) or `packages.list`'s time (an
  install, an update, a removal; a `stat` every 30 s) changed: the tracker
  updates the registry a moment after them. Never while a call, emergency
  callback mode or the 5 minutes after either hold, or while the call state
  cannot be read (`cell_hold`): no dump and no Java start then; the read
  waits until the hold ends. Told only when the list differs from the one
  Welcome took last (Welcome holds none at its start, so with no app
  privileged nothing is ever sent), or when Welcome's process is another
  one (`proc_of`: pid and start time) and the list is not empty. While
  Welcome does not take it (one from before MOD10 answers "Unknown
  method"), again every 5 minutes and at once when the list changes; the
  refusal and the recovery are logged once each, never a package. Only
  while Welcome is the device owner. A dump that cannot be read (no phone,
  a phone without the line, a name or uid that is not one, more than 200
  packages) changes nothing; that is logged once.
- **In every mode, not only in Phone mode.** The SIM, and its access rules
  with it, is read with the radio off as well: the radio's power is not
  the card's, and Telephony reads the card while the modem is available,
  so carrier privileges can exist outside Phone mode. A read costs one
  native `dumpsys` every 5 minutes; nothing else is started while nothing
  changes. PH3 shows on the phone whether the list holds anything outside
  Phone mode (the kit, below, reads it in every mode).
- **Welcome** takes it from uid 0 only, keeps it in memory as a second
  `PrivilegeSource` beside the carrier configuration, runs a pass over
  every app when it changes, and refuses the apps on it that WEL9 may
  refuse: hidden, their data kept; never a system app, Welcome itself, or
  the default phone or SMS app, and nothing when those cannot be read
  (Welcome's README, "Apps: location, phone state and carrier
  privileges"). Welcome never unhides an app, so a list that shrinks
  refuses nothing more and lifts nothing.
- **Emergency calls.** Nothing here touches calls, texts, the radio or
  location: a dump, a `content call`, and in Welcome hiding apps the
  person installed. It waits during and after calls so that no Java start
  competes with one.
- **Rejected:** reading `dumpsys activity service
  com.android.phone/...TelephonyDebugService`'s `CarrierPrivilegesTracker`
  part (it obfuscates the names as `Rlog.pii` hashes, and the dump is
  large); `cmd phone has-carrier-privileges PACKAGE` for each app (a Java
  start per app); a file in Welcome's data directory (as for the other
  words).

### The module's word to Welcome: tor's circuits (UI5)

Welcome's Tor page (opened from the status screen's Tor card) has View
circuits, a read-only list of tor's built circuits. Welcome cannot ask tor
itself: the control socket belongs to tor's uid. So `circ_step`, in
`service.sh`'s loop after `refresh_tor`, reads `GETINFO circuit-status`
through `torctl` and tells Welcome the reduced list, as for the other words:

```sh
content call --user 0 --uri content://org.antumbra.welcome.state --method module_circuits \
    --extra v:i:1 --extra at:l:1234 \
    --extra 'list:s:1;12 GENERAL AAAA...(40 hex)~Guard,BBBB...~Middle,CCCC...~Exit'
# Result: Bundle[{v=1}]
```

- **What.** `list` is the number of circuits, then `;` and each circuit
  after the other, separated by `;`: `ID PURPOSE FP~Nick,FP~Nick,...`,
  guard first; `0` for none (`content` cannot pass an empty value). Only
  `BUILT` circuits, at most 8 and at most 2000 characters, whole circuits
  only (`circ_reduce`, an awk pass). Each line of tor's reply is checked
  whole and dropped unless it is exactly as tor writes it: an ID of 1 to 10
  digits, a `PURPOSE=` of tor's own set, 1 to 6 hops, each `$`, 40
  upper-case hex digits, `~` and a nickname of 1 to 19 letters and digits.
  Times, flags, onion-service states and addresses never leave the pipe,
  so `list` holds only `[A-Za-z0-9 ~,;_]`. A reply that is not tor's whole
  answer (an error, a cut connection) tells nothing. `at` is the reading's
  time since boot, taken before it.
- **When.** Only while tor runs with its network on and bootstrap at 100,
  and only while Welcome is the device owner. Read at most every 30 s;
  told when the list changed, 120 s after the last word while it did not
  (Welcome counts a word for 180 s), and at once for a Welcome process
  other than the one that took it (`proc_of`). While Welcome does not take
  it (one from before UI5 answers "Unknown method"), again every 120 s; the
  refusal and the recovery are logged once each, never the list.
- **Privacy.** Which relays this phone uses would help anyone who watches
  its network, so none of it goes into `status.json` (every app can read
  the status page), a file, a property or the log. Welcome takes it from
  uid 0 only, checks it again (`CircuitWord`: exactly `v`, `at` and `list`;
  one bad part refuses the whole word and clears the one held), keeps it in
  memory only and shows it on the Tor page alone.
- **Emergency calls.** Nothing here touches calls, the radio or the
  firewall: a control-socket read as tor's uid and a `content call`.

### LineageOS's lock-screen switches and the auto reboot (UI5 part 4)

Read in LineageOS `lineage-24.0` (lineage-sdk
`sdk/src/java/lineageos/providers/LineageSettings.java`,
`packages/LineageSettingsProvider`; frameworks_base
`services/usb/java/com/android/server/usb/UsbDeviceManager.java`,
`packages/SystemUI/src/com/android/keyguard/KeyguardPinViewController.java`,
`services/core/java/com/android/server/trust/TrustManagerService.java`).

- **Scrambled PIN pad**: `LineageSettings.System`
  `lockscreen_scramble_pin_layout`, 0 off, 1 on, per user (SystemUI reads
  it for the user in front each time the PIN pad shows). Set to 1 once per
  user in the foreground, so each session's throwaway user gets it too.
  Only a PIN is affected.
- **USB restricted while locked**: `LineageSettings.Global`
  `trust_restrict_usb`, 0 never, 1 only while the lock screen shows, 2
  always. Set to 1 once per boot; a 2 (the person's, stricter) is kept.
  UsbDeviceManager watches it and applies it at once, no reboot: with 1,
  USB data goes off (the USB HAL's `enableUsbDataSignal`, HAL 1.3 or
  later; charging is not affected) once the lock screen shows and no cable
  is connected, and on again at unlock. A cable connected while locked
  carries no data, adb included, until the phone is unlocked; one
  connected before keeps working.
- **How.** As root, through LineageSettingsProvider (authority
  `lineagesettings`, in the system process; root holds its write
  permissions), read back after each write:

  ```sh
  content call --uri content://lineagesettings --method GET_system --arg lockscreen_scramble_pin_layout --extra _user:i:0
  # Result: Bundle[{value=1}]   (value=null: unset)
  content call --uri content://lineagesettings --method PUT_system --arg lockscreen_scramble_pin_layout --extra value:s:1 --extra _user:i:0
  content call --uri content://lineagesettings --method PUT_global --arg trust_restrict_usb --extra value:s:1 --extra _user:i:0
  ```

  `insert` would take the caller's user (0) only; `call` takes `_user`.
  Without `ro.lineage.version` (the CI's plain-AOSP emulator) nothing is
  asked and one line is logged, so adb on the emulator is never touched;
  on LineageOS a provider that gives no `Result: Bundle[…]` is tried three
  times, 30 s apart, then left with one line. The log names the user
  number only.
- **Auto reboot.** `dumpsys trust` every 10 s: the line ` User "…" (id=N,
  flags=…) (current): trustState=…, deviceLocked=1, …` (TrustManagerService's
  `dumpUser`: a secure lock screen showing, not unlocked by a trust agent
  or a biometric). The time counts from the first locked reading; anything
  but exactly one such line with 0 or 1 (no lock screen set, safe mode, a
  dump cut short or in another layout) counts as not locked and starts it
  again. Once it reaches the limit (`ar_decide`): no reboot while the cell
  radio's watch holds (`cell_hold`: a call, callback mode, the 5 minutes
  after a call, or a call state it cannot read), while it keeps an
  emergency sign or a doubt (MOD11's `CELL_EM_AT`, `CELL_UNK_AT`), while
  `ril.cdma.inecmmode` says callback mode, or on a look older than 20 s
  (the watch is then asked for a fresh one and the decision made at the
  next turn). Then one log line with the reason, and `svc power reboot`
  (Android's own shutdown, which `service.sh` handles as any other); a
  refused one is tried again after 5 minutes. The limit is 18 hours; the
  root-only file `/data/adb/antumbra-reboot` (checked like the Phone-mode
  gate) can hold other whole hours, 1 to 999, or 0 for never:

  ```sh
  adb shell "su -c 'echo 0 > /data/adb/antumbra-reboot && chmod 0600 /data/adb/antumbra-reboot'"
  ```

  Anything else in it means 18 hours. Read at every check, so a change
  counts at once (from the next locked reading when it was 0).

### Time over Tor (MOD2)

As Tails' htpdate (`docs/design.md`, section 4, "Time over Tor"):

- **Route.** `antumbra-dnsfilter -timecheck lib/time-sources.conf`, started
  by `antumbra-run` as uid and gid 2952 with the Internet group and no
  capabilities; the program refuses to run as 2950 (tor: its traffic
  leaves without Tor) or 2951 (the filter), or with any privilege. For the
  firewall 2952 is an ordinary uid: lookups to the DNS filter at
  127.0.0.1:5335, TCP redirected into tor's TransPort, nothing else. No
  SOCKS port and no rule were added. Its output (one line per pool,
  `source POOL OFFSET` or `fail POOL KIND`) goes to `state/module/`
  (root's), its errors to `log/timecheck.log`; neither holds a host name.
- **Decision** (`tc_decide`, pure but for the watch state): at least 3
  pools answered, within 30 s of each other, median more than 60 s from
  the clock, the new time between an hour before the valid-after and a day
  after the valid-until of tor's consensus (`GETINFO consensus/valid-after
  consensus/valid-until`, over the control socket as uid 2950); then the
  holds of `call_wait` (shared with the auto reboot: a call, callback
  mode, the 5 minutes after one, an emergency sign or a doubt, a call
  state older than 20 s, which asks the watch for a look). Otherwise the
  clock stays; a failed or refused check is tried again after 10 minutes,
  at most 6 times per tor process; a check waiting for a hold keeps its
  answers for up to 15 minutes, as long as the clock has not moved
  meanwhile.
- **Setting.** `cmd alarm set-time MILLISECONDS` (AlarmManager, as
  Settings' manual time), with the clock read just before. Logged:
  `time: clock set back by 10800 s over Tor (3 pools agree within 2 s)`,
  or `time: checked over Tor: 3 pools agree within 1 s, the clock is 0 s
  off; not changed`, or `time: not changed: REASON`.
- **Automatic time** stays off (Welcome's `setAutoTimeEnabled(false)`,
  `ntp_server=127.0.0.1` here).
- **Tests.** `tests/unit.sh` (`tc_epoch`, `tc_parse`, `tc_median`,
  `tc_decide` with every rule and hold, `tc_consensus`, `tc_step` turn by
  turn with the fetch, clock and AlarmManager faked); the program's Go
  tests (the Date parser, the source file, the TLS fetch against local
  servers, the uid refusal); CI's `time_first_check` and `time_over_tor`
  (`ci/emulator-antumbra.sh`: the clock set 3 hours ahead, tor restarted,
  the clock corrected), warnings until they have passed once. Only the
  phone shows that LineageOS keeps the time that was set.

### PH3's NFLOG opt-in (MOD10)

The firewall copies what it refuses (`ANTUMBRA_REJECT`, `ANTUMBRA_SQUAT`)
and drops (the egress and inbound gates), and the first packet of each
connection it passes into Tor, to an NFLOG group only when
`ANTUMBRA_FW_NFLOG_GROUP` names one (`antumbra-fw`'s `nflog()`, rate
limited to 20 a second per rule); the module named none until MOD10. For
PH3's measurement only, the owner may write a group into the root-only
file `/data/adb/antumbra-nflog` (a regular file of root's that neither
group nor others may write, first line exactly 1 to 65535), and
`fw apply` passes it (`nflog_group`) from the next start (or the next time
the module loads the rule set again). NFLOG adds no verdict: what passes
and what is refused stay the same, and `status` checks the rules as
before. Only a process with `CAP_NET_ADMIN` can listen to a group, and
with no listener the kernel drops the copies. As installed there is no
file and no NFLOG rule; nothing in the module or Welcome writes it, and
`uninstall.sh` deletes it.

### PH3's IMS switch (MOD9)

PH3 measures IMS once with the IPv6 sweep as it is and once with IPv6 left
on for IMS. For that measurement only, the owner may write `on` into the
root-only file `/data/adb/antumbra-ims-ipv6` (a regular file of root's that
neither group nor others may write, not a link, first line exactly `on`;
anything else is off). `service.sh` reads it once, at its start, and logs
one line when it is on. Then the IPv6 guard reads `dumpsys connectivity
networks` before each sweep (every 10 seconds, and at a link or address
change, at most once in 2 seconds) and leaves alone the interfaces of the
networks whose capabilities include IMS or EIMS and not INTERNET
(`ims_ifaces`: their `InterfaceName`s, stacked links too, each checked
against `[A-Za-z0-9_.-]`): no `disable_ipv6`, `accept_ra` or `autoconf`
write, so IPv6 stays as Android's NetworkStack sets it there. `all` is not
written (writing it switches IPv6 off on every interface); `default` and
every other interface are switched off as before, and `lo`, `default`,
`wlan*` and the interfaces of networks with INTERNET are never left alone.
When the dump fails, is empty or holds no whole network line, nothing is
left alone that time, `all` included (fail closed). Each new set is logged
once. The firewall is unchanged: it still drops IPv6 and refuses IMS
traffic (its IMS exemption is FW6). Nothing changes for calls, emergency
calls, emergency location, the radio or the modem; the switch only makes
the sweep leave those interfaces' IPv6 alone. As installed there is no
file and the sweep is as before (the dump is never read); nothing in the
module or Welcome writes it, and `uninstall.sh` deletes it. The kit
(below) reports the switch and the interfaces it would leave alone.

### Wi-Fi calling and video calling off (MOD7)

Android's `ImsManager` reads `persist.dbg.wfc_avail_ovr`,
`persist.dbg.vt_avail_ovr` and `persist.dbg.volte_avail_ovr` (and a
per-slot form, the name followed by the slot, read first) as a force-on
only: 1 makes the feature available whatever the device and the carrier
say; 0 or no value leaves it to the device's resources and the carrier
(`isWfcEnabledByPlatform`, `isVtEnabledByPlatform`, Android 16 and 17
alike). LineageOS for this phone sets all three to 1 in its build.prop
(`system_ext.prop`), and its overlays leave `config_device_wfc_ims_available`
and `config_device_vt_available` at Android's false (the overlay's
`config_carrier_wfc_ims_available` is a resource `ImsManager` does not
read). So with wfc and vt at 0 both are unavailable for the whole phone:
Settings asks the same functions (`ImsMmTelManager.isSupported`) and
shows no Wi-Fi calling page for the SIM and no Video calling switch, and
Telephony switches the Wi-Fi voice capability off in the IMS service.
VoLTE keeps its 1: it depends on it.

The module sets them in memory only (`resetprop -n`) at post-fs-data,
before the phone process starts. Stored persistent values are already
loaded then: Android 16's `init.rc` runs `load_persist_props` in its own
`on post-fs-data`, and Magisk's `on post-fs-data` comes after it. So the
record holds a stored value, if any, and the 0 replaces it in memory.
`service.sh` reads them in its first turn and every 30 s and sets 0 again
only if something wrote another value later, never while the cell
radio's watch holds (a call, callback mode, the 5 minutes after a call, a
state it cannot read), and records nothing, so `uninstall.sh` never puts
back the module's own 0s. Never `resetprop -p`: nothing reaches
`/data/property`, so a boot without the module (Safe Mode, an update
without the Magisk step, the module removed) has LineageOS's own Wi-Fi
calling, and removal needs nothing at boot. One rare case stores the 0s
all the same: when init cannot read its persistent-property file at a
later write of any `persist.` property, `WritePersistentProperty` rebuilds
the file from every `persist.` value in memory, these included
(`init/persistent_properties.cpp`); a boot without the module then has
Wi-Fi calling and video calling off too, until `setprop` from a root
shell stores LineageOS's 1 again.

Cross-SIM calling ("Backup calling", IMS over the other SIM's mobile
data) goes off with it: Android offers it only while
`isWfcEnabledByPlatform` holds (`isCrossSimEnabledByPlatform`). It is not
an emergency path here, and the firewall refuses its tunnel anyway (IKE
over a cellular network with INTERNET, from a uid other than tor's).

Emergency calls lose nothing. Under Antumbra Wi-Fi calling cannot come up
at all: the ePDG tunnel needs IKE (UDP 500 and 4500) and ESP over Wi-Fi,
which the firewall refuses for every uid but tor's, whether the IMS
client sends from the phone's processor or from the modem through it
(forwarding is dropped); FW6 never opens a network with INTERNET, and
Wi-Fi has it. This phone uses Android's older emergency path (AOSP's
domain selection needs radio HAL 2.1; the hotdog has 1.5), where an
emergency call goes over Wi-Fi only when IMS is already registered over
Wi-Fi; otherwise Android switches the radio on and calls over the
cellular network. The emergency-PDN-over-Wi-Fi path without Wi-Fi calling
exists only with domain selection, and needs the same tunnel. VoLTE, and
with it the emergency bearer on LTE, is untouched.

On the CI emulator `prop_set` is `setprop` from adb's root shell, which
init also stores (the emulator is wiped at every run); the module's
scripts run there with the framework stopped, so the phone process starts
after them.

## PH3's measuring kit (MOD10)

`tests/ph3-snapshot.sh` is not in the module's zip: the owner pushes it
from the checkout and runs it as root on the phone, with the module
installed, during PH3 (`docs/install.md`, the PH3 step), once the SIM is in
Phone mode: during IMS registration, an ordinary call and a text each way,
once with the IPv6 sweep as it is and once with MOD9 on.

**Never run it during an emergency call or in the minutes after one.** The
phone process's dump it reads (the IMS registration, the carrier-privilege
rules) is heavy, and the kit cannot tell an emergency call from an
ordinary one. It skips that dump, and says so ("skipped" and why), while
the telephony registry shows emergency callback mode or its call state
cannot be read, and during any call unless `--during-call` is given:
that option is for PH3's ordinary call alone.

```sh
adb push antumbra/android/module/tests/ph3-snapshot.sh /data/local/tmp/
adb shell "su -c 'sh /data/local/tmp/ph3-snapshot.sh'" >ph3-report.txt
# with NFLOG (below), listening 2 minutes while PH3's ordinary call is made:
adb shell "su -c 'sh /data/local/tmp/ph3-snapshot.sh --listen 120 --during-call'" >ph3-report-call.txt
adb shell rm /data/local/tmp/ph3-snapshot.sh
```

It prints one report on standard output:

- the phone (Android version, build type, whether it is the emulator), the
  module's version, the firewall's state, this phone's Phone-mode gate,
  the session's choices, the NFLOG opt-in, the IMS switch (MOD9), airplane
  mode, the SIM's state, the radio and whether a call or callback mode is
  on, and whether the phone process's dump was read or skipped (and why);
- the counters of every `ANTUMBRA_` chain in the raw, mangle, nat and
  filter tables, IPv4 and IPv6 (`iptables -L -v -n`; never `-Z`);
- NFLOG: the group the rules carry, and with `--listen SECONDS` what the
  firewall refused, by rule, uid, interface in and out, protocol and port,
  and the kind of the peer (counts only);
- every `rmnet` interface (`rmnet_data*`, `rmnet_ipa0`, 464XLAT's
  `v4-rmnet_data*`): state, MTU, whether IPv6 is off, its netd network
  (`dumpsys netd`'s `Networks:`), and each address's family, kind and
  prefix length;
- every network (`dumpsys connectivity networks`): its transports, its
  interfaces (stacked ones too) and its capabilities, with IMS and EIMS
  marked and whether it has INTERNET; and the interfaces the IMS switch
  would leave IPv6 alone on (the library's own reading, `ims_ifaces`);
- the IMS registration, by MOD11's own parser (`ims_state`) of the phone
  process's dump (skipped as above);
- each data connection (APN) in the registry: its types, state, transport,
  network type, netId, the protocol it asked for (and roaming), and what it
  was given (IPv4, IPv6, both, none, from its addresses), with its
  interface;
- the apps with carrier privileges for each phone, counted by kind and
  never named (system; Welcome or the default phone or SMS app; installed
  by the person and hidden, as WEL9 refuses them; installed and not
  hidden; unknown: from `cmd package list packages -s`, `-3`, `-3 -u` and
  `cmd role get-role-holders`), with their uids by user and app id; the
  carrier service's kind; the module's live list for Welcome (the same
  `priv_state` and `priv_list`) counted the same way; and how many rules
  each source holds (the SIM's, the carrier configuration's, test
  overrides; from the phone process's dump, skipped as above);
- Qualcomm netmgrd's `nm_mdmprxy` rules and counters in every table, and
  the order of the jumps in each built-in chain with its policy (FW7);
- only with `--private-names`, a last section with the package names
  (per phone, the carrier service, the live list), headed **PRIVATE ...
  NOT FOR SHARING**, and the report's first line says so too: a carrier's
  own app names the carrier, and so the country. Off by default.

**Read only.** It changes nothing: no iptables change, no setting or
property, no `cmd phone`, nothing told to Welcome, no radio, APN or IMS
step, nothing dialled or texted, no file written; nothing reads the IMEI
(no `iphonesubinfo`). It sources the installed module's library for its
parsers and defines the library's every writer as a function that does
nothing before it reads anything. The unit tests run it against
stand-ins that log each call and check that only `-S`, `-L`, the four
dumps and the package and role lists were asked, and that the phone
process is not dumped in a call (without `--during-call`), in callback
mode or with an unreadable call state.

**Safe to share.** Every line goes through one redaction pass, an awk
program run over the whole report before it is printed (`--redact` runs it
alone over standard input, without root), and without a working awk there
is no report at all. It replaces each IPv4 and IPv6 address by its kind and
prefix length (`[IPv6 global /64]`, `[IPv4 private 10/8 /30]`,
`[IPv4 shared 100.64/10]` for carrier-grade NAT, `[IPv6 link-local]`):
carrier-assigned addresses identify the subscription; MAC addresses;
`tel:` and `sip:` URIs; quoted strings (Wi-Fi names); runs of 7 digits or
more, and numbers written in groups with a dash, a parenthesis or a
leading plus (`+1 555-123-4567`, `(555) 123-4567`, `35-209900-176148-1`)
with 7 digits or more (IMEI, IMSI, ICCID, phone numbers), so the report prints no number
that long itself (counters in iptables' short form, uids by user and app
id, the time since boot in days, hours and minutes); the values of
identifier, cell and location keys (`imei`, `imsi`, `iccid`, `msisdn`,
`number`, `mcc`, `mnc`, `ci`, `tac`, `earfcn`, `latitude`, `ssid`,
`bssid`, `mac`, ...), also with a suffix (`mMccStr`,
`mOperatorAlphaLongRaw`) and, for identifier and cell keys, after a space
(`cid 0x1a2b3c`); MCC and MNC labels (`ims.mnc260.mcc310.3gppnetwork.org`
keeps only `mnc` and `mcc`); dotted MAC addresses (`aabb.ccdd.eeff`); cell
identity blocks; decimals with 4 fractional digits or more (coordinates).
The sections themselves print only the fields named above; the pass is the
second layer, and the unit tests feed it dumps that hold each of these.
Carrier, APN and package names are not printed either (only with
`--private-names`, above).

**NFLOG.** With PH3's opt-in (`/data/adb/antumbra-nflog`, above) the
rules carry a group from the next start, and `--listen SECONDS` (1 to 600)
listens to it with Android's own `tcpdump -i nflog:GROUP`, writing to a
pipe that `od` and awk read (DLT_NFLOG: the rule's prefix, the uid, the
interfaces, the payload's protocol and port; the payload is never
printed). libpcap opens an NFLOG capture by also making nfnetlink_log
Android's default IPv4 kernel logger (`NFULNL_CFG_CMD_PF_UNBIND` and
`_PF_BIND` for AF_INET), a change, so the kit listens only when
`/proc/sys/net/netfilter/nf_log/2` already reads `nfnetlink_log`, and
otherwise says how to set it: `echo nfnetlink_log
>/proc/sys/net/netfilter/nf_log/2` as root, until the next start (nothing
on Android logs through the default logger). It does not listen to a group
that already has a listener (`/proc/net/netfilter/nfnetlink_log`).

On the CI emulator (`ci/emulator-antumbra.sh`, check `ph3_snapshot`) it
runs as above after WEL8's Phone checks, its report is kept in `logs/`
and scanned again on the host; the emulator has no IMS and no `rmnet`
interface, so this proves the mechanics only.

## Building

```sh
antumbra/android/module/build-module.sh \
    --tor TOR_OUT --dnsfilter DNSFILTER_OUT --blocklist LISTS_OUT/dnsfilter.list \
    [--abi arm64-v8a|x86_64|all] [--version V] [--out FILE] [--stage DIR] \
    [--lyrebird DIR] [--overlay-keystore FILE] [--no-overlay]
```

The inputs are the other parts' outputs: `build-tor.sh --out TOR_OUT`
(`TOR_OUT/<abi>/tor`), `dnsfilter/build.sh --out DNSFILTER_OUT`
(`DNSFILTER_OUT/<abi>/antumbra-dnsfilter`) and `fetch-lists.sh --out
LISTS_OUT` (`dnsfilter.list`, and `doh-ipv4.txt` next to it, which is
used when present). The firewall script is taken from
`../firewall/antumbra-fw` and the torrc rendered from `../tor/torrc.in`.
It needs the NDK (`ndk;28.2.13676358`, for `antumbra-run`), and for the
overlay `build-tools;36.0.0`, `platforms;android-36` and Java's `keytool`.
When the host can run it, the x86_64 filter checks the block list
(`-check-list`).

The zip holds no third-party source; `NOTICE` names the licences of the
binaries and lists inside. File times are `SOURCE_DATE_EPOCH` (else the
last commit of this folder), files are sorted and zip metadata is left
out. The overlay is signed with a new RSA key at every build unless
`--overlay-keystore` is given (PKCS#12, alias `antumbra`, password in
`$ANTUMBRA_OVERLAY_KS_PASS`); with a fixed key the zip is reproducible.

### The CI emulator (`--emulator`)

```sh
build-module.sh --emulator --zip antumbra-module-0.1.0.zip [--serial emulator-5554] [--no-restart]
build-module.sh --emulator --tor TOR_OUT --dnsfilter DNSFILTER_OUT \
    --blocklist LISTS_OUT/dnsfilter.list [--serial emulator-5554] [--no-restart]
```

Google's `default` system image has no Magisk but gives a root shell with
`adb root`. With `--zip`, this mode installs exactly the files of a built
zip (what Magisk's installer would unpack; `customize.sh` checks them
against `SHA256SUMS`). Without it, it builds the tree for the emulator's
ABI from the checkout and the other parts' outputs. The overlay is never
built for the emulator: nothing mounts `system/` there. Then it does by
hand what Magisk would do at boot, in the same order:

1. `adb root`; push the module tree; `lib/emu-install.sh` installs it as
   Magisk's installer would (it prepares `/data/adb/modules_update/antumbra`,
   sources `customize.sh` with the same functions and variables, then
   moves it to `/data/adb/modules/antumbra`);
2. `stop` (toolbox: zygote, system_server, netd, …), `post-fs-data.sh`,
   `start`: netd and the framework start again after the firewall is armed
   and over the tmpfs stores, as on a real boot (`--no-restart` skips this
   and only runs `post-fs-data.sh`);
3. `setsid sh service.sh &`, detached from adb. Without resetprop the
   property is set with `setprop`; adb's root shell runs in the `su`
   domain, which is permissive on debug builds, so init accepts it;
4. waits up to 3 minutes for `antumbra.fw.armed` and prints the module log
   and `antumbra-fw status`.

Installing Welcome and making it the device owner is the CI job's part.
The module's `customize.sh` also writes the early arm script there, which
nothing runs on the emulator.

`service.sh` writes the look (UI2) there as on the phone: the CI's
screenshots taken after the module started (status bar, quick settings,
Settings, the launcher, and Welcome where it takes the dynamic colour)
show Antumbra's palette instead of the wallpaper's.

On the emulator only, `start_dnsfilter` honours the CI's switch
`debug.antumbra.log_queries=1` (set before the install): it starts the
filter with `-debug-log-queries -status-refresh 0`, so the leak test can
list every name looked up. The switch is ignored on any other device
(`is_emulator`), so a phone never logs query names. The firewall's state by hand:
`ANTUMBRA_DIR=/data/adb/antumbra/state/module/fw sh
/data/adb/modules/antumbra/bin/antumbra-fw status`.

## Tests

All shell is POSIX sh and is checked with `shellcheck -s sh`:

```sh
cd antumbra/android/module
shellcheck -s sh -x *.sh lib/*.sh tests/*.sh tests/fakes/* META-INF/com/google/android/update-binary
```

**`tests/unit.sh`** (no root): bridge-line checks (27 cases), IPv4
addresses, provider-row parsing, control-reply parsing, JSON helpers, the
Settings list on the emulator and on the phone (13 and 14 values;
`airplane_mode_radios` never set at boot), `ports_bad()` against
`/proc/net` fixtures (owners, other uids, wildcard and IPv6 addresses,
TIME_WAIT, connected sockets, an unreadable file), and the cell radio: the
parsers against dumps in Android 16's layout (every call state, VoIP
calls, a call line in another section, missing sections, empty input, a
missing service; idle, ringing, off-hook, active, held, dialing, incoming,
disconnecting, disconnected and not-valid states on either phone, callback
mode for calls and texts, the radio states, a field missing, the incoming
number never printed), `cell_hold` (each reason, their order, 299 s held
and 300 s released, no clock), `cell_note` (the call counter up and down,
the radio switched on by something else or by the module, a call's end, an
unreadable state), `cell_decide` in each state (a step only on a look from
the same turn), and the watch turn by turn against stand-ins for Settings,
airplane mode and a restart of the phone process (with `PhoneGlobals`' and
`ServiceStateTracker`'s parts) and the dumps: every hold and its release,
a call that begins to ring between two turns, `enable_cellular_on_boot`
kept at 1 through a call, callback mode and the 5 minutes after (a restart
of the phone process then keeps the radio on, after an emergency call over
the module's switch-off and from power-on alike) and 0 again before the
switch-off, the fail-safe during a call (Wi-Fi and mobile data at once,
the cell radio and Bluetooth after it), Phone mode's switch-on (only after
Start, mobile data off first, enable then disable, both held during a
call, again after a phone-process restart, airplane mode left to the
person), nothing written once the module's files are gone, and the
shutdown reset (its order, held during a call or an unreadable state). And
the module's word to Welcome (MOD11): `telecom_state`'s classes against
Android 16-shaped Analytics entries (ordinary, emergency by `isEmergency`,
by `ecall` and `ecbm` in the entry and in a listed call's `prop=`, a
missed call with `missedReason: [emergency]` still ordinary, VoIP; unknown
for a missing entry, a missing, doubled or odd `isEmergency`, a missing
`callProperties`, an odd id, a call without `prop=`, Telecom restarted or
its analytics cleared, 101 calls with 100 entries, an unnumbered entry
appearing or present at the first look or at 100 entries; emergency before
unknown; an Android 17-shaped dump refused; a dump cut short refused:
between two entries, inside one, right after the last one, in its end line
or after the last `}` without a final newline, without the end of
Analytics, with `dumpsys`'s `DUMP TIMEOUT` line before or after it, while
a dump that ends after Analytics is still read); the scope (safety-1: a
call seen in Analytics only at one look, open, then ended with `ecall` or
`isEmergency: true` by the next: emergency, never out of scope; still
unlisted and open at the next look, with or without an emergency sign so
far: unknown, and kept; ended and ordinary: ordinary, then out of scope;
listed now: in scope; open and unlisted at three looks and more: unknown
at each, kept, then read by its entry once it is listed or ended; a kept
entry gone: unknown, then no longer kept; an open entry below `FROM` that
was not kept: unknown, kept from then on; a call listed at the last look,
not now and still open: unknown; no, two, a negative, a leading-zero, a
non-number, a digits-and-more (`1760000000000 (pending)`) or a unit (`5s`)
`endTime`: unknown; one out of scope not read; a call first counted at the
last look whose entry is gone, `FROM` above `SINCE`, not a number or of
ten digits: unknown; `FROM` 0 reads every call again; `cell_note`'s
`FROM`: 0 at the first look and after the counter went down, the last
counter otherwise, unchanged by an unreadable look; `LIVE`: a kept call
over now is a call-like event); `telecom_state17` (MOD15) against
Android 17-shaped dumps, call logs and emergency number lists (a call
listed now as on Android 16, its zone kept; an ordinary call ended with
its row in the zone: ordinary, at that look and the next, then out of
scope; one that began and ended between two looks: ordinary; an emergency
call not logged, the default: unknown, the call log not read; one logged
by a carrier setting, its number `112`, `+112`, `1-1-2`, `00112` or `911`
on the list: unknown; a number that is none (empty, `NULL`, a SIP
address): unknown; a row a few seconds or more outside the zone, a row
that ends after the look, two rows: unknown; an unreadable, empty,
doubled or cut list: unknown; a call log cut, with an error, an odd row,
a row after its end, a broken line: unknown; a record with `LOG_CALL`
twice, with `SKIP_CALL_LOG` too, with neither, or not ended: unknown,
the last kept in `LIVE`; no zone (first look, no clock, the clock set
back), two calls at one look, a number without a record, a record twice,
an unnumbered record, Telecom restarted: unknown; the dump cut, with a
line after its end, `DUMP TIMEOUT`, without CallsManager, `mCalls` or the
event log, with Analytics: refused; Android 16's parser refuses Android
17's dump and the other way round; no phone number in the output;
`cell_look` and `cell_note` on API 37 and 36); `phone_proc` itself on this host's
processes (through a stand-in `toybox pidof`: a running process's pid and
start time, a name with `) ` in it, two processes, none, an odd answer,
a name `/proc` has (`self`), and the process gone before its stat is
read, with nothing on standard error); the words over time (ordinary in Phone mode, emergency and unknown
each until 5 minutes after the look after the last sign, then `none`, and
nothing kept afterwards; callback mode, the radio switched on by something
else or by the module, a call in the registry only, no clock, callback
mode unreadable and then readable again; emergency before unknown before
ordinary; android-1 (a): a call outside Phone mode reads unknown under
each of its conditions (not started, a session without Phone mode, the
fail-safe waiting or done, the switch-on not done), during it and for 5
minutes after it, while an emergency call there still reads emergency;
(b): callback mode followed by a longer call stays emergency, and a doubt
followed by a 6-minute call stays unknown, until 5 minutes after the look
that saw the call end, then `none`, never `ordinary`, and an expired doubt
is not renewed, also when no look came between (cell_note forgets first);
(c): the phone process restarted (another pid, or the same pid with
another start time) or not running reads unknown for 5 minutes, while its
first reading of the boot does not; a restart is no call-like event (one
200 s after the radio came on does not hold the radio past that
switch-on's 5 minutes); and a restart followed by a 6-minute call stays
unknown until 5 minutes after it); `welcome_tell` (the exact arguments,
only Welcome's exact answer counts); `cell_tell` turn by turn (one `none`
at the first turn; outside Phone mode an ordinary call and a VoIP call:
unknown, told once, then `none`, never `ordinary`; in Phone mode an
ordinary call: one word during it, a word after each look from the look
that saw its end, `none` 5 minutes later and nothing but `none` after it;
an emergency call: a word after each look, its end moving on; safety-1 in
the watch: a call seen in Analytics only, then flagged and ended:
emergency; still open and unlisted at the next look: unknown, and never
ordinary afterwards; open and unlisted for 16 looks, then listed, flagged
`ecall` and ended between two looks: emergency, 5 minutes from the look
that read the end, an ordinary call 260 s later still emergency, never
ordinary; the same turn by turn, with the call in the registry while
listed and an ordinary call after it between two looks too; a call dropped
before Telecom listed it: unknown 10 minutes later and after an ordinary
call; (c) in the watch: a restarted phone process unknown with no radio
step and nothing logged, a 6-minute call after it never ordinary, a
missing process and MOD6's stand-in restart unknown; emergency with its
end; unknown told once; nothing sent while Welcome is not the device
owner; a refusing Welcome asked 3 times in 600 s, at once for a word of
another kind and after each look for an emergency word, the refusal and
the recovery logged once each, no word in the log; unknown, never
ordinary, for Telecom's dump cut before its newest entry right after an
ordinary call, and for 5 minutes, then `none`, after a call in the
registry that Telecom does not list, airplane mode switched off by
something else with the radio still off, and the time since boot readable
again; callback mode, then airplane mode switched off by something else:
emergency until 5 minutes after that); that `service.sh` looks, tells
Welcome and then checks the ports, one line after the other; `ims_state`
(WWAN, WLAN, no or another last log line, 0 and 1, two phones, Android
17's emergency line; refused: no state line, two, an odd state, no
`ImsPhone` block, the service missing, empty input) and `ims_step` (only
in Phone mode after Start and the switch-on, never during a hold, at most
every 300 s, unknown when unreadable), and the IMS reading going with the
word. And WEL8: `cell_gate_owner_ok` itself on this host's files (root's
with each mode, group or others able to write, another owner, no file);
`cell_gate` (no file, `phone` with and without a newline, `data` on a
phone and on the emulator, the first line only; off for `PHONE`, `Phone`,
`phone data`, spaces, CR, empty lines, `off`, `calls`, a link, a
directory, another owner); `install.md`'s three commands for the gate
(write, check, delete) run through a stand-in `adb shell`, which joins
its arguments as the real one does, a phone shell that cannot reach
`/data/adb` and a stand-in `su -c` that can: the file written 0600 saying
`phone` and read as the gate, then deleted, while the form with the
redirection outside `su`'s one argument writes nothing; `cell_effective` for all 27 mixes of the
choice, the gate at Start and the gate now; the watch turn by turn per
session: calls and texts without the gate (the radio never on; the gate
raised during the session changes nothing), with it (on at Start only;
the gate removed: off at the next look, or 5 minutes after a call; the
gate removed, then written again: still off for the session),
mobile data (on only after the switch-on with the radio read on, the
firewall live and no fail-safe, once; again after a SIM's change, not held
by a call, and after airplane mode off by the person; the gate lowered to
`phone`: off at once, the radio kept on), mobile data switched on in
Settings in sessions without it (off again, logged; nothing read while
the radio reads off), MOD11's `ordinary` in a mobile-data session and IMS
off once the gate is taken away; `cell_offer_tell` turn by turn (the exact
arguments; the first turn; every 300 s; a new session ID; a gate change,
`data` on a phone read as `phone`; Start; the radio on; `off` while
Welcome's row is read without the `cell` column; nothing while Welcome is
not the device owner; a refusal tried again after 30, 60, 120,
240 and then every 300 s, logged once, the recovery logged once, no word
in the log; `status_write` holding none of it); `session_cell` and
`session_read` cut out of `service.sh` (each value, `data` with
`offline` refused, the row after another line on standard error, an
older Welcome's `Unknown column: cell` read without the column only from
the device owner and logged once, its row with a new `session_id` before
Start asked again with the column, the gate told as `off` meanwhile, any
other answer still waiting, the choice and the gate latched and written to
the root-only record). And MOD7: `ims_off` with Magisk's resetprop and
with setprop (the emulator) on LineageOS's 1s, on none, on per-slot forms
(volte's untouched), again in the same boot (nothing done, the first
record kept), after a stored 1 came back, and with a set that does not
take; `ims_off_restore` (values, none removed, forged record lines naming
volte or another property, or with another value, skipped); never
`resetprop -p`, and no module script naming `volte_avail_ovr` outside a
comment; `service.sh`'s `ims_guard` cut out of it (nothing due, nothing
done; a 1 written during a call, in callback mode, in the 5 minutes after
a call or with the call state not read left until the hold ends, the
hold logged once, then written back with `resetprop -n` and no record;
no time since boot: left). And MOD10: `priv_state` and `priv_list` against
registry dumps (names in clear and hidden, two phones, packages of a uid's
app id from `packages.list`, another user's uid, `packages.list`
unreadable, each malformed line, a phone without the line, two lines, more
than 200 packages; the number, the cell and the local logs never read);
`priv_step` and `priv_tell` turn by turn (read at the first turn and every
300 s, 15 s after a SIM change, within 45 s of an install; told only on a
change or a new Welcome process with a list; nothing during a call,
callback mode, the 5 minutes after or an unreadable call state; not while
Welcome is not the device owner; a refusal retried after 300 s or at once
on a change, logged once; an unreadable dump logged once, the list kept;
no package in the log); `nflog_group` and `fw` (only `apply` gets the
group; every value it refuses); and the kit: its redaction pass on each
kind of identifier and address (and on lines it must leave alone), the
NFLOG summary of a capture built byte by byte, and the whole kit over
stand-ins for Android's tools and files (every section, nothing written,
only reads asked, no identifier in the report; `--listen` only with
nfnetlink_log already the default logger and the group free), with the
host's awk and with busybox's; the look (UI2): the JSON written and its
seed equal to Welcome's `SEED`, user numbers accepted and refused, which
values are written, left as Antumbra's or kept (a preset, a font or shape
key, no JSON object), the real command lines (`cmd activity
get-current-user`, `settings --user N get|put secure`), and `look_step`
turn by turn (once per user, a new foreground user, an unreadable one,
three tries 30 s apart on a failed read or write and then nothing, one
log line without the value); UI5 part 4: LineageOS's switches over a
stand-in for LineageSettingsProvider (written and read back when it
answers, a person's 2 kept, three tries then one line when it does not,
nothing asked and one line without `ro.lineage.version`, the real
`content call` lines), and the auto reboot: `ar_limit` (the file's hours,
0, leading zeros, anything else), `ar_lock_state` on TrustManagerService's
dump layout (the user in front, two "current" lines, safe mode, another
layout), `ar_decide` (below and at the limit, unlocked, unknown, 0 hours,
the clock below the start, a call, callback mode, an unreadable call
state, 299 and 300 s after a call, an emergency sign, a doubt, the
property, a stale look) and `ar_step` turn by turn (the reason logged
before the restart, an unlock or an unknown reading starting the time
again, 0 hours never, a hold logged once, a stale look asked again, a
refused restart). Under
`sh`, dash, busybox and mksh (`MKSH=` names Android's).

**`tests/e2e-host.sh`** (root, Linux): the module's real scripts with the
real firewall, tor, DNS filter and `antumbra-run`, without Android. Each
scenario gets mount, network and PID namespaces and a chroot into an
overlay of the host whose upper layer holds `/system/bin` (Android 16's
toybox and mksh built for the host, the host's `iptables-legacy` and `ip`,
and the stand-ins in `tests/fakes` for `getprop`, `setprop`, `resetprop`,
`settings`, `cmd`, `content` and `dumpsys`), a Wi-Fi store and a lease
database "on flash", and the staged module. The stand-ins for `dumpsys`
and `cmd` play Telecom (with Analytics entries in Android 16's layout), the
telephony registry and airplane mode (with the phone process's part:
`cell_on`, `enable_cellular_on_boot`, the radio) from files the test
writes, and `dumpsys trust` (user 0 unlocked, unless the test writes
another dump: the auto reboot never fires there); the stand-in for `content` also plays Welcome's provider taking
the module's two words (`content call`, recorded), or refusing them
(counted), or, with `welcome-old`, playing a Welcome from before WEL8 (no
`cell` column: "Unknown column: cell" on standard error; `module_cell`:
"Unknown method"); `cmd phone data enable` sets the default data SIM's
`mobile_data<subId>`, and the phone process's dump comes from a file; a
copy of `sleep` named `com.android.phone` stands in for the phone process
(toybox `pidof` finds it by name; the test restarts it); and a file
bound over `/proc/uptime` (rewritten
every second: the real time since boot plus a skew) lets the test move the
module's clock past the 5-minute holds; production code has no test hook.
The module's scripts run with umask 0. It
installs the module through `emu-install.sh` (so `customize.sh` runs),
then runs the early arm script, `post-fs-data.sh` and `service.sh` and
checks, among other things: modes despite umask 0; the arm set and that
root cannot send while armed; the runtime tmpfs, owners and modes; the
Wi-Fi and lease stores on tmpfs and their flash copies deleted; the
property equal to the live hash and published only through `resetprop -n`;
Wi-Fi calling and video calling off after `post-fs-data.sh` (wfc and vt
0, volte still 1, the values found recorded; under busybox set with
`resetprop -n`, never `-p`, volte never named);
tor and the filter with their uids, no capabilities, `no_new_privs` and
group 3003; `status.json` (without session ID or tor mode) and the
filter's status page as an app sees them; an app's DNS for a tracker
answered NXDOMAIN through the firewall's redirect, and other DNS failing
closed while tor is offline; other UDP refused; no Settings before the
framework is up, all of them after (the cell radio's among them, and
`enable_cellular_on_boot=0` already at installation; each key recorded
once); in every scenario
the list narrowed to the cell radio, the session's `cell=` and `gate=` in
the session record, outside `phone` and `data` no switch-on of the radio
or mobile data by the module and no gate file appearing; the module's
word to Welcome (MOD11) told through the provider only, with its six
fields and nothing else, never `ordinary` outside the `phone` scenario
(outside Phone mode every call reads `unknown`), and never in
`status.json`, a file or the module's log (one `none` in scenarios
without a call); the word on the cell radio (WEL8) with its five fields
only, never in `status.json` or the log; and per scenario:

| Scenario | Shell | Checks |
|---|---|---|
| `bridges` | busybox, standalone | plain bridges and the network reach tor (`GETCONF`), tor holds 9040; MAC "keep"; no bridge line in the log; the word on the cell radio before Start (`gate off`, `cell none`) and after it (`cell off`); a restarted Welcome is ignored; tor killed → restarted with the session; filter killed → restarted and blocking; firewall rule deleted → reloaded and property re-published; shutdown → MAC randomization back to 1 |
| `direct` | mksh, LineageOS hotdog properties | a Welcome from before WEL8: Start read without the `cell` column, logged once, the radio off; `module_cell` refused, logged once, tried again less and less often, never taken; mobile data off for every SIM (`mobile_data`, `mobile_data1-3`, `cmd phone data disable`); an app (uid 10200) binds `127.0.0.1:9040` before Start → armed, property removed, status names port and uid, another app's TCP not passed on, the squatter accepts nothing, Start does not switch tor's network on; port free → live again, network on, tor holds 9040; `restricted_networking_mode=1`; a 1 written for `persist.dbg.wfc_avail_ovr` after post-fs-data, with no call → 0 again within 45 s, logged, volte untouched, the record still post-fs-data.sh's |
| `offline` | mksh | an update over a record made before the cell radio work: the old record kept and the three keys it lacked added; calls and texts chosen without the gate (every phone as installed): logged, the word says `cell off`, the radio never on; network stays off; mobile data stored off on the emulator too; an app binds `127.0.0.1:5335` while the filter restarts → armed, status names it, no query reaches it; port free → filter back, live, blocking; the gate written during the session: seen, nothing switched; `uninstall.sh` during boot leaves the restore script; while Android runs it stops `service.sh` and puts the Settings back at once (the first installation's values; the radio list, `enable_cellular_on_boot` and `mobile_data_always_on` included), nothing writes them again, the restore script deletes itself, and the early arm script and the gate are deleted; Wi-Fi calling's properties left alone during boot, put back while Android runs (wfc's 1, vt's none removed, volte untouched) |
| `pt` | busybox | obfs4 without lyrebird: refused, network off, reason in status; during an active call on the cell radio, iptables broken → firewall `open`, property removed, Wi-Fi and mobile data off at once, status says the rest follows (not why); no airplane mode and no Bluetooth off during the call or 270 s after it; 5 minutes after it both, status says so; repaired → live; shutdown → `cell_on 1` and `airplane_mode_on 0` stored, no airplane-mode command |
| `badbridges` | mksh | Start while another package is the device owner → ignored, reason in status; with Welcome as device owner, a quote in a bridge line: refused, network off |
| `cell` | busybox, LineageOS hotdog properties | the cell radio switched on by something else and off again by the module, after each hold, each shown held after the clock is moved on and released 5 minutes after it ends: a switch-on with airplane mode off (an emergency text, or the emergency path); airplane mode switched off by the person (mobile data off again at once); a ringing, an active and a held call; callback mode from the property, and for calls and texts from the registry; an unreadable state; a call seen only by Telecom's call counter; an emergency call seen only by its entry; `enable_cellular_on_boot` stored 1 while a hold lasts and written 0 before the switch-off; the module's word at each step: `none` at the first turn, `unknown` for a switch-on by something else, an unreadable state, Telecom's dump cut before its newest entry right after an ordinary call, and every call (a ringing, active and held call, a call seen only by the counter, a VoIP call with no earlier doubt: outside Phone mode, never `ordinary`), `emergency` with its end for callback mode and the emergency calls (read again at the next look), then exactly one `none` 5 minutes after the look after the end; the cut dump refused (logged as unreadable, then readable again with the whole dump); the stand-in phone process restarted: `unknown`, one `none` 5 minutes later, and with the radio on, a restart 200 s after the switch-on holds nothing (off 5 minutes after the switch-on); Welcome refusing an emergency word: logged, tried again at the next looks, and taken again; Welcome refusing another word: tried once, not again after each look, taken again at the first try 300 s later; shutdown during a call leaves airplane mode as it is |
| `phone` | mksh, LineageOS hotdog properties | WEL8's calls and texts with no Internet, the gate file saying `data` (read as `phone` on a phone until FW9 and CI12): the word says so before Start; nothing switched before Start (D12); at Start the record says `cell=phone gate=phone`, mobile data off, then airplane mode enable and disable, the radio on, the word `cell phone radio on`; IMS read from a stand-in phone-process dump (`ims=cell`, the VoLTE line); an ordinary call reads `ordinary` (MOD11 in Phone mode, the first e2e coverage of it) and stays so after it ends, holding nothing; mobile data switched on "in Settings": off again at the next look, logged; the gate removed right after the call: held 5 minutes after the call, then off, IMS `off` again; the gate written again in the same session: the word says `cell off`, and after airplane mode off by the person the radio goes off again after the hold (the lower gate holds until the next start); shutdown stores the radio and mobile data off |
| `data` | busybox | WEL8's mobile data through Tor on the emulator (gate `data`): an offline row asking for mobile data refused (still waiting); tor directly with `cell=data`: the radio on at Start, then `cmd phone data enable` after the switch-on's own mobile data off, over the live firewall, the default SIM's `mobile_data1=1`, tor's network on, the word `cell data radio on`; airplane mode on and off by the person: mobile data off, then on again; the gate lowered to `phone`: mobile data off at once, the radio kept on, not switched on again, the word `cell phone`; shutdown stores mobile data off and does not switch it on again |

```sh
sudo tests/e2e-host.sh --tor-bin WORK/x86_64/tor-hostcheck \
    --dnsfilter-bin DNSFILTER_OUT/x86_64/antumbra-dnsfilter --blocklist LISTS_OUT/dnsfilter.list \
    --toybox TOYBOX --mksh MKSH --busybox BUSYBOX
```

`tor-hostcheck` is the static copy `build-tor.sh` leaves in its work
directory. `tests/build-test-tools.sh --out TOOLS` builds the three shell
tools from pinned sources:

| Tool | Source | Pin | Build |
|---|---|---|---|
| toybox | AOSP `external/toybox`, `android16-release` | commit `e21e76d30fa15996188b79affbc25cfd0c13deff` (checked by git) | `make defconfig`, plus `CONFIG_TR=y`, which Android's device build has |
| mksh | AOSP `external/mksh`, `android16-release` | commit `103f7c36340298f42cee2f0fe7101a93a01a14e7` | `Build.sh -r` |
| busybox | busybox.net 1.37.0 | SHA-256 `3311dff32e746499f4df0d5df04d7eb396382d7e108bb9250e7b519b837043a4`; signature by `C9E9 416F 76E6 10DB D09D 040F 47B7 0C55 ACC9 965B` (Denys Vlasenko) | `make defconfig`, plus `FEATURE_SH_STANDALONE` and `FEATURE_PREFER_APPLETS` (as Magisk runs its scripts), without `tc` |

If the kernel has no legacy IPv6 tables, IPv6 uses `ip6tables-nft`; if it
boots with `ipv6.disable=1`, the IPv6 sysctl checks are skipped and say so.

In CI the module job runs `tests/unit.sh` only so far; shellcheck and this
test need the workflow's steps (the CI part's file): `shellcheck -s sh -x`
as above, `tests/build-test-tools.sh` (cached by its pins), and
`sudo tests/e2e-host.sh` with tor's `tor-hostcheck` and the filter's
x86_64 binary from the earlier jobs.

The sandbox enters Phone mode only in `phone` and `data`, through the
same gate file a phone has (production code has no test hook): the second
reading of each call (Telecom's call list printed before its entry), a
call kept in scope while its entry is open and it is not listed, and a
later call renewing an earlier sign or doubt are shown by the unit tests
only.

What these tests cannot show is Android: SELinux, netd, Magisk's timing,
Welcome, Wi-Fi and the overlay. The emulator job covers part of that; the
phone the rest.

## Known gaps

**Confinement**
- tor and the filter run in Magisk's `magisk` SELinux domain. Only their
  uid, the missing capabilities, `no_new_privs` and the firewall confine
  them; SELinux does not. A domain of their own via `sepolicy.rule` needs a
  Magisk-rooted emulator to be tested before it goes on the phone.
- A process in that domain can still ask Magisk for root; Magisk then
  asks the person in the Magisk app. Welcome is meant to hide the Magisk
  app outside updates (pivot checks); the module does not enforce it.
- `status.json` can be rewritten by tor's uid (display only, as above).
- The firewall keeps its lock and recorded hash in a root-only directory
  of its own (`$ANTUMBRA_DIR/state/fw`); the module points `ANTUMBRA_DIR`
  at `state/module/fw`, so they end up in `state/module/fw/state/fw`, and
  anything that asks `antumbra-fw status` by hand (CI included) passes the
  same `ANTUMBRA_DIR`.

**Amnesia**
- Installing the module deletes every saved Wi-Fi network at the next
  boot.
- User 0's credential-encrypted Wi-Fi store
  (`/data/misc_ce/0/apexdata/com.android.wifi`) is still locked at
  post-fs-data and is not covered. It holds networks added without
  "share", the network suggestions apps had approved, and user 0's
  Passpoint configurations; they stay on flash, so "a start without the
  module has no network to join" holds for the shared store only. Covering
  it from `service.sh` as soon as user 0 is unlocked
  (`sys.user.0.ce_available`) races Wi-Fi's own read of it at unlock; the
  timing has to be measured on the phone first (design W8).
- On the first boot after installation, NetworkStack's data directory may
  not exist yet; its lease memory is then written to flash in that boot
  and deleted at the next.
- The lease memory is not cleared when the MAC address changes within a
  session.
- Not covered yet (design W8): DropBox, tombstones, ANR traces,
  graphicsstats, netstats, batterystats, procstats, Bluetooth pairings,
  `/data/vendor/*` (modem dumps, Wi-Fi Direct groups, location, time),
  Persistent-user metadata.
- Settings.Global values are stored by Android, so they persist by
  design (they are the fail-safe for a boot without the module). A
  session's own changes (`non_persistent_mac_randomization_force_enabled=0`
  for MAC "keep", mobile data switched on) are undone at shutdown only on
  a clean shutdown that leaves `service.sh` a moment (best effort); after a
  crash or a forced power-off, a start without the module keeps them.
  Welcome resetting them at `ACTION_SHUTDOWN` would add a second chance
  (Welcome's part).

**Network**
- Without the module (Magisk Safe Mode, an update without the Magisk
  step) there is no firewall. What remains is the RAM-only Wi-Fi store
  (nothing shared to join), the stored Settings (the cellular radio off
  from power-on, mobile data off for the SIMs Android knew), and Welcome's
  check of `antumbra.fw.armed`. A network joined by hand, or a SIM once
  its radio is switched on (airplane mode switched on and off, or an
  emergency call) when it is one Android has never seen (mobile data on
  by default) or one whose mobile data was switched on in a session that
  ended without a clean shutdown, then connects in the clear. With the
  module only disabled (`disable` flag), the early arm script keeps the
  network closed.
- The port check runs at every turn of the loop (2 to 5 s), and again
  right after a turn's look at the cell radio and the word to Welcome
  (MOD11), which together can take up to 8 s (two dumps of a slow
  service) and 10 s more (`content call`, plus `cmd device_policy`, which
  has no bound of its own); in between, a
  squatter on 5335 can receive DNS queries (it cannot answer them, and
  nothing leaves) and one on 9040 SYNs. On the phone, Android's mDNS
  (system_server, uid 1000) on 5335 before the filter would count as a
  squatter too: the firewall then stays armed, with the reason in the
  status (closed, not open).
- If the firewall cannot even be armed, Wi-Fi and mobile data go off at
  once, the cellular radio and Bluetooth only when no call holds them (up
  to 5 minutes after a call, and never while the call state cannot be
  read); they stay off after the firewall comes back, until the person
  switches them on (the cellular radio then goes off again after the
  holds, unless the session is in Phone mode).
- Apps with their own tor (Tor Browser, Briar, OnionShare) cannot
  connect in v0: the module writes no exemptions (`fw-exempt.conf`,
  `fw-relays.conf`), so their tor is redirected into the system tor, and
  Tor refuses Tor over Tor. Design W9.
- Pluggable transports: lyrebird is not built yet, so obfs4, webtunnel
  and meek_lite bridges are refused; only plain bridges work. Snowflake is
  never accepted. Plain bridges must have IPv4 addresses.
- Network time is pointed at 127.0.0.1 and therefore off; there is no
  time over Tor yet. tor needs a roughly correct clock.
- `admin`, `unsafe_browser` and `persistent` from Welcome are not used
  yet; captive-portal detection stays off.
- IPv6: between NetworkStack switching IPv6 on and the guard switching it
  off (events, at most 10 s), the interface has IPv6 on. The firewall
  drops all IPv6 on it meanwhile, router advertisements included, so no
  global address is assigned; a link-local one can exist briefly. With
  PH3's IMS switch on, the sweep waits for the connectivity dump (at most
  4 s, and 2 s more when it was read just before), and an IMS interface
  switched off before its network shows in the dump stays off until
  Android switches IPv6 on there again.
- The filter must bind `127.0.0.1:5335` before any other uid. It starts
  first in `service.sh`, but after zygote; if another uid holds the port,
  DNS stays off and the firewall stays armed (closed, not open).
- The overlay works only where Magisk (or KernelSU) mounts `system/`: not
  on the CI emulator, whose Google-built resources package is also named
  differently (`com.google.android.connectivity.resources`). Untested on
  the phone.
- The DHCP vendor class (`android-dhcp-16`), probes for hidden networks,
  Bluetooth, NFC, location and ADB/rooted debugging (`ro.debuggable`) are
  left to Welcome's policies or Stage 2.
- `download_mode=0` is the run-time switch for Qualcomm's crash dumps; it
  is [likely] effective and must be checked with a forced panic on the
  phone. EDL stays reachable.
- Every app can read `antumbra.fw.armed` (that is how Welcome reads it),
  so an app can tell that Antumbra runs.

**The cell radio**
- After anything else switches the radio on (the person with airplane
  mode, an emergency call or text), it stays on for at least 5 minutes,
  and while a call or callback mode lasts; the person can switch it on
  with airplane mode in any session (it goes off again after the holds).
- The holds read `dumpsys` layouts (Telecom's `mCalls` and Analytics, the
  telephony registry). If Android changes them, the module holds as if in
  a call and stops switching the radio off at run time, and keeps
  `enable_cellular_on_boot=1` for the session, so a restart of the phone
  process switches the radio on; it is still off from power-on after a
  clean shutdown. A dump cut short reads the same way: Telecom's counts
  only up to the end of Analytics (`Hardware Version:`) and never once
  `dumpsys` says it gave up (3 s), so a phone whose Telecom dump always
  takes longer would hold for the whole boot. The layouts were read in
  Android 16's source; the CI emulator (Android 16) read its own dumps
  with them in runs 20 and 21 (no call: "0 0 - - 0", the registry "0 0
  on", IMS "none"); the job's `module_parsers` fails since run 21 unless
  those parts are exactly what the emulator should show, and warns while
  only the phone process part, new since, is not `phone=yes` (until it has
  passed on CI once). No call has been parsed on a device yet. **Android
  17 (LineageOS 24.0, OS1) prints no Analytics**
  (`TelecomServiceImpl.dump` on `android17-release`): there the module
  reads the event log, the call log and the registry's emergency number
  list instead (MOD15, above in "The module's word to Welcome: the last
  calls"). Those layouts were read in `android17-release`'s source
  (`Call.getDescription`, `EventManager`, `CallLogManager`,
  `TelephonyRegistry`, `EmergencyNumber.toString`) and tested on
  stand-ins only: no Android 17 dump, call log or `content` answer has
  been seen yet (CI16 on the emulator, PH3 on the phone).
- **Phone mode (WEL8) has run only in the sandbox and, from its first run
  on, on the emulator** (calls and texts, the gate written as root). On a
  phone it waits for the gate, which PH3 writes; until then nothing on
  the phone switches the radio or mobile data on for a session. Not seen
  on a device yet: IMS registering under the firewall, the VoLTE line's
  readings, `cmd phone data enable` on the hotdog's two slots, the APN's
  protocol and tor over mobile data (PH3, FW9, CI12). On Android 17 (OS1)
  the registry's radio line was read in the source again; `cmd phone data
  enable` was not.
- A mobile-data session that ends in a crash or a power loss leaves the
  default SIM's `mobile_data<subId>=1` stored: the next start has the
  radio off from power-on and the module writes 0 once the framework
  answers, but a start without the module would connect that SIM once
  something switches the radio on (design section 7.3). Reachable only
  where the gate allows `data`: the emulator, until FW9 and CI12.
- In a mobile-data session only the default data SIM's mobile data is
  switched on, and the module does not check the other SIM's: one the
  person switches on there stays on until the session ends (its traffic,
  like everything else's, is held to tor by the firewall).
- Mobile data switched on in a session without it is switched off at the
  next look, so for up to 10 s (60 s while the radio reads off: then it
  cannot connect anyway); the firewall holds that traffic to tor
  meanwhile.
- The gate is read at every turn, but a raised gate counts only from the
  next start, and Welcome learns a change at the module's next word (the
  next turn): a choice offered before Start can still be refused at Start
  (Welcome checks again, and says so), never carried out above the gate.

**The module's word to Welcome (MOD11)**
- Nothing relaxes outside Phone mode, which the gate keeps off on every
  phone until PH3: outside it every call reads `unknown` (the cell radio
  is off there, so a carrier call is an emergency call, a Wi-Fi call or
  follows a switch-on by something else, and the dump cannot tell a
  carrier call from a VoIP call at every moment), and Quick power off
  waits after every call, as before MOD11. MOD7 switches Wi-Fi calling
  off, but the module cannot see that the phone's closed IMS service
  honours it, so a Wi-Fi call stays one of the calls it cannot tell
  apart; this gap stays true with MOD7. Before
  the gate is written on the phone, PH3 must check there that the phone
  process is found (`phone=yes`; the emulator job read it in run 22), and
  that a real call's entry (`endTime`, `isEmergency`) and the IMS word
  read as expected.
- A call Telecom drops before listing it (no account to place it) keeps
  `endTime: 0`: in Phone mode the word then stays `unknown` while Telecom
  keeps that entry (its last 100 calls), so Quick power off waits after
  every call until then (the safe side).
- On Android 17 (MOD15), what the call log cannot show: a row another
  app with `WRITE_CALL_LOG` (a dialer) writes or deletes; a row that
  Telecom writes after the look that reads the call ended (the write is
  asynchronous: that call reads unknown, the safe side); `ecall` that the
  network sets after the last look that listed the call (Android 16 reads
  it in the analytics entry; the end of an emergency call identified only
  then is not seen as one); a forged line in Telecom's event log (an
  event's text with a line break is indented as an event; a record twice
  reads unknown). A call whose row starts with its connect time (a
  carrier's missed-call text, earlier than the call's creation) and every
  call while the clock is set back read unknown. `content` as root on the
  call log, the registry's list, `/system/bin/awk` (BWK awk; the tests run
  the host's awk and busybox's) and the dumps' layouts must be checked on
  the Android 17 emulator and the phone.
- An emergency text without callback mode is not seen as such (outside
  Phone mode it reads unknown, because the radio comes on; in Phone mode
  the radio is on already). In Phone mode, after an ordinary call, a
  fresh `ordinary` word then lets Quick power off go although such a text
  was sent since;
  without any call before, it goes today too. The registry's
  `mOutgoingSmsEmergencyNumber` could show it, at the price of a boot-long
  copy.
- In Phone mode, what the module cannot see of Telecom's own emergency
  check (`TelephonyManager.isEmergencyNumber`, asked of the phone
  process): a binder call from Telecom to a live phone process that fails
  without the process restarting (the phone process out of binder buffer
  space, which an app flooding it could cause): Telecom records false,
  Telephony places an emergency call, and such a call reads ordinary
  unless callback mode or the network's `ecall` shows it; a candidate
  detector is the binder driver's failed-transaction log (PH3). Also
  Android's emergency-number list changing in the second between
  Telecom's check and Telephony's (a network list arriving then), and a
  restart of the phone process before the module's first look of the boot
  (Phone mode starts only after Start, many looks later). A number that
  the network treats as an emergency number without telling the phone,
  and that is not on Android's list, is no Android emergency call either
  (no callback mode).
- Telecom writes an entry's fields without the lock its dump takes: a
  dump racing a call's disconnect could, for microseconds, show the end
  before the call's last property (`ecall`). One more reading of every
  newly ended call would close it.
- A call still connecting (the radio being switched on for an emergency
  call) before the audio mode changes is not seen by Welcome, as before.
  Within 5 minutes after an ordinary call Welcome used to wait anyway; in
  Phone mode it now waits for such a call once the module's next look has
  seen it (about 10 s; if the module stopped, once the last word is 30 s
  old).
- Sessions in throwaway users (AM1): the module tells user 0's Welcome;
  Quick power off in another user gets no word and waits as before.
- Welcome's own record of a call is lost when its process restarts, as
  before; an `emergency` word brings that case back, other words do not.
- Right after a call ends, the first word may come from a look before the
  end: Quick power off waits until the next look (about 10 s), with the
  usual text.
- The dump of the phone process for IMS is large and is served by its main
  thread; it is taken only outside holds and at most every 5 minutes, and
  its cost on the phone is not measured (PH3).
- `enable_cellular_on_boot=1` while a hold lasts: a crash or a forced
  power-off then (during a call, callback mode or the 5 minutes after,
  also in Phone mode after any call) skips the shutdown's 0, and the next
  start has the radio on before Start (against D12 in that case), until
  the watch switches it off after the 5-minute rule; on a start without
  the module, for that whole boot. A clean shutdown or restart during a
  hold stores 0 like any other: the next start has the radio off, and a
  callback reaches the phone only once it is on again (Phone mode's
  Start); an emergency call still switches it on. Welcome's Quick power
  off waits during a call, callback mode and the 5 minutes after (after a
  call the module's word shows to be ordinary, only until that word comes;
  MOD11); the system's power menu does not.
- A crash or forced power-off while airplane mode is on (the module's
  run-time switch-off) skips the shutdown reset: the next start has
  airplane mode on and Wi-Fi's copy with it, so Welcome cannot switch
  Wi-Fi; switch it on in Quick Settings for that boot. The same follows a
  shutdown during a call with airplane mode on.
- A SIM Android has never seen starts with mobile data on until the
  module writes its key (at the SIM's state change, at most a few seconds;
  before Phone mode's switch-on in any case). If the radio comes on before
  that without the module (the emergency path, or airplane mode switched
  by the person), that SIM's data can come up meanwhile, through the
  firewall. `resetprop -n ro.com.android.mobiledata false` at post-fs-data
  would make "off" the default for such a SIM; not done (a decision for
  the lead).
- With the radio off since power-on, the emergency numbers beyond the ones
  Android always knows depend on the network country, which the radio has
  not seen (PH4).
- Installed from recovery, the first start has the radio on (no
  `enable_cellular_on_boot=0` yet) until the watch switches it off, after
  the 5-minute rule.
- Uninstalling leaves the radio off until the next start (or airplane mode
  switched on and off).
- Wi-Fi calling and video calling off (MOD7) is read from source: that
  the phone's closed IMS service (Qualcomm's) follows the capability
  Telephony sets, and that Settings shows neither with the real SIM, is
  checked on the phone (PH3). On the CI emulator there is no IMS service:
  its check shows the properties and an empty Wi-Fi calling screen, not
  the vendor's behaviour.

**Operations**
- Logs are in RAM: a failed boot's log is gone after the next start.
- `content query` starts a Java process each time Welcome's provider is
  asked: every 2 seconds for the first 3 minutes after the framework
  answers, then every 5 until Start (so a late Start takes up to about 6
  seconds to reach tor). A signal from Welcome that root can wait for
  would remove the polling.
- Each word to Welcome (MOD11) is one `cmd device_policy list-owners` and
  one `content call`, each a Java start (the call took about 0.12 s on the
  CI emulator in run 20; several times that on a phone). It is told once
  at the first turn and once per change of the word; outside Phone mode a
  call costs two or three (`unknown`, then `none`); in Phone mode, after
  each look (every 10 s) while the word is `ordinary` outside a call or
  `emergency`, about 30 in the 5 minutes after a call, and during a call
  only when it changes (an emergency word after each look); every 5
  minutes with an IMS reading; while Welcome does not take the word, one
  try every 5 minutes (12 an hour), and at once for an emergency word or a
  word of another kind. Each look also starts one `toybox pidof` and reads
  one `/proc` file (the phone process).
- The live list (MOD10) costs one native `dumpsys telephony.registry`
  every 5 minutes and 15 s after a SIM change or an install, a `stat` of
  `packages.list` every 30 s and a `toybox pidof` per read; a `content
  call` (a Java start) only when the list changes, which with no app
  privileged is never.
- tor's circuits (UI5's `module_circuits`) cost, while tor is connected,
  one control-socket read (`torctl`, as tor's uid) and one `cmd
  device_policy list-owners` every 30 s, and a `content call` (a Java
  start) when the circuits change and every 2 minutes otherwise: about 30
  an hour, fewer while tor keeps its circuits.
- The word on the cell radio (WEL8's `module_cell`) is one more
  `cmd device_policy list-owners` and `content call` (a Java start) at
  each change of the gate, the cell or the radio and every 5 minutes as a
  heartbeat: about 12 an hour when nothing changes (with the radio
  switched on and off by MOD6, a few more). While Welcome refuses it, a
  try after 30, 60, 120 and 240 s, then every 5 minutes. The gate costs a
  `stat` and a `read` per turn, the check that mobile data stays off one
  native `settings list global` per look while the radio does not read
  off (every 10 s); no Java start.
- `uninstall.sh` restores the values recorded at installation, even if
  the person changed one of those keys since.
- API 36 only: LineageOS 24 (Android 17) needs a new release (or
  `ANTUMBRA_FORCE`).
- MOD10's live list and kit are read from AOSP source and tested on
  stand-ins and the CI emulator, whose SIM gives no app carrier
  privileges and which has no IMS, no `rmnet` interface and no
  `nm_mdmprxy`: on the phone, PH3 shows whether the registry's line reads
  as expected, whether carrier privileges exist outside Phone mode, what
  the APNs are given and which uids IMS uses. A new app with carrier
  privileges can use them for up to about 45 s (an install) or 5 minutes
  (a SIM's rules changing without a SIM state change) before Welcome
  refuses it, and while a call holds the read; WEL9's carrier
  configuration source is not delayed. The kit's awk is Android's
  one-true-awk on the phone, tested here with mawk and busybox and on CI
  with the emulator's own; NFLOG listening needs the opt-in, a restart and
  the default logger set by hand.
- Built against Magisk v31.0's documented behaviour (boot stages, busybox
  standalone mode, `resetprop`, removal order, read in its source); not
  yet run under Magisk or KernelSU.
