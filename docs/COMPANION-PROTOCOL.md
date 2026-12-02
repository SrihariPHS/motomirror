# MotoMirror companion protocol — `motomirror-companion/1`

Frozen contract for the Find My-style rework of MotoMirror. Both the Android
companion app (`android/`) and the macOS app (`Sources/MotoMirrorCore/`) are
built against this document. **Do not change the wire format without bumping
the protocol version** (`ver=1` in the NSD TXT records, `client:
"motomirror-mac/1.0"` in `hello`).

Status: v1, frozen 30 Nov 2026. Implements PLAN.md §1. See also
`ARCHITECTURE.md` §7 for the Mac-side integration seams and `PLAN.md` §2 for
the Android-side design.

## 0. Overview

The phone runs a companion app that sits dormant until the Mac calls it.
There are two wake paths, in order (see §2.7 and §3 step 2):

- **Direct connect (phase 1):** a foreground service holds one listening
  socket (no capture, no encoder, no polling) and the Mac opens a
  WebSocket to it. This is the primary path on LAN / tailnet.
- **Push wake (phase 4, FCM):** no listening service runs at all. The Mac
  sends a high-priority FCM data message; the phone starts the listening
  service on receipt, and the Mac then connects exactly as in the direct
  path. FCM is only the wake-up call — all control and media still flow
  over the direct WebSocket. FCM is inactive until the user configures
  Firebase (see `docs/SETUP-COMPANION.md`); without it the app falls
  back to direct connect only.

