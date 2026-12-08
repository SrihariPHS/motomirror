# PocketDeck (companion app)

An Android app that lets the PocketDeck relay (on the Mac) observe and drive
this phone **without USB and without Wireless debugging**. The phone dials out
to the relay, so there is no inbound port, and it works over Wi-Fi, a hotspot,
or Tailscale from anywhere.

## What it can do

| Area | Commands |
| --- | --- |
| Observe | `snapshot` (elements with `index` + stable `eid`), `screenshot` (JPEG/PNG, downscaled) |
| Act | `tap` (index/eid/text/id/desc/coords), `longPress`, `swipe`, `pinch`, `click`, `type`/`setText`, `scroll`, `key`/global actions |
| Batch | `act` (many commands in one call + change report), `wait` |
| Apps | `apps` (list/current/launch), `openUrl`, `current` |
| Phone | `notifications`, `clipboard`, `volume`, `media`, `paste` |
| Unlock | `unlock` (consent prompt: Allow once / time-limited grant / Deny, then the system credential UI; agent never sees the credential, and input commands are refused while the prompt is up), `unlockStatus`, `keepAwake`, `releaseAwake` |
| Link | `status`, `deviceInfo`, `ping`, `shutdown` (park to zero-idle standby) |

Everything is newline-delimited JSON over one TCP connection. Authentication
is mutual: both sides prove token knowledge with HMAC-SHA256 nonces, and
every frame after the handshake is AES-256-GCM encrypted under a session
key derived from the transcript. Tokens never cross the wire. The phone
holds a phone-scoped credential (minted at pairing), never the master
control token; tokens at rest are Keystore-encrypted on the phone.

## Architecture

```text
MainActivity            status, pairing, relay settings, permissions
CompanionService        foreground service; owns the RelayClient
RelayClient             outbound TCP, mutual auth + encrypted session,
                        parallel candidate racing, reconnect/backoff
CommandDispatcher       one JSON command in, one JSON result out
PhoneAccessibilityService  tree, gestures, text, global actions, screenshots
PhoneNotificationListener  active notifications
UnlockActivity          consent prompt (Allow/Deny/grant) + system credential
ConsentStore            unlock grants + audit log; UnlockManager one-shot result
MotoMirrorMessagingService  FCM wake-on-push entry point (starts the service briefly)
RelayDiscovery          Bonjour (NSD) discovery of the Mac relay
RelayPairing            redeems a one-time pairing code for the phone token
TailscaleNetwork        read-only Tailscale/VPN address detection
```

Design choices worth knowing:

- **Accessibility screenshots** (API 30+) instead of MediaProjection, so there
  is no capture-consent dialog and no secure-window bypass.
- **Password fields are redacted** (text/desc/hint) from snapshots before
  they leave the phone.
- **Multiple relay addresses**: the host field can hold a comma-separated
  list (home LAN, Tailscale, ...). All candidates race in parallel
  (LAN → Tailscale → other); Bonjour discovery only fills in when no
  address is configured. Dead addresses add ~0 ms.
- **Failover and backoff**: 1 s doubling to 120 s with jitter, reset on a
  successful connection, interrupted immediately when the network changes
  or the user presses retry.
- **Zero standby by default**: the service stops itself after 5 min
  without a command (90 s if it never connects). Parked = no socket, no
  timer, no wakelock. FCM wake (below) or opening the app revives it.
- **Unlock is consent-based**: Allow (once or a ≤30-min agent-requestable
  grant) / Deny first, then the system credential prompt. Input commands
  are refused while the prompt awaits the user — the agent cannot tap
  its own Allow button. No app can silently bypass the credential, and
  this one does not try.

## Build

No Gradle wrapper is committed; use Gradle 8.10 (AGP 8.7.3 needs ≥8.9):

```bash
cd companion
JAVA_HOME=/opt/homebrew/opt/openjdk@21 \
ANDROID_HOME=/opt/homebrew/share/android-commandlinetools \
  ~/gradle-8.10/bin/gradle :app:assembleDebug
```

`google-services.json` lives in `app/` (non-secret client config); the
Firebase plugin applies only when it is present.

The APK lands in `app/build/outputs/apk/debug/app-debug.apk`.

## Install and enable

```bash
adb -s <serial> install -r app/build/outputs/apk/debug/app-debug.apk
```

Then, in order: open PocketDeck → pair with the relay (6-digit code from
`motomirrorctl companion serve`, valid 5 min) → enable the accessibility
service (**re-enable it after every install/update** — Android turns it
off; the app's checklist button opens Settings) → allow notifications
(listener optional, enables the `notifications` command) → confirm the
home-screen checklist (Accessibility ✓, Battery exempt, Push wake ✓)
→ verify from the Mac with `motomirrorctl companion status`.

## Wake-on-push (FCM)

Implemented and live: the app idles with the service stopped (zero relay
cost). A high-priority FCM data message (`MotoMirrorMessagingService`)
starts `CompanionService` in short-lived mode; it connects (encrypted
handshake above), works, and stops itself after 5 min idle. Measured
push→connected: ~0.4–1.6 s relay-side. Caveat: after long idle in
Android's Restricted standby bucket, FCM delivery can be cancelled by
the system — Battery → Unrestricted (per-app) is the reliable fix; see
`../docs/REMOTE-ACCESS.md`. Enablement steps (Firebase project, files,
key) are documented there.
