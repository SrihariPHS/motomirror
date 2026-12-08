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

   The app tries each address in order, then falls back to Bonjour discovery,
   so moving between Wi-Fi and cellular needs no edits. Press **Save and
   connect**.
5. Verify from anywhere: `motomirrorctl companion status`.

Tailscale notes:

- Android allows one active VPN at a time, so another VPN app will displace it.
- Keep Tailscale's "always-on VPN" on and exclude it from battery optimization.
- The relay listens on all interfaces, including the tailnet, so no port
  forwarding or tunnel is needed.
- Prefer `--advertise tailscale` when starting a relay by hand if you want the
  saved config to point at the tailnet address by default.

## Wake-from-anywhere with FCM (implemented; needs Firebase files)

The app idles with no persistent service. A high-priority FCM data message
(`{"action":"wake","sentAt":...}`) starts `CompanionService` in
short-lived mode: it connects, works, and stops itself after 5 min idle
(or 90 s if it never connects). `motomirrorctl companion wake` asks the
relay to push; the relay also pushes automatically to fulfil an
`unlock-request` made while the phone is offline, queuing the command
until the phone reconnects. Push-to-connected time is measured on both
sides (relay log + `deviceInfo.pushWakeMs` + `benchmark`).

Implemented end to end (Android `MotoMirrorMessagingService`, relay
push-token registry, Swift FCM HTTP v1 sender with openssl-signed JWT),
but **inert until the Firebase files exist**:

1. Put `google-services.json` in `companion/app/` (project
   `motomirror-companion`, Android app `com.srihari.motomirror.companion`).
   The Gradle plugin applies itself only when the file is present, so
   builds stay green beforehand.
2. Put the service-account key at
   `~/.config/motomirror/fcm-service-account.json` on the relay machine.
3. Rebuild + reinstall the APK, open the app once so it registers its FCM
   token with the relay (sent in `hello`), restart the relay.
4. Verify: `companion wake` while connected says "already connected";
   force-stop the app, then `companion wake` sends a push and the status
   shows the phone reconnecting. Without step 2 the relay starts with
   "FCM wake-on-push disabled" and wake calls fail cleanly.

## Battery

- Allow **Ignore battery optimization** in the app (it opens the system
  dialog).
- Motorola's own battery manager may still kill background apps: set the
  companion to **Unrestricted** in Settings → Apps → MotoMirror Companion →
  Battery.
- The relay connection uses one TCP socket with exponential backoff
  (1 s → 120 s) and a 45 s heartbeat, so a dropped network is cheap.

## Speed

Measured on a Moto G85 (Android 16) over the local network, 5-run medians
through the CLI:

| Operation | Companion app | adb path |
| --- | --- | --- |
| ping | 17-29 ms | - |
| status | 16 ms | 365 ms (`info`) |
| UI snapshot (40 elements) | 36-85 ms | 4009 ms (`ui snapshot`) |
| key home | 19 ms | - |
| screenshot | 173 ms JPEG / 415 ms PNG (1600 px) | - |

2026-12-08 re-measure (mini relay, Moto G85 on LAN): CLI `companion ping`
median 5.9 ms (includes a fresh authenticated control connection per call);
phone-reported connect 33-122 ms, RTT 15-16 ms. Relay candidates now race
in parallel (LAN/Tailscale/tunnel), so a dead first address adds ~0 ms.
Tailscale phone-path and tunnel numbers are pending the phone joining the
tailnet / a tunnel hostname being configured; Mac-side TCP to its own
Tailscale address is ~1-3 ms, which is NOT the phone path.

The companion is about 100x faster for repeated UI reads because it uses the
accessibility service directly instead of uiautomator's dump. Android rate-limits
accessibility screenshots to roughly one per second; the command retries once.

## Security

- The pairing token is a shared secret. It lives in app-private storage on the
  phone and in `~/.config/motomirror/companion.json` on the Mac.
- Authentication is challenge-response (HMAC-SHA256); the token is never sent.
- The relay listens on TCP 8765 on every interface. Keep it on your LAN or a
  tailnet. Do not port-forward it to the public internet.
- The accessibility service can read the screen and inject input. Disable it
  when you do not want that.
- The companion cannot bypass the phone's lock screen. A locked phone exposes
  only what the lock screen shows.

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