The Mac is the client; the phone is the server. One connection carries
everything: control messages (JSON text frames) and media (binary frames) over
a single WebSocket. It works unchanged over same-LAN Wi-Fi and over Tailscale
(the phone's `100.x` address). When neither is available, the relay
transport (§2.8) lets both sides dial out to the user's own server
instead. No port-forwarding, no STUN/TURN, no cloud
relay for media.

```
Mac (client) ── ws://<phone-host>:17431/mirror ──► Phone (server)
                text frames: JSON control messages
                binary frames: video / audio / screenshot
```

- **Port:** 17431 (fixed, unprivileged). Overridable in the companion app's
  settings and on the Mac (`MOTOMIRROR_COMPANION_PORT` env / stored endpoint).
- **Discovery:** the phone advertises `_motomirror._tcp` via NSD (Bonjour)
  with TXT records `id=<device-id>`, `model=<model>`, `ver=1`. The Mac also
  keeps a stored endpoint (same UserDefaults pattern as
  `MotoMirror.wirelessEndpoint`) and can reach the phone at a Tailscale peer
  IP (`<100.x>:17431`).
- **Security model:** LAN/tailnet trust + pairing token. The companion server
  listens on private interfaces only and requires a token obtained at pairing
  time (6-digit code, same UX as `adb pair`). The Mac stores the token in the
  macOS Keychain (never UserDefaults); the phone stores it in
  `EncryptedSharedPreferences`. There is no shell on this protocol. **Never
  expose port 17431 to the public internet.** A `wss` variant with a
  self-signed certificate pinned at pairing is a future option, not v1.

## 1. Framing

WebSocket framing does the work; there is no extra length-prefix layer.

- **Text frames** = exactly one JSON control message (UTF-8). Maximum
  64 KiB. A text frame that is not valid JSON, or that exceeds the limit, is
  a protocol error: the Mac closes the socket; the phone closes it on auth
  failure.
- **Binary frames** = 1-byte kind + payload. Maximum 4 MiB.

| Kind | Name | Payload |
|---|---|---|
| `0x01` | video | `u32be presentation-timestamp-ms` + `u8 flags` (bit 0 = keyframe) + H.264 NAL units in Annex B form (start codes `00 00 00 01`). SPS/PPS included in every keyframe. |
| `0x02` | audio | `u32be timestamp-ms` + one Opus packet. (Phase 2; the v1 Mac ignores audio frames. Audio is AAC in a later revision if Opus proves awkward — see §5.) |
| `0x03` | screenshot | `u32be width` + `u32be height` + PNG bytes. |

- Unknown binary kinds are ignored (log and continue), never fatal.
- All multi-byte integers are big-endian.
- The Mac closes the socket on any malformed frame. The phone closes the
  socket on auth failure (`not_authorized` / `bad_token`).

## 2. Control messages (JSON)

Every message is a JSON object with a `type` field. Requests from the Mac
carry an optional `id` (client-chosen string or number); every reply to a
request echoes that `id` when present:

```json
{ "type": "<name>_result", "id": "…", "ok": true, "…" }
{ "type": "<name>_result", "id": "…", "ok": false, "error": "<code>", "message": "…" }
```

Error codes (short machine codes; `message` is a human-readable sentence):

| Code | Meaning |
|---|---|
| `not_paired` | The Mac has no token and the phone has never been paired with it. |
| `not_authorized` | Token missing, wrong, or revoked. |
| `capture_denied` | MediaProjection consent has not been granted (or was revoked). |
| `bad_input` | A field is missing, malformed, or out of range. |
| `unsupported` | The operation cannot exist on this transport (e.g. arbitrary keycodes, force-stop, shell). |
| `busy` | A mirror session is already running for another client. |

### 2.1 Session and pairing

| Direction | `type` | Fields | Reply |
|---|---|---|---|
| Mac → phone | `hello` | `client: "motomirror-mac/1.0"`, `token?: string`, `want?: ["video", "audio"]` | `hello_result` |
| Phone → Mac | `hello_result` | `ok`, `device: { id, model, manufacturer, androidVersion, sdk, abi, screen: {width, height, density}, battery: {level, status, temperatureCelsius}, storage: {totalBytes, availableBytes} }`, `locked?: bool`, `fcm_token?: string` | — |
| Mac → phone | `pair` | `code: "123456"` | `pair_result { token, fcm_token? }` |
| Mac → phone | `ping` | `t: <ms>` | `pong { t }` (same `t`) |
| Either | `bye` | `reason?: string` | Clean close before socket shutdown. |

Notes:

- `hello` is the first message on every connection. If `token` is absent or
  wrong, the phone replies `hello_result { ok: false, error: "not_paired" }`
  (never paired) or `error: "not_authorized"` (token rejected). The Mac then
  prompts for the 6-digit pairing code shown in the companion app's UI and
  sends `pair`.
- `pair` is only accepted while the companion app's pairing screen is showing
  a code (the code rotates; a code is valid for 5 minutes). On match, the
  phone issues a fresh random token (32 bytes, base64url) and replies
  `pair_result { ok: true, token }`. The Mac stores the token and retries
  `hello` with it.
- `fcm_token` (phase 4, §2.7): the phone's current FCM registration token,
  included in `pair_result` and in every successful `hello_result` **only
  when FCM is configured on the phone** (a `google-services.json` is present
  and a token has been issued). It is absent otherwise — absence is not an
  error and never fails pairing or hello. The Mac stores it alongside the
  pairing token (Keychain, same service, account `<deviceID>:fcm`) and
  overwrites it whenever a newer one arrives; a rotated token is therefore
  picked up at the next `hello`. The phone stores its own token in
  `PairingStore` and refreshes it from `onNewToken`.
- `hello_result.device` uses exactly the same fields as `DeviceDetails`
  (`Models.swift`) so `CompanionClient.details(for:)` is a direct mapping.
  `locked` reports whether the keyguard is currently secured — the Mac shows
  "phone is locked — unlock it once" instead of a dead mirror when true.
- `ping`/`pong` is the session heartbeat (Mac sends one every 15 s) and the
  reconnect detector.

### 2.2 Mirror

| Direction | `type` | Fields | Reply |
|---|---|---|---|
| Mac → phone | `start_mirror` | `quality: { maxSize, bitrateMbps, maxFps, audio: bool, screenOff: bool, stayAwake: bool }`, `record: bool` | `start_mirror_result { ok, width, height }`, then binary video frames begin |
| Mac → phone | `stop_mirror` | — | `stop_mirror_result { ok }`; video frames cease |
| Mac → phone | `keyframe` | — | Requests an immediate keyframe (Mac sends this when it detects loss). No reply payload; the next video frame is a keyframe. |

Notes:

- `quality` mirrors `ScrcpyOptions` / `MirrorPreset` fields 1:1. `maxSize`
  is the long-edge cap in pixels and must be one of 720 / 1080 / 1440 /
  1920 — explicit sizes only, because native size hits a Moto encoder
  error (same discipline as `MirrorPreset`). The phone replies with the
  actual encoded `width`/`height`.
- `record: true` is advisory only: the Mac records by muxing the received
  stream itself. The phone does not record.
- `screenOff: true` (Battery Saver) does **not** truly power off the panel
  from a normal app (`DEVICE_POWER` is unavailable). V1 behaviour: the
  phone dims the physical display to minimum brightness and shows a black
  overlay while the virtual display keeps rendering. True panel-off stays a
  documented limitation unless the device is rooted or the app becomes a
  device owner.
- `stayAwake: true` holds a wake-lock so the phone does not sleep mid-mirror.
- Only one mirror session per phone. A second `start_mirror` while one is
  running replies `busy`.

### 2.3 Input and device control

| Direction | `type` | Fields | Reply | Implementation |
|---|---|---|---|---|
| Mac → phone | `input_tap` | `x, y` (physical pixels) | `input_tap_result { ok }` | `AccessibilityService.dispatchGesture`, single-point tap. |
| Mac → phone | `input_swipe` | `x1, y1, x2, y2, durationMs` | `input_swipe_result { ok }` | `dispatchGesture` stroke. |
| Mac → phone | `input_text` | `text` (≤ 2,000 chars, no newlines) | `input_text_result { ok }` | Focused node `ACTION_SET_TEXT`; fallback clipboard + `ACTION_PASTE`. |
| Mac → phone | `input_key` | `key: "BACK" \| "HOME" \| "RECENTS" \| "POWER" \| "VOLUME_UP" \| "VOLUME_DOWN"` | `input_key_result { ok }` | `AccessibilityService.performGlobalAction`. **Arbitrary keycodes are not supported** without adb/root; the Mac must surface `unsupported` for anything else. |
| Mac → phone | `screen` | `action: "wake" \| "sleep"`, `rotation?: 0..3` | `screen_result { ok, locked?: bool }` | `wake`: wake-lock + turn screen on + `requestDismissKeyguard()` attempt (reports `locked` in the result). `sleep`: `GLOBAL_ACTION_LOCK_SCREEN`. Rotation via `Settings.System` is not writable by a normal app — reply `unsupported` unless the app holds `WRITE_SETTINGS`. |
| Mac → phone | `volume` | `action: "get" \| "set"`, `level?: int` | `volume_result { ok, level?, max? }` | `AudioManager` (music stream). |
| Mac → phone | `screenshot` | — | Binary `0x03` frame + `screenshot_result { ok, width, height }` | See §4. |

### 2.4 Apps and UI

| Direction | `type` | Fields | Reply | Implementation |
|---|---|---|---|---|
| Mac → phone | `apps_list` | `includeSystem: bool` | `apps_list_result { ok, apps: [{package}] }` | `PackageManager.getInstalledPackages`. |
| Mac → phone | `apps_current` | — | `apps_current_result { ok, package?, activity? }` | Foreground package/activity from `UsageStatsManager` (`PACKAGE_USAGE_STATS` grant) or from the accessibility service's window events. |
| Mac → phone | `launch_app` | `package` | `launch_app_result { ok, component?: string }` | `startActivity` with the launcher intent; reply is the resolved component or an error. |
| Mac → phone | `stop_app` | `package` | `stop_app_result { ok: false, error: "unsupported" }` | Force-stop is **not available** to a normal app. The Mac disables the tool in companion mode (see §5). |
| Mac → phone | `ui_dump` | — | `ui_dump_result { ok, elements: [{text?, resourceId?, contentDescription?, className?, bounds: {x, y, width, height}, clickable, enabled}] }` | Accessibility tree walk from `rootInActiveWindow`, serialised to the **same** `UIHierarchy` JSON shape the Mac already parses (`UIHierarchy.swift`), so `ui_find` / `ui_tap` work unchanged. |

### 2.5 Events (phone → Mac)

| Direction | `type` | Fields |
|---|---|---|
| Phone → Mac | `event` | `name: "locked" \| "unlocked" \| "app_changed" \| "battery"`, plus event fields (`package?`, `level?`, `locked?`) |

Events are push notifications while a session is live: lock-state changes,
foreground-app changes, and battery updates. The Mac updates its UI from
them; it never has to poll for these.

### 2.6 What has no companion equivalent

These MCP tools / operations cannot exist without adb and must fail with a
clear `isError` naming the limitation — never hang, never fake success:

- `shell` (arbitrary shell command)
- `logcat`
- `apps_install` via adb (the companion app can open the normal package
  installer intent instead — user confirms on the phone)
- `files_push` / `files_pull` / `files_ls` outside shared storage (use
  `MediaStore` / Storage Access Framework, user-confirmed)
- `stop_app` (force-stop; see §2.4)
- `input_key` with an arbitrary `KEYCODE_*` value (see §2.3)
- `screen` rotation without the `WRITE_SETTINGS` grant

## 2.7 Push wake (FCM, phase 4)

FCM is only the wake-up call. It carries no control or media traffic: it
tells the phone to start its listening service, and the Mac then connects
over the ordinary direct WebSocket (§1). The phone needs no listening
service running at all until a wake arrives.

**Wake message (Mac → FCM HTTP v1 API).** The Mac sends a data-only
message — no `notification` block, so it is delivered silently:

```json
{
  "message": {
    "token": "<phone FCM registration token>",
    "data": { "type": "wake", "sender": "motomirror-mac" },
    "android": { "priority": "high" }
  }
}
```

- `token` is the `fcm_token` the phone registered at pairing / hello
  (§2.1). The Mac sends to exactly that token — never a topic.
- `android.priority: "high"` is required: it makes FCM deliver the data
  message even while the phone is in Doze, and it grants the app the
  background foreground-service-start exemption while handling it.
- The Mac authenticates to FCM HTTP v1 with an OAuth2 access token minted
  from the user's service-account key (RS256 JWT, scope
  `https://www.googleapis.com/auth/firebase.messaging`). Endpoint:
  `https://fcm.googleapis.com/v1/projects/{project_id}/messages:send`.
  The service-account JSON lives outside the repo at
  `~/.config/motomirror/fcm-service-account.json` on the Mac and is never
  committed. No FCM server key (legacy API) is used.

