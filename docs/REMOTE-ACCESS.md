# Remote access to your phone

The companion app lets an agent reach the phone without USB and without
Wireless debugging. The phone dials out to a relay on the Mac, so the phone
needs no inbound port, and the Mac never needs to be on the phone's network.

```text
  agent / motomirrorctl
          │  TCP 8765 (localhost)
          ▼
   MotoMirror relay  ◀──── outbound TCP ────  companion app on the phone
   (launchd, Mac)                              (accessibility service)
```

Every connection is authenticated with the pairing token using a nonce
challenge and HMAC-SHA256: the token itself never crosses the wire.

## Pairing

The relay prints a one-time 6-digit **pairing code** next to the token. In the
app, type the code and press **Pair with code**: it finds the relay over
Bonjour (or uses the address already in the host field) and redeems the code
for the token. No host, port, or token typing. The code is invalidated after
one successful pair; restart the relay to get a new one.

Authentication itself is challenge-response (HMAC-SHA256), so the token is
never sent over the wire.

## Unlocking, with consent

`motomirrorctl companion unlock-request [REASON] [--timeout SECS]
[--grant-minutes N]` (alias `unlock`; MCP `companion_unlock`;
`companion wait-unlock` polls `unlockStatus`) drives a two-step consent
flow, and the agent never sees, stores or types the credential:

1. The phone shows **"Agent requests access"** - **Allow for N minutes**,
   **Allow once**, or **Deny**. While a grant from an earlier Allow is
   active this tap is skipped; the credential prompt never is.
2. The system PIN/pattern/biometric prompt appears: **the user
   authenticates to Android directly**.

The command waits (default 120 s) and returns `unlocked`, or a clean
`denied: ...` / `timeout: ...` error (exit 1). Every request, grant, denial,
expiry and revoke is audit-logged on the phone (`unlockStatus` exposes
lock state, grant and the log; the home screen shows the log and a
**Revoke unlock grant** button). Password fields are redacted from every
snapshot, and the app's **Allow agents to request unlock** switch gates
the whole feature. If the phone is offline but push-registered, the relay
wakes it by FCM and queues the unlock until it reconnects.


`motomirrorctl companion awake --seconds 600` holds a partial wake lock while
an agent works, and `companion release` drops it.

## Same Wi-Fi (default)

1. Start the relay. `motomirrorctl companion serve` prints an address and a
   token, or the launchd service does it on login:

   ```bash
   launchctl print gui/$(id -u)/com.srihari.motomirror-relay
   cat ~/.config/motomirror/companion.json
   ```

2. Install `companion/app/build/outputs/apk/debug/app-debug.apk` on the phone.
3. Open **MotoMirror Companion**. The status card shows the connection, your
   Tailscale address, and which permissions are missing.
4. Enter the pairing code and press **Pair with code** (or type the host,
   port and token under **Relay**), then enable the accessibility service.
5. From the Mac: `motomirrorctl companion status`.

## Anywhere access with Tailscale

Tailscale gives the phone and the Mac one private network even behind
cellular, hotel Wi-Fi or NAT.

1. Install Tailscale on the phone (Play Store or F-Droid) and sign in to the
   same tailnet as the Mac.
2. On the Mac, find the tailnet address:

   ```bash
   motomirrorctl companion addresses
   # 192.168.7.229  lan
   # 100.125.122.90 tailscale
   ```

3. Tell the CLI which address the phone should dial:

   ```bash
   motomirrorctl companion pair --host 100.125.122.90
   ```

4. In the app, enter the relay addresses (Bonjour usually does not cross the
   tailnet). The host field takes a list, so the same phone keeps working at
   home and away:

   ```text
   192.168.7.229,100.125.122.90
   ```

   The app races all configured addresses in parallel (first authenticated
   connection wins; Bonjour discovery only fills in when no address is
   configured), so moving between Wi-Fi and cellular needs no edits.
   Press **Save and connect**.
5. Verify from anywhere: `motomirrorctl companion status`.

Tailscale notes:

- Android allows one active VPN at a time, so another VPN app will displace it.
- Keep Tailscale's "always-on VPN" on and exclude it from battery optimization.
- The relay listens on all interfaces, including the tailnet, so no port
  forwarding or tunnel is needed.
