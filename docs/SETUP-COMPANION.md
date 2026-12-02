# MotoMirror companion app — phone-side setup

Protocol: `motomirror-companion/1` (`docs/COMPANION-PROTOCOL.md`).
Android app source: `android/` (package `com.srihari.motomirror`, minSdk 30,
targetSdk 34). The Mac side is in `Sources/MotoMirrorCore/`.

## 1. Install the APK

Build it (see `android/README.md`), take it from the CI run's
`motomirror-debug-apk` artifact (the easiest path — download it from the
latest green run at
`https://github.com/SrihariPHS/motomirror/actions`, unzip, and copy the
APK to the phone), or take a release APK, then install one of these ways:

- **With a cable / adb:** `adb install app-debug.apk` (or the release APK).
- **Without a cable:** copy the APK to the phone (Files, Drive, or a
  download link) and tap it. Android will ask you to allow installs from
  that source — allow it once for that app only.

Minimum: Android 11 (API 30). Tested reference device: Moto G85; any
Android 11+ phone works (Oppo A96 included).

## 2. One-time grants (do these once; the app's checklist tracks them)

Open MotoMirror on the phone. The main screen shows a checklist; every
item below is justified there, none is silent.

| Grant | How | Why |
|---|---|---|
| Screen capture | Tap **Grant screen capture** → **Start now** | MediaProjection is how the phone captures its screen. One tap covers many mirror sessions **until the service is killed or the phone reboots** — then tap it once more. If the Mac reports `capture_denied`, this is the fix. |
| Accessibility service | Tap **Enable MotoMirror accessibility service** → find MotoMirror in Settings → turn it on | Lets the Mac tap, swipe, type, press BACK/HOME/RECENTS, lock the screen, and read the UI tree (`ui_dump`). Without it, all input returns an error. |
| Battery-optimisation exemption | Tap **Exempt from battery optimisation** → Allow | Without this, Doze can pause the listening service while the phone is idle, and the Mac cannot reach it until something wakes the phone. |
| Usage access | Tap **Allow usage access** → MotoMirror → Allow | Lets `apps_current` report the foreground app when the accessibility service has not seen a window change yet. |

No other grants are needed for v1. `WRITE_SETTINGS` is only asked for if
you use screen rotation from the Mac; `RECORD_AUDIO` is phase 2 (audio is
not sent in v1).

## 3. Pairing with the Mac

1. Open MotoMirror on the phone. The screen shows a **6-digit pairing
   code**. It rotates every 5 minutes.