**Phone side.** `MotoMirrorMessagingService : FirebaseMessagingService`:

- `onMessageReceived`: if `data["type"] == "wake"`, start `MirrorService`
  as a foreground service (the same `MirrorService.start()` used at boot).
  Starting the service when it is already running is a harmless re-assert.
  Any other `type` is ignored (logged).
- `onNewToken`: persist the new token in `PairingStore`; the Mac picks it
  up at the next `hello` (§2.1).
- FCM is inactive without Firebase config: if no `google-services.json`
  was bundled, `FirebaseApp` is uninitialised and every FCM access is
  guarded — the app builds, runs, and pairs exactly as in v1, and wake
  is direct-connect only.

**Wake order (Mac).** The Mac tries, in order:

1. Direct connect to the stored endpoint (fast path — the service is
   already listening). If it answers, no push is sent.
2. If the direct connect fails **and** FCM is configured (a
   service-account file exists and an FCM token is stored for the
   device), send the FCM wake push, wait briefly, then retry the direct
   connect with `ReconnectPolicy` backoff.
3. If FCM is not configured, direct-connect retries only, and the Mac
   logs a clear line that FCM wake is not configured.

A failed push (bad token, FCM error) never fails the wake: the Mac logs
it and keeps retrying the direct connect. An FCM `NotRegistered` error
means the stored token is stale — the Mac clears it and relies on the
next `hello` to refresh it.