- Prefer `--advertise tailscale` when starting a relay by hand if you want the
  saved config to point at the tailnet address by default.

## Wake-from-anywhere with FCM (live since 2026-12-08)

The app idles with no persistent service. A high-priority FCM data message
(`{"action":"wake","sentAt":...}`) starts `CompanionService` in
short-lived mode: it connects, works, and stops itself after 5 min idle
(or 90 s if it never connects). `motomirrorctl companion wake` asks the
relay to push; the relay also pushes automatically to fulfil an
`unlock-request` made while the phone is offline, queuing the command
until the phone reconnects. Push-to-connected time is measured on both
sides (relay log + `deviceInfo.pushWakeMs` + `benchmark`).

Implemented end to end (Android `MotoMirrorMessagingService`, relay
push-token registry, Swift FCM HTTP v1 sender with openssl-signed JWT,
OAuth token cached between wakes) and **live** on the maintainer's
setup. Measured cold wake (parked service → `companion wake` →
connected): 397–1567 ms relay-side including the OAuth mint on first
use; ~0.5–1 s typical with the token cached.

To enable on a fresh Firebase project:

1. Create/select the project and register the Android app
   `com.srihari.motomirror.companion`. Put the downloaded
   `google-services.json` in `companion/app/` (committed file is fine —
   it is client config, not a credential). The Gradle plugin applies
   itself only when the file is present, so builds stay green without it.
2. Project settings → Service accounts → Generate new private key.
   Put that JSON at `~/.config/motomirror/fcm-service-account.json`
   (mode 600) on the relay machine. It never enters git.
3. Rebuild + reinstall the APK (`adb -s <serial> install -r ...`),
   re-enable the accessibility service (installs turn it off), open the
   app once so it registers its FCM token with the relay (checklist
   "Push wake ✓"), restart the relay
   (`launchctl kickstart -k gui/$(id -u)/com.srihari.motomirror-relay`).
4. Verify: `companion wake` while connected says "already connected";
   `companion call shutdown` parks the service, then `companion wake`
   brings it back (watch `Push-to-connected` in the relay log). Never
   force-stop the app to test this — force-stopped apps cannot receive
   pushes and lose accessibility. Without step 2 the relay starts with
   "FCM wake-on-push disabled" and wake calls fail cleanly.

## Battery

Standby cost is the design's hard constraint:

- **Parked (service stopped): zero relay cost** — no socket, timer,
  wakelock, alarm or periodic work. The system-bound accessibility and
  notification-listener services stay resident (they are how commands
  work) with no periodic wakeups of their own. Wakes arrive only via
  FCM (shared GMS channel; on-device cost only when a push lands).
- **Session window open (≤5 min after last command):** one TCP socket,
  exponential-backoff reconnect (1 s → 120 s, jittered), relay ping
  every 60 s (150 s stale detection), phone ping on a 45 s read timeout.
- Battery **whitelist exemption alone does not make wake reliable**:
  Android's Restricted standby bucket can cancel FCM delivery after
  long idle (GMS `result=CANCELLED`). The fix that works is per-app
  **Battery → Unrestricted** (Settings → Apps → PocketDeck → Battery).
  Opening the app also restores delivery by foreground use. Note the
  measured cold wakes below all followed recent use.

The relay runs as a launchd service (see `scripts/` plist template);
manual `companion serve` also works.

## Speed

Definitions matter — every number below names its clock and scope
(2026-12-08, mini relay ↔ Moto G85, Android 16, LAN unless noted):

- **CLI ping** (`companion ping`, one persistent control connection,
  5 samples, in-process): median **4.8–6.0 ms** per relay→phone→relay
  command round trip. (Earlier 5.9 ms figure included a fresh
  authenticated control connection per sample; process launch excluded
  in both cases.)
- **Phone connect** (`connectMs`, TCP + 2 handshake RTTs, stamped at
  welcome): **15–122 ms** warm-to-cold radio.
- **Phone RTT** (`deviceInfo.rttMs`): phone self-ping sample, refreshed
  only after 45 s of socket silence — an idle-path figure, not active
  command latency. Prefer relay-measured `lastCommandRttMs`
  (`companion status`) for active-path truth.
