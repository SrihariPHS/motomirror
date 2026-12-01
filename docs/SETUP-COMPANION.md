# MotoMirror companion app — phone-side setup

Protocol: `motomirror-companion/1` (`docs/COMPANION-PROTOCOL.md`).
Android app source: `android/` (package `com.srihari.motomirror`, minSdk 30,
targetSdk 34). The Mac side is in `Sources/MotoMirrorCore/`.

## 1. Install the APK

Build it (see `android/README.md`) or take a release APK, then install one
of these ways:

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

- The companion runs as a foreground service holding one listening socket
  on port **17431** and an NSD (`_motomirror._tcp`) registration. Idle it
  does nothing else: no capture, no encoder, no polling.
- **Wake path A (v1, primary):** the Mac opens a WebSocket to the stored
  endpoint (LAN IP or the phone's Tailscale `100.x` address). The service
  accepts immediately — no wake step is visible.
- **Wake path B (phase 4, not in v1):** Firebase Cloud Messaging. There is
  no Firebase project, no `google-services.json`, and no FCM code in the
  app. If Doze has killed the service and the Mac cannot connect, open
  MotoMirror on the phone once (or reboot — `BOOT_COMPLETED` restarts the
  service) and try again.

## 7. Troubleshooting

| Symptom | Fix |
|---|---|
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

## 8. Security notes

- The server listens on port 17431 on private interfaces only and requires
  the pairing token. **Never expose port 17431 to the public internet.**
  There is no shell on this protocol (`shell`, `logcat`, `adb install`,
  `push`/`pull` have no companion equivalent by design).
- The pairing token is stored in EncryptedSharedPreferences on the phone
  and in the macOS Keychain on the Mac — never in plain files.
- A `wss` variant with a self-signed certificate pinned at pairing is a
  future option, not v1.