## 2.8 Relay transport (phase 4)

The relay lets the Mac and the phone reach each other when they are not on
the same network and Tailscale is not available. Both sides dial **out**
to the relay; neither side accepts inbound connections, so no ports are
opened anywhere. It works on mobile data, restricted Wi-Fi, and different
networks.

- **Relay URL:** configured by the user, never hardcoded in the public
  repo. Android reads it from `android/relay.properties` (gitignored,
  `relay.url=wss://…`, see `relay.properties.example`); the Mac reads
  `~/.config/motomirror/relay.json` (`{"url": "wss://…"}`) or the
  `MOTOMIRROR_RELAY_URL` env var. Absent on either side = relay disabled
  on that side. The relay itself is a WebSocket server at
  `wss://<relay-host>/mirror`, plus `GET /health` → `{"status":"ok"}`.
- **Handshake:** the first text frame from each client MUST be:
  ```json
  {"type":"relay_hello","role":"phone"|"mac","token":"<pairing token>"}
  ```
  The relay never forwards `relay_hello`. It pairs connections by token:
  it computes `SHA-256(token)` as the pairing key and never stores or
  logs the raw token. When a `phone` and a `mac` with the same key are
  both connected, it bridges them — every subsequent frame (text or
  binary) is forwarded unchanged in both directions. Only one pair per
  token at a time; a new connection for the same role + token replaces
  the old one (the old one is closed). A connection that is unpaired
  after 60 s is closed. Max frame sizes are the §1 limits (64 KiB text,
  4 MiB binary); oversize frames close the connection.
