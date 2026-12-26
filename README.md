# SiteBlock

A private, single-user macOS menu bar app that blocks distracting websites across all
browsers (Chrome, Firefox, Safari) using an asymmetric friction model: **effortless to add
restrictions, deliberately slow to remove them.**

- **Strengthen instantly** — turning blocking on and adding a domain are one click, no gate.
- **Weaken deliberately** — turning blocking off, or removing a domain, requires a **5-minute
  cooldown → a 2-minute confirmation window → your Mac password**. Miss the window and you start
  over. Quitting or restarting resets a pending timer (blocking stays on).
- **Tune while off** — with blocking off you can pause individual sites/apps (they stay listed but
  are left out of the block) and lengthen the wait / confirm window (5 and 2 minutes are the
  minimum). Resuming a paused item works any time and applies instantly.
- **Adult sites in one click** — an optional category switch, off by default. Switching it on is
  instant; switching it off while blocking is on goes through the same cooldown and password.

Blocking works by writing a managed region into `/etc/hosts` (each domain → `127.0.0.1` + `::1`),
so it covers every browser at once and persists across restarts. `www.` and common subdomains are
covered automatically. `http://` sites show a custom blocked page; `https://` sites show the
browser's own security warning (a documented limitation — see below).

### Adult sites category

The list is the porn-only list from [StevenBlack/hosts](https://github.com/StevenBlack/hosts) (MIT,
about 77,000 domains). It is downloaded when the switch is first turned on, cached in
`~/Library/Application Support/SiteBlock/adultsites.json` (apart from your own list) and refreshed
weekly. If a refresh fails, the cached list stays; if the first download fails, a short built-in
list is used and the app says so. If the cached list is lost while blocking is on, the sites already
blocked stay blocked until a new download succeeds. Attempts to open sites on this list are never
counted or recorded. Only validated domain names are taken from the download.

Limits:

- It cannot catch new or unlisted sites, or adult content on mixed sites like Reddit or X.
- Only the exact hosts on the list are blocked — unlike your own domains, subdomains are not added.
- A VPN, a proxy or a browser's secure DNS (DNS over HTTPS) may bypass it.

## Architecture

| Target | What it is |
| --- | --- |
| `SiteBlockCore` | Pure, fully-unit-tested logic: domain normalization/expansion, hosts-region rendering + atomic write, the friction state machine, JSON persistence, the blocked-page server, and `AppModel` (all action logic). |
| `SiteBlock` | The SwiftUI `MenuBarExtra` app: menu bar UI + the real system adapters (XPC helper client, `LocalAuthentication`, `SMAppService` launch-at-login). |
| `SiteBlockHelper` | The privileged `launchd` daemon (registered once via `SMAppService`) that performs the `/etc/hosts` edits and serves the blocked page on port 80. |

## nell sync (optional)

SiteBlock can sync with nell through nell's Firestore. It is off until you sign in.

**What is sent:** app bundle ids and website hosts with seconds of use per UTC hour, and a heartbeat with the app version. Nothing else. Hosts are reduced to the bare domain on the Mac; URLs, titles and paths are never stored. "Count time per website" turns the browser part off.

**Only while signed in:** usage is counted and stored only while you are signed in to nell sync. Signing in starts from zero, so nothing from before it is ever sent. Signing out (or a sign-in Firebase revokes) deletes all stored usage that wasn't sent. Browsers are asked for their front tab off the main thread, with a 2-second limit.

**What nell can do:** add a site or an app to the block list, turn blocking on, and run a focus window that Jesse approved once and that ends by itself. nell can never block a system app (any `com.apple.*` app or anything installed under `/System`); such commands are acknowledged as ignored. nell also can't block the hosts sync needs (`googleapis.com`, `google.com`, `gstatic.com`, `googleusercontent.com`, `firebaseio.com`, `firebaseapp.com` and their subdomains) or Apple's connectivity check (`captive.apple.com`); a block or focus window naming one is acknowledged as ignored. The password and Touch ID prompts can't be blocked at all.

**What nell can't do:** remove a block, pause, turn blocking off, or end a focus window early. Those keep the wait, the confirm window and the password.

**Focus windows and the clock:** when the Mac accepts a window, it takes the time from Firestore's reply (its `readTime`, or the HTTP `Date` header), not from the Mac's clock, so a clock set forward or back at that moment can't shorten or delay the window. With no server time it uses the later of the Mac's clock and when nell created the command. Once a window starts, it runs for its length in protected time, measured with a monotonic clock that keeps counting while the Mac sleeps. Changing the Mac's clock can't end or pause it. Progress is saved every 5 seconds; after a restart the window picks up where it was, and the time the Mac was off doesn't count, so it may end a little later than planned (the menu shows the planned end and how much later). A window that never started because the Mac was off until after its planned end is dropped. The wait and confirm window for unblocking also run on the monotonic clock.

**Each command applies once:** a command counts as handled as soon as it is applied, even if its acknowledgement fails; the acknowledgement is retried on later syncs. Before applying anything the Mac checks which commands it has already acknowledged in Firestore, so losing `sync-state.json` can't bring back a block you removed. A focus window you ended early is remembered in `focus.json` and never accepted again. A new API key for the same project keeps the sync state; a different project starts over.

**Where things are stored:** `sync.json`, `sync-state.json`, `usage.json` and `focus.json` in `~/Library/Application Support/SiteBlock/`. The refresh token lives in the Keychain (`today.siteblock.sync`). The device password is typed once and never stored.

**Sign in:** open the menu bar, then "nell sync". Enter the Firebase project id and Web API key, press Save, enter the device password printed by `scripts/firebase-claims.ts device <project> mac` in the nell repo, then press Sign in. Sign out removes the Keychain item.

## Build & run

Requires macOS 13+ and Xcode 15+ (developed on Xcode 26).

```sh
swift build          # builds all targets
swift test           # runs the full SiteBlockCore test suite
```

To run the actual menu bar app with real system blocking you must build the app **bundle** in
Xcode (so the helper daemon and Info.plist are packaged and code-signed) — the plain
`swift build` binary cannot register an `SMAppService` daemon. Templates for the required
`Info.plist` and the helper's `launchd` plist are in [`Packaging/`](Packaging/), and the full
walkthrough is in [`docs/MANUAL_VERIFICATION.md`](docs/MANUAL_VERIFICATION.md).

## What's automatically tested vs. manually verified

- **Automated (`swift test`):** every pure behavior — domain expansion, the hosts
  managed-region render/apply/remove + atomic write, the 5-min→2-min friction machine, JSON
  persistence, the loopback blocked-page server and TLS SNI sensor, block-attempt counting,
  and all of `AppModel`'s instant-vs-gated logic.
- **Manual (needs a signed build on a live login session with admin approval — cannot run in
  headless CI):** the `SMAppService` helper registration, the one-time admin prompt, real
  `/etc/hosts` blocking across Chrome/Firefox/Safari, the on-screen password confirmation, and
  launch-at-login. See `docs/MANUAL_VERIFICATION.md`.

## Scope

v1 is a single-Mac focus tool. Out of scope: iPhone/Windows, scheduling (except focus windows from nell), Pomodoro sessions,
preset category lists other than adult sites, text-file import, remember-password-for-session, and signed/App-Store
distribution.