2. On the Mac, connect to the phone (it appears via Bonjour
   `_motomirror._tcp`, or enter the phone's LAN/Tailscale IP + port 17431).
3. The Mac asks for the code. Enter the 6 digits shown on the phone.
4. The phone issues a random 32-byte token; the Mac stores it in the macOS
   Keychain and the phone stores it in EncryptedSharedPreferences. Later
   sessions connect without re-pairing.

If pairing fails: check the code has not rotated (5-minute validity), and
that the phone's pairing screen is showing — `pair` is only accepted while
it is. Tap **Rotate pairing code now** for a fresh code.

## 4. Unlocking — what works and what does not

A normal Android app **cannot silently dismiss a PIN / pattern / password
lock screen**. That is an Android security guarantee, not a MotoMirror bug.
What the companion app does on wake:

- acquires a wake-lock, turns the screen on, and calls
  `requestDismissKeyguard()`;
- reports `locked: true/false` in `hello_result` and via
  `event { name: "locked" }`, so the Mac shows *"phone is locked — unlock
  it once"* instead of a dead mirror.

### The supported unlock path: Smart Lock / Extend Unlock

1. On the phone: **Settings → Security → Extend Unlock** (older Android:
   **Smart Lock**).
2. Add a **trusted device**: your Mac (Bluetooth). Or add a **trusted
   place**: your home.
3. While the trusted device is nearby (or you are at the trusted place),
   the phone stays unlocked and `requestDismissKeyguard()` succeeds — the
   Mac can wake and mirror with no touch on the phone.

If Extend Unlock is off and the phone is locked, unlock it once by hand;
the mirror then works normally.

Out of scope for v1 (do not attempt): rooting the phone, device-owner
provisioning (needs a factory reset), or a custom lock screen.

## 5. Battery Saver (`screenOff: true`)

When the Mac starts a mirror with Battery Saver on, the phone dims its
physical display to minimum brightness and shows a black overlay while the
virtual display keeps rendering. **True panel-off is not possible from a
normal app** (`DEVICE_POWER` is unavailable) — this is a documented
limitation of v1, not a bug. It saves most, but not all, of the panel
power. Tapping the black overlay dismisses it.

## 6. How the idle / wake behaviour works

The companion can be **truly off** — no service, no socket, no battery
use — until the Mac calls it. Which wake path runs depends on what is
configured (protocol §2.7, §2.8; the Mac tries them in this order):

- **Wake path A (direct connect):** the companion runs as a foreground
  service holding one listening socket on port **17431** and an NSD
  (`_motomirror._tcp`) registration. Idle it does nothing else: no
  capture, no encoder, no polling. The Mac opens a WebSocket to the
  stored endpoint (LAN IP or the phone's Tailscale `100.x` address).
  The service accepts immediately — no wake step is visible.
- **Wake path B (FCM push, phase 4):** the Mac sends a high-priority
  FCM data message when the direct connect fails, then retries the
  direct connect. The push starts the listening service; the Mac then
  connects exactly as in path A. Needs a Firebase project, a
  `google-services.json` bundled in the app, and a service-account key
  at `~/.config/motomirror/fcm-service-account.json` on the Mac — see
  §9. Without any of those, wake is direct-connect only.
- **Wake path C (relay, phase 4):** when the Mac and the phone cannot
  reach each other directly (different networks, no Tailscale), both
  dial out to the relay on the Mac mini (`relay/`, via Cloudflare
  Tunnel) and the relay pairs them by pairing token. The phone dials
  the relay whenever its service is running and a relay URL is
  configured. See §10.

**Truly off:** when FCM is configured, the phone does **not** start the
service at boot — it stays off until an FCM wake arrives or you open
the app. When FCM is not configured, the service starts at boot as in
v1 (the direct path needs the listener). If Doze has killed the service
and FCM is not configured, open MotoMirror on the phone once (or
reboot — `BOOT_COMPLETED` restarts the service when FCM is not
configured) and try again.

## 7. Troubleshooting

| Symptom | Fix |
|---|---|
| App says "keeps stopping" on launch | The service used to start as a mediaProjection foreground service before screen capture was granted; Android 14 rejects that and kills the app. Fixed — install the latest APK (the service is dataSync while idle and only becomes mediaProjection while a mirror is actually running). If it still crashes, note the phone's Android version (Settings → About phone) and report it. |
| Mac cannot find the phone | Same Wi-Fi network, or both on Tailscale? Check the phone's IP in the app status line; try `ws://<ip>:17431/mirror` directly. VPNs other than Tailscale can block LAN discovery. |
| `not_paired` on every connect | The Mac has no token. Pair again (§3). |
| `not_authorized` | Token mismatch — the phone was re-paired or its data cleared. Pair again. |
| `capture_denied` | Grant screen capture on the phone (§2). If the phone rebooted, grant it again — one grant lasts until the service is killed/rebooted. |
| Input does nothing | Enable the accessibility service (§2). |
| `apps_current` returns nothing | Grant usage access (§2), or open an app so the accessibility service sees a window change. |
| `unsupported` for a key | Companion mode supports BACK, HOME, RECENTS, POWER, VOLUME_UP, VOLUME_DOWN only. Arbitrary keycodes need adb. |
| `unsupported` for `stop_app` / rotation | Force-stop is not available to a normal app; rotation needs the WRITE_SETTINGS grant. Both are by design (protocol §2.6). |
| Mirror starts but the phone screen stays bright | Battery Saver (`screenOff`) was off, or the overlay was dismissed by a tap. True panel-off is not possible in v1 (§5). |
| Service stops after a while | Grant the battery-optimisation exemption (§2). Some OEMs (including Motorola's battery manager) add their own aggressive killing — check Settings → Battery → MotoMirror → Unrestricted if the exemption alone is not enough. |
| Phone locked, Mac shows "locked" | Unlock once by hand, or set up Extend Unlock (§4). |
| Mac cannot reach the phone on another network | Direct connect only works on the same Wi-Fi or Tailscale. For anywhere else, set up the relay (§10) — or put both on Tailscale. |
| FCM wake never arrives | Check §9: is `google-services.json` bundled in the installed APK, and is the service-account key at `~/.config/motomirror/fcm-service-account.json` on the Mac? The Mac logs "FCM wake is not configured" when either is missing. |
| Relay never pairs | Is the relay running on the mini (`docker compose ps` in `relay/`)? Is the Cloudflare hostname routed to it with Access allowing only your email (§10)? Is the relay URL set on both sides (Mac `relay.json`, phone `relay.properties` rebuilt into the APK)? The phone only dials the relay while its service is running and it is paired. |

## 9. FCM wake setup — only you can do this

FCM wake is optional. Without it, everything still works over direct
connect (and the relay). With it, the phone can be truly off until the
Mac calls it. Two halves, both yours:

**A. Firebase project + app (phone side).** In the Firebase console
(<https://console.firebase.google.com>), all free (Spark plan):

1. Create a project (any name, e.g. `motomirror`). No Google Analytics
   needed.
2. Add an Android app to it: package name exactly
   `com.srihari.motomirror`. (The SHA-1 fingerprint is optional — skip
   it; FCM does not need it.)
3. Download the `google-services.json` it offers and put it at
   `android/app/google-services.json` in the repo. **Never commit this
   file** — it is gitignored. Rebuild the APK (or wait for CI) and
   install the new APK on the phone. The app shows FCM status on its
   main screen; without this file it says FCM is inactive.
4. In the Firebase console, open **Cloud Messaging** — no further setup
   is needed there. FCM is on by default for the project.

**B. Service-account key (Mac side).** In the Google Cloud console for
the same project:

1. Go to **IAM & Admin → Service Accounts** → **Create service
   account** (any name, e.g. `motomirror-fcm`). Grant it the role
   **Firebase Cloud Messaging API Admin** (or the narrower
   `firebasecloudmessaging.messages.create` permission).
2. Open the account → **Keys** → **Add key → Create new key → JSON**,
   and download the file.
3. Put it at `~/.config/motomirror/fcm-service-account.json` on the
   Mac. **Never put this file in the repo** — it is a private key.
4. Test it: `motomirrorctl companion wake` on the Mac. If the phone is
   off/asleep, the push should start its service and the wake should
   succeed. If the Mac logs "FCM wake is not configured", the file is
   missing or malformed.

## 10. Relay setup — only you can do this

The relay lets the Mac and the phone meet when they cannot reach each
other directly. It runs on the Mac mini at home, reached through
Cloudflare Tunnel. Full server doc: `relay/README.md`.

**A. Mini side (files are already in the repo under `relay/`).** On the
mini, in a copy of the repo:

1. `cd relay` and copy `.env.example` to `.env`. (The tunnel token
   goes in the next step — leave it empty for now.)
2. `docker compose up -d --build`. This starts the relay (localhost
   only, `127.0.0.1:8081`) and `cloudflared`. Check it with
   `docker compose ps` and `curl http://127.0.0.1:8081/health`
   (expect `{"status":"ok"}`).

**B. Cloudflare side (dashboard — needs your sign-in, same account as
`browser.inkwork.studio`).** In Cloudflare Zero Trust:

1. Create a tunnel (or reuse the existing `browser` tunnel) and copy
   its token into `relay/.env` as `TUNNEL_TOKEN`, then
   `docker compose up -d` again.
2. Give the tunnel a public hostname, e.g.
   `mirror.inkwork.studio`, routing to `http://relay:8080`.
3. Add a Cloudflare Access application for that hostname allowing
   **only** your email (lasttrack05@gmail.com). **Do not expose the
   relay publicly without Access in front of it** — the relay sees the
   pairing token and the frames it forwards (protocol §2.8).

**C. Point both sides at it.**

- Mac: create `~/.config/motomirror/relay.json` with
  `{"url": "wss://mirror.inkwork.studio/mirror"}` (use your own
  hostname), or set `MOTOMIRROR_RELAY_URL` to the same value.
- Phone: create `android/relay.properties` in the repo with
  `relay.url=wss://mirror.inkwork.studio/mirror` (your own hostname).
  **Never commit this file** — it is gitignored; a
  `relay.properties.example` placeholder is committed instead. Rebuild
  the APK (or wait for CI) and install it. Absent on a side = relay
  disabled on that side.

**D. Test it.** Turn the phone's Wi-Fi off (mobile data) or put the Mac
on another network, then `motomirrorctl companion wake` and start a
mirror. If it works, the relay is carrying the session. Check the
relay logs with `docker compose logs -f relay` if it does not.

## 11. Security notes

- The server listens on port 17431 on private interfaces only and requires
  the pairing token. **Never expose port 17431 to the public internet.**
  There is no shell on this protocol (`shell`, `logcat`, `adb install`,
  `push`/`pull` have no companion equivalent by design).
- The pairing token is stored in EncryptedSharedPreferences on the phone
  and in the macOS Keychain on the Mac — never in plain files.
- The relay (protocol §2.8) forwards the same frames the direct path
  carries, so it can see and modify them; it runs on the mini and is
  reached only via Cloudflare Tunnel + Access for one email. Never run
  it on a server you do not control or expose it without Access.
  End-to-end encryption is future work.
- FCM wake messages carry no content — just `{"type": "wake"}` — and
  the FCM token is stored next to the pairing token. The service-account
  key is the powerful secret here: anyone with it can send pushes to
  the phone. Keep it only at `~/.config/motomirror/` on the Mac.
- A `wss` variant with a self-signed certificate pinned at pairing is a
  future option, not v1.
