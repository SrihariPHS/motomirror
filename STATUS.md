# MotoMirror phone-use-companion — STATUS

Updated: 2026-12-08. Host is the Mac mini (`mini`, 192.168.7.229); repo
`~/workspace/motomirror` there, branch `phone-use-companion`, pushed to
origin. This session worked from the MacBook Air over SSH; all phone
verification ran on the mini via `adb -s ZY22K8ZRM8` + the relay.

## Step 0 facts (brief vs reality)

- Phone on USB **to the mini**: Moto G85 5G, SDK 36, serial ZY22K8ZRM8 ✓.
  An emulator is also attached on the mini — always pass the serial.
- Relay launchd `com.srihari.motomirror-relay` on mini running, TCP 8765,
  config `~/.config/motomirror/companion.json` ✓. Phone connected ✓.
- Firebase files do **not** exist on either machine (searched both homes):
  no `companion/app/google-services.json`, no
  `~/.config/motomirror/fcm-service-account.json`. Project
  `motomirror-companion` therefore unverified here — see NEEDS USER.
- Tailscale on phone is off (no Android peer online in tailnet).
- Android build on mini needs official Gradle 8.10 at `~/gradle-8.10` +
  fresh `GRADLE_USER_HOME` (`~/.gradle` is TCC-blocked over SSH; brew
  gradle's native lib fails to load on this OS).

## Works (verified on the real phone this session)

- **P1 unlock consent**: Allow (once / 30-min grant) / Deny prompt over the
  system credential prompt; grant skips only the Allow tap, never the
  credential; audit log + `unlockStatus`; home-screen log + Revoke button.
  Verified states: prompt shown ✓ · user Allow ✓ · credential confirmed →
  unlocked (event + `locked=false` observed) ✓ · credential cancelled →
  `denied: credential entry cancelled` ✓ · Deny button →
  `denied: user denied the unlock request` ✓ · no response →
  `timeout: user did not respond...` exit 1 ✓ · already unlocked →
  immediate `already-unlocked` ✓. (Deny/timeout taps were simulated via
  the companion/adb where a finger was not available — labelled as such;
  the first Allow and one credential confirmation were the user's.)
  Bugs found+fixed along the way: unlock blocked the single command
  worker; RelayClient read loop blocked in `handle()` (→ async dispatch).
- **P2 transport**: parallel candidate racing (LAN/Tailscale/tunnel) with
  jittered backoff, transport/connect/RTT in status+UI; stale-peer fast
  fail (send-error close). FCM wake implemented end-to-end (Android
  messaging service, relay token registry, Swift HTTP v1 sender, queued
  offline unlock, push→connected metric both sides) but **inert until
  Firebase files land** — verified clean errors: `wake`/`unlock-request`
  while offline → "FCM wake is not configured on this relay...".
  `wake` while connected → "phone already connected".
- **P3 speed/UX**: `e1..` element ids, batched `act` with change report
  (verified live), home screen: transport+latency, Tailscale open button,
  permission checklist (Accessibility/screen-capture/notifications/battery/
  FCM), grant log + revoke. Reconnect automatic (network callback +
  backoff+jitter).
- **P4 skill/CLI**: `state`, `act`, `unlock-request`, `wait-unlock`,
  `ping`, `wake`, `benchmark`; MCP `companion_unlock` (reason/timeout/
  grant), `companion_unlock_status`, `companion_act`. SKILL.md rewritten
  companion-first, installed at `~/.agents/skills/phone-use` on Air+mini.
- Swift: build OK, 169 tests pass. Android: `assembleDebug` OK on mini.

## Measured latencies (2026-12-08, mini relay ↔ Moto G85)

| Path | Number | How |
| --- | --- | --- |
| LAN | ping median **5.9 ms** (5 samples 5.2–8.6) | `companion ping` (incl. fresh auth/control conn per call) |
| LAN | phone connect 33–122 ms, RTT 15–16 ms | `deviceInfo` / `benchmark` |
| LAN | snapshot ~40 ms class | docs history + live smoke |
| Tailscale | **not measured (phone off)** | Mac-side TCP to own TS addr 1.2–2.9 ms is NOT the phone path |
| Tunnel | **not configured** | no hostname/cloudflared ingress for 8765 set up |
| Push→connected | not measurable until FCM files exist | metric implemented both sides |

## Broken / missing / honest gaps

- FCM live path needs the two Firebase files (NEEDS USER #1). Until then
  wake-on-push is code-complete but inert; app falls back to persistent
  connection (boot: short-lived only when a push token exists).
- Full allow+authenticate success *CLI* result: phone-side event verified
  (`unlocked | system credential confirmed`), but that run predated the
  async-dispatch fix and its CLI reply was lost. One user finger-tap on a
  fresh `unlock-request` closes it (NEEDS USER #2).
- Tailscale + tunnel phone-path benchmarks pending (#3, #4).
- Timeout audit log can double-entry when activity and dispatcher
  deadlines race (mitigated with +2 s grace; cosmetic only).
- `benchmark` lists every local relay address (relay binds all
  interfaces) — labels are per-address, phone path is the `phone` line.

## NEEDS USER

1. **Firebase files** (blocks live FCM): `companion/app/google-services.json`
   for project `motomirror-companion` (app id
   `com.srihari.motomirror.companion`) + service-account key at
   `~/.config/motomirror/fcm-service-account.json` **on the mini**. Or say
   "create the project" and give the Google account steps only you can do
   (no password entry by agent). Then: rebuild APK, reinstall, open app
   once, restart relay, `companion wake` test.
2. **One finger unlock**: run/ask for `motomirrorctl companion
   unlock-request` on the mini, tap Allow once, authenticate. Confirms the
   clean `unlocked` CLI result end-to-end.
3. **Tailscale on the phone**: open Tailscale (companion home screen has
   the button), sign in to the tailnet, connect. Then LAN↔Tailscale
   failover + RTT can be benchmarked for real.
4. **Cloudflare Tunnel decision**: confirm domain/hostname for the
   fallback (`*.example.com` → mini:8765 via cloudflared TCP ingress) and
   add it to the phone's host list; agent then benchmarks it.
5. **Motorola battery**: set MotoMirror Companion battery to
   "Unrestricted" (Settings → Apps) if not already — helps the service
   survive; app checklist shows optimization state.
6. After any future APK install/force-stop: re-enable Accessibility
   (Android turns it off) — one tap in the companion app's checklist.

## Log

- Step 0 audit → P1 unlock (2 blocking bugs found+fixed) → P3 parallel
  connect/RTT/eids/act/UI → P2 FCM code + offline queue → P4 skill/CLI/MCP.
- Commits on `phone-use-companion`: b980c1b (P1+P3 core), then FCM+P4.
