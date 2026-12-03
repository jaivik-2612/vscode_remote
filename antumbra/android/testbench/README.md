# The Antumbra test bench

The test bench is the CI's virtual phone, which you use by hand in your web
browser. You see its screen, tap, type, go through Welcome, press **Start
Antumbra** and browse through Tor. It runs on a GitHub computer only when
you start it, and it ends by itself. It is for testing the project.

It is a virtual phone on GitHub's computer, and GitHub and Cloudflare carry
its screen. Never sign in to real accounts on it, and never type real
passwords or personal details into it.

## Once: the password

The page asks for a user name and a password. The user name is `antumbra`.
The password is one you keep in a repository secret. Let your password
manager make one: 12 characters or more (longer is better), used nowhere
else.

1. On github.com, open the repository, then **Settings** (the
   repository's), then on the left **Secrets and variables**, then
   **Actions**.
2. Press **New repository secret**. Name: `ANTUMBRA_TESTBENCH_PASSWORD`.
   Secret: your password. Press **Add secret**.

If the secret is missing or shorter than 12 characters, the bench does not
start, and the run's summary says why.

## Starting it

Change the file `antumbra/android/testbench/start` on the branch
`claude/tails-mobile-privacy-os-c71ate` and commit. Each commit that changes
it starts one session. In GitHub's web editor: open the file, press the
pencil, change a value (or only the date on the "Last start" line), and
press **Commit changes**. Or ask Claude to start it for you.

The file holds three settings:

| Setting | Values | Default |
|---|---|---|
| `minutes` | how long the phone is yours once it is ready: 10 to 300 | 60 |
| `android` | `16` (the leak test's image) or `17` (the Android 17 job's image) | 16 |
| `module` | `yes`: Antumbra's module and Welcome; `no`: plain Android | yes |

With `module=yes`, the bench takes the module and Welcome from the newest
successful **Antumbra Android** run on the branch; nothing is rebuilt.
GitHub keeps those files for 5 days: if they have expired, the summary
says so, and a new Antumbra Android run is needed first.

## Where the link appears

Open the run under **Actions**, workflow **Antumbra test bench**. After
about 5 minutes, the run's summary shows the link (an address ending in
`trycloudflare.com`). Open it in your browser and type the user name and
your password. The phone is ready about 10 to 20 minutes after the start;
until then the page shows a starting message. The summary also says when
the session ends at the latest.

On the page: tap and type on the phone's screen. The box at the top types
text into the phone, for a phone or tablet whose keyboard does not reach
the screen. **Reconnect** connects again after a dropped connection. The
emulator's toolbar beside the phone has Back, Home, volume and rotate.

The link alone gives nothing: without your password, the page and the
screen are refused. Before the link is shown, the run tries a missing and
a wrong password through it, and stops if either gets in.

## Stopping it

The session ends by itself after its minutes. To stop earlier, open the run
and press **Cancel workflow run**. Starting a new session also ends the one
still running: only one runs at a time.

## Limits

- One session lasts at most 300 minutes; GitHub stops the run after 6 hours.
- Android 16 or 17 only, x86_64, on Google's emulator: not the phone.
- No SIM: the virtual phone's modem is simulated, so there are no real
  calls, texts or mobile data. It reaches the Internet through the
  emulator's virtual Wi-Fi, which the bench joins once you press Start with
  a network choice.
- The emulator has no Magisk. If the phone restarts with `module=yes`, the
  session ends, since Antumbra would not start again.
- The emulator's own limits: software graphics (slow animations, no video
  acceleration), no camera, no sound. On Android 17 the
  image's screenshot tool is known to crash; the screen in the browser does
  not use it.
- Nothing is kept: the phone is wiped at the end, and the run keeps no
  files.

## How it works

`.github/workflows/antumbra-testbench.yml` runs `testbench.sh` (the screen,
the password, the link) and `phone.sh` (the phone, set up with the CI's own
steps from `ci/lib/common.sh`). The emulator draws its window on a virtual
display (Xvfb); x11vnc, websockify and nginx serve it on 127.0.0.1 only;
nginx asks every request for the password, of which it holds only a hash;
a Cloudflare quick tunnel (cloudflared, pinned by version and SHA-256, no
account) is the only way in from outside. `tests/dry-run.sh` checks
everything but the emulator and the tunnel without KVM.
