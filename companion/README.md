# PocketDeck (companion app)

An Android app that lets the PocketDeck relay (on the Mac) observe and drive
this phone **without USB and without Wireless debugging**. The phone dials out
to the relay, so there is no inbound port, and it works over Wi-Fi, a hotspot,
or Tailscale from anywhere.

## What it can do

| Area | Commands |
| --- | --- |
| Observe | `snapshot` (numbered elements), `screenshot` (PNG/JPEG, downscaled) |
| Act | `tap`, `longPress`, `swipe`, `pinch`, `click`, `type`/`setText`, `scroll`, `key`/global actions |
| Apps | `apps` (list/current/launch), `openUrl`, `current` |
| Phone | `notifications`, `clipboard`, `volume`, `media`, `paste` |
| Unlock | `unlock` (user confirms; agent never sees the credential), `keepAwake`, `releaseAwake` |
| Link | `status`, `deviceInfo`, `ping` |

Everything is newline-delimited JSON over one TCP connection. Authentication is
a nonce challenge with HMAC-SHA256, so the pairing token never crosses the wire.

## Architecture

```text
MainActivity            status, pairing, relay settings, permissions
CompanionService        foreground service; owns the RelayClient
RelayClient             outbound TCP, auth, reconnect/backoff, heartbeat
CommandDispatcher       one JSON command in, one JSON result out
PhoneAccessibilityService  tree, gestures, text, global actions, screenshots
PhoneNotificationListener  active notifications
UnlockActivity          consent-based keyguard prompt (system credential UI)
RelayDiscovery          Bonjour (NSD) discovery of the Mac relay
RelayPairing            redeems a one-time pairing code for the token
TailscaleNetwork        read-only Tailscale/VPN address detection
```

Design choices worth knowing:

- **Accessibility screenshots** (API 30+) instead of MediaProjection, so there
  is no capture-consent dialog and no secure-window bypass.
- **Password fields are redacted** from snapshots before they leave the phone.
- **Multiple relay addresses**: the host field can hold a comma-separated list
  (home LAN, Tailscale, ...). The client tries each in order and falls back to
  Bonjour discovery, so the phone keeps working when it moves networks.
- **Failover and backoff**: 1 s doubling to 120 s, reset on a successful
  connection, interrupted immediately when the network changes or the user
  presses retry.
- **Unlock is consent-based**: on a secure lock the system shows its own PIN,
  pattern or biometric prompt. No app can silently bypass that, and this one
  does not try.

## Build

```bash
cd companion
JAVA_HOME=/opt/homebrew/opt/openjdk@21 \
ANDROID_HOME=/opt/homebrew/share/android-commandlinetools \
  gradle :app:assembleDebug
```

The APK lands in `app/build/outputs/apk/debug/app-debug.apk`.

## Install and enable

```bash
adb install -r app/build/outputs/apk/debug/app-debug.apk
# the accessibility service must be enabled once (the app has a button for it)
```

Then open the app, pair with the relay (6-digit code from
`motomirrorctl companion serve`), and enable the accessibility service. The
notification listener is optional and enables the `notifications` command.

## Wake-on-push (FCM) extension

The default transport keeps one TCP connection open. For the Find-My-Device
pattern (app idle, near-zero battery, woken by a push) add Firebase Cloud
Messaging: a high-priority data message starts `CompanionService`, which then
connects normally. That needs a Firebase project and `google-services.json`
from the phone's owner; the connection loop is already transport-agnostic.
See `../docs/REMOTE-ACCESS.md`.