- **After pairing, the relay is transparent:** the phone and the Mac speak
  `motomirror-companion/1` exactly as on a direct WebSocket (`hello`,
  `pair`, `start_mirror`, …). The relay does not parse, store, or log
  frame contents; it logs only connect / disconnect / pair events, with a
  truncated key hash (first 8 hex chars).
- **Phone behaviour:** when `MirrorService` starts and a relay URL is
  configured, it dials the relay and holds the connection (re-dialling
  with backoff if it drops). That covers both the boot/app-launch start
  and the FCM-wake start (§2.7). When no relay URL is configured, the
  phone never dials out (v1 behaviour).
- **Mac behaviour (transport selection):** the Mac tries, in order (see
  §3 step 2): direct (NSD LAN, then Tailscale peer IP, then stored
  endpoint) → relay (if configured) → FCM wake (if configured) → retry
  alternating relay and direct with `ReconnectPolicy` backoff. The FCM
  wake is sent at most once per wake attempt. If neither relay nor FCM
  is configured, the Mac retries the direct connect only.
- **Trust model (honest):** the relay sees the pairing token (it must, to
  pair) and can see and modify the frames it forwards — the companion
  protocol has no end-to-end encryption in v1. It runs on the user's own
  server (Mac mini) and is reached only via Cloudflare Tunnel +
  Cloudflare Access (only the user's email), so exposure is limited to
  the user's own infrastructure. Do not expose the relay port publicly
  without Access in front of it. A `wss` (TLS) variant of the companion
  protocol is future work; the relay leg itself is TLS via Cloudflare
  (`wss://`).

## 3. Session lifecycle

1. Mac resolves the phone (stored endpoint, NSD discovery, or Tailscale peer
   IP).
2. Mac opens the WebSocket. The listening service accepts the connection
   immediately — this is the direct-connect wake path (phase 1). If the
   service is asleep/killed, the Mac wakes it and retries the connect
   with backoff (reuse `ReconnectPolicy`: 10 attempts, 1 s → 30 s cap).
   The full wake/connect order is: direct (stored endpoint, NSD, or
   Tailscale peer IP) → relay (§2.8, if a relay URL is configured) →
   FCM wake (§2.7, if configured — sent at most once per wake attempt)
   → retry alternating relay and direct with backoff. With neither relay
   nor FCM configured, the Mac retries the direct connect only.
3. `hello` (+ token). On `not_paired`, the Mac prompts for the 6-digit
   pairing code shown in the companion app and sends `pair`.
4. Normal session: `start_mirror` / input / agent calls / `ping` heartbeat
   (every 15 s).
5. Idle timeout: if no message arrives for 120 s, the phone stops the
   encoder and virtual display but keeps the socket; after a further 120 s
   of silence it closes the socket and returns to dormant listening. The
   Mac's `stop_mirror` is the normal path; the timeout is the safety net.
6. On socket error/close, the Mac treats it exactly like a scrcpy exit:
   `ScrcpyStatus.failed` → the `AppModel` reconnect flow.

## 4. Screenshot decision

One-shot capture is awkward: `MediaProjection` needs a live session.

- **While a mirror session is running**, the Mac takes screenshots from its
  last decoded frame. It does not ask the phone.
- **While not mirroring**, the phone-side `screenshot` message starts a 1 s
  one-shot capture using the held `MediaProjection` session (if the service
  holds one) and stops it again, then returns the PNG as a binary `0x03`
  frame plus `screenshot_result`. If no capture session is held, the phone
  replies `capture_denied` and the Mac tells the user to grant screen
  capture on the phone first.

## 5. Versioning and future work

- The protocol version is `1`. A v2 may add a second TCP socket for video
  only (if Wi-Fi latency proves bad), or switch audio to AAC. V1 clients
  ignore unknown message types and unknown binary kinds.
- Audio (`0x02`, Opus) is phase 2 and optional. The v1 Mac ignores audio
  frames. If Opus proves awkward, a later revision may use AAC instead —
  AAC decodes natively on the Mac via `AVAssetWriter` without extra work.
- FCM wake is phase 4, **implemented** (see §2.7): the Mac sends a
  high-priority FCM data message to wake the phone's listening service,
  and the phone registers its FCM token at pairing / hello. It needs a
  Firebase project and a service-account key the user provides (see
  `docs/SETUP-COMPANION.md`); without them the app falls back to the
  direct-connect wake (phase 1), which stays the primary wake path for
  the LAN/tailnet case.
- Relay transport is phase 4, **implemented** (see §2.8, `relay/`): a
  small WebSocket relay on the user's Mac mini, reached via Cloudflare
  Tunnel, that pairs the phone and the Mac by pairing token when they
  cannot reach each other directly. No inbound ports on either side.
- `wss` (TLS with a self-signed certificate pinned at pairing) is a future
  option before the companion port is ever reachable from the public
  internet. Out of scope for v1.

## 6. Canned transcript

A complete pairing + hello + mirror + input + screenshot + stop session.
`C → S` is a Mac text frame; `S → C` is a phone text frame; `S ⤳ C` is a
phone binary frame. `id` values are client-chosen.

```
C → S  {"type":"hello","client":"motomirror-mac/1.0","want":["video"]}
S → C  {"type":"hello_result","ok":false,"error":"not_paired",
        "message":"This Mac has never been paired with this phone."}

C → S  {"type":"pair","id":"p1","code":"482916"}
S → C  {"type":"pair_result","id":"p1","ok":true,
        "token":"v8Qd2xK9mR4tY7wZ1aB3cD5eF6gH8jK0lM2nO4pQ6rS8tU0vW2xY4zA6bC8dE"}

C → S  {"type":"hello","id":"h1","client":"motomirror-mac/1.0",
        "token":"v8Qd2xK9mR4tY7wZ1aB3cD5eF6gH8jK0lM2nO4pQ6rS8tU0vW2xY4zA6bC8dE",
        "want":["video"]}
S → C  {"type":"hello_result","id":"h1","ok":true,"locked":false,
        "device":{"id":"moto-g85-7f3a","model":"Moto G85","manufacturer":"motorola",
        "androidVersion":"15","sdk":"35","abi":"arm64-v8a",
        "screen":{"width":1080,"height":2400,"density":400},
        "battery":{"level":72,"status":"Discharging","temperatureCelsius":28.5},
        "storage":{"totalBytes":274877906944,"availableBytes":198070406144}}}

C → S  {"type":"start_mirror","id":"m1",
        "quality":{"maxSize":1440,"bitrateMbps":8,"maxFps":60,
        "audio":false,"screenOff":false,"stayAwake":true},
        "record":false}
S → C  {"type":"start_mirror_result","id":"m1","ok":true,"width":1080,"height":2400}
S ⤳ C  binary 0x01  <pts=1042 flags=0x01> 00 00 00 01 67 64 00 28 … (keyframe, SPS/PPS + IDR)
S ⤳ C  binary 0x01  <pts=1059 flags=0x00> 00 00 00 01 41 9a … (P-frame)
S ⤳ C  binary 0x01  <pts=1075 flags=0x00> 00 00 00 01 41 9a … (P-frame)

C → S  {"type":"ping","id":"pg1","t":1712345678901}
S → C  {"type":"pong","id":"pg1","t":1712345678901}

C → S  {"type":"input_tap","id":"t1","x":540,"y":1200}
S → C  {"type":"input_tap_result","id":"t1","ok":true}

C → S  {"type":"ui_dump","id":"u1"}
S → C  {"type":"ui_dump_result","id":"u1","ok":true,
        "elements":[{"text":"Settings","resourceId":"com.android.settings:id/title",
        "contentDescription":null,"className":"android.widget.TextView",
        "bounds":{"x":48,"y":210,"width":984,"height":96},"clickable":true,"enabled":true}]}

C → S  {"type":"apps_current","id":"a1"}
S → C  {"type":"apps_current_result","id":"a1","ok":true,
        "package":"com.android.settings","activity":".Settings"}

C → S  {"type":"launch_app","id":"l1","package":"com.android.chrome"}
S → C  {"type":"launch_app_result","id":"l1","ok":true,
        "component":"com.android.chrome/com.google.android.apps.chrome.Main"}

S → C  {"type":"event","name":"app_changed","package":"com.android.chrome"}

C → S  {"type":"input_key","id":"k1","key":"BACK"}
S → C  {"type":"input_key_result","id":"k1","ok":true}

C → S  {"type":"input_key","id":"k2","key":"KEYCODE_F1"}
S → C  {"type":"input_key_result","id":"k2","ok":false,"error":"unsupported",
        "message":"Companion mode supports BACK, HOME, RECENTS, POWER, VOLUME_UP and VOLUME_DOWN only. Arbitrary keycodes need adb."}

C → S  {"type":"screenshot","id":"s1"}
S ⤳ C  binary 0x03  <width=1080 height=2400> 89 50 4E 47 0D 0A 1A 0A … (PNG)
S → C  {"type":"screenshot_result","id":"s1","ok":true,"width":1080,"height":2400}

C → S  {"type":"stop_mirror","id":"m2"}
S → C  {"type":"stop_mirror_result","id":"m2","ok":true}

C → S  {"type":"bye","reason":"user stopped mirroring"}
```

## 7. Test vectors (for unit tests)

- `hello` without a token against an unpaired phone → `hello_result`
  `{ok:false, error:"not_paired"}`.
- `hello` with a wrong token → `hello_result` `{ok:false, error:"not_authorized"}`.
- `pair` with a wrong code → `pair_result` `{ok:false, error:"not_authorized"}`.
- `input_key` with `KEYCODE_F1` → `input_key_result` `{ok:false, error:"unsupported"}`.
- A binary video frame with kind `0x01`, flags `0x01`, and no SPS/PPS
  before the IDR is still accepted (decoder buffers until the first
  keyframe); a frame with an unknown kind byte is ignored, not fatal.
- A text frame over 64 KiB or a binary frame over 4 MiB is a protocol
  error and the socket is closed.
- `ui_dump` element bounds use physical pixels (same coordinate space as
  `input_tap` / `input_swipe`).