- **Snapshot** (`companion snapshot`, CLI end-to-end incl. process
  spawn + fresh control connection): **25–45 ms** median for typical
  screens; ~4 s via uiautomator/adb. Transition screens retry twice
  (+600 ms).
- **act batch**: saves round trips, still pays one snapshot walk before
  and after for the change report.
- **Screenshot**: ~173 ms JPEG isolated (1600 px); back-to-back shots
  pay Android's ~1/s accessibility rate limit (one 1.2 s retry).
- **Cold wake** (parked → `companion wake` → connected): **397–1567 ms**
  relay-side including OAuth mint on first use (~0.5–1 s cached);
  phone receipt→connected ~50–200 ms same-clock.
- **Tailscale**: phone joined as direct peer 2026-12-08
  (`active; direct`). ICMP mini↔phone: warm 5–27 ms, cold ~75–107 ms
  (Wi-Fi radio wake). Relay-over-Tailscale app RTT not yet isolated
  (phone prefers LAN at home); tunnel transport is not deployable for
  this raw-TCP protocol (see STATUS.md).

The companion is about 100x faster for repeated UI reads because it uses the
accessibility service directly instead of uiautomator's dump.

## Security

- **Mutual authentication + encryption.** Tokens never cross the wire.
  Both sides prove knowledge of the role token with HMAC-SHA256 over
  fresh nonces (the relay proves itself in its challenge; the phone
  refuses unproven relays, including rogue mDNS responders). After the
  handshake every frame is AES-256-GCM under a session key derived
  from the transcript. There is no legacy token-in-hello path.
- **Role-scoped credentials.** Pairing hands the phone a phone-only
  token, never the master/control token (which never leaves the Mac).
  Pairing codes expire after 5 minutes, are single-use, globally
  rate-limited (1 s between attempts, max 10 attempts). Migration
  note: phones paired before scoping hold the master token; the relay
  dual-accepts it for the phone role until re-paired (check the relay
  log for "migrated master token").
- Secrets live in mode-0600 files under `~/.config/motomirror/` (0700
  dir) on the Mac; on the phone the tokens are Keystore-encrypted.
  The FCM service-account key never enters git; the committed
  `google-services.json` is non-secret client config.
- The relay port (8765) is reachable on all Mac interfaces by design
  (LAN + tailnet). Authentication + encryption protect it, but keep it
  on a LAN/tailnet regardless; never port-forward it.
- Consent: unlock prompts cannot be self-approved by the agent —
  input commands are refused while the prompt awaits the user, and the
  system credential prompt can never be skipped. Password fields
  (text, description and hint) are redacted from snapshots.
- The accessibility service can read the screen and inject input.
  Disable it when you do not want that. Debug builds are debuggable;
  use signed release builds for anything beyond personal sideloading.

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| `No relay configured` | Run `companion serve` once, or pass `--host/--port/--token`. |
| Relay rejects the phone | The token in the app differs from `~/.config/motomirror/companion.json`. |
| Phone never connects | Check the host address the phone can reach (LAN IP vs 100.x), and that the relay is running: `launchctl print gui/$(id -u)/com.srihari.motomirror-relay`. |
| Discovery finds nothing | mDNS is blocked on many guest/VPN networks; type the address instead. |
| Discovery finds the relay but never connects | The Mac advertises on every interface (VM and Docker bridges included) and mDNS hands the phone only one address. Type the LAN or Tailscale address. |
| Accessibility turns off | Installing, force-stopping or updating the app disables it; re-enable in Settings → Accessibility. |
| Snapshot is empty | The phone is locked or on a transition screen; retry or unlock it. |
| Connection works at home but not away | Tailscale is off on the phone, or the host field only has the LAN address. Put both addresses in the field: `192.168.x.x,100.x.y.z`. |
| `wake push sent` but phone never reconnects | Restricted standby bucket cancelling FCM delivery after long idle. Open PocketDeck once, or set Settings → Apps → PocketDeck → Battery → Unrestricted. Test wake with `companion call shutdown` + `companion wake`, never force-stop. |
| Phone unreachable ~5 min after last use | The service parked itself (zero standby by design). `companion wake` (needs FCM live + Push wake ✓ in app) or reopen the app and press Connect. |
| Pairing rejected / code expired | Codes live 5 min, one use, max 10 attempts. Restart `serve` (or the launchd relay) for a fresh code. |
