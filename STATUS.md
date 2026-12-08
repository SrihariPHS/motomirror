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
- Firebase files did not exist initially. **Created 2026-12-08** on the
  mini (user supervised): project `motomirror-companion`
  (`adclauai@gmail.com`; the edu Workspace account is blocked from
  Firebase), Android app `com.srihari.motomirror.companion` registered,
  `google-services.json` in `companion/app/`, service-account key at
  `~/.config/motomirror/fcm-service-account.json` (600). **FCM is LIVE.**
- Tailscale on phone was off (no Android peer online in tailnet). **2026-12-08 later: user signed in on the phone; peer `oppo-a96` 100.87.254.97 now ACTIVE, direct peer-to-peer.**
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
  offline unlock, push→connected metric both sides). **LIVE since
  2026-12-08**: cold wake after `shutdown` reconnects in 515–1567 ms
  (relay log); queued offline unlock verified E2E (push → flush after
  welcome → consent prompt → Deny → CLI `denied: ...`). Caveat: idle
  delivery in Restricted standby bucket — see gaps.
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
| Tailscale | ICMP mini↔phone (direct): warm **5–27 ms**, avg 34.8 ms; first/colds ~**75–107 ms** (Wi-Fi radio wake) | `ping 100.87.254.97` + `tailscale ping` (direct via 192.168.4.83); companion still prefers LAN at home, TS is the anywhere path |
| Tunnel | **not configured** | no hostname/cloudflared ingress for 8765 set up |
| Push→connected | **515–1567 ms** relay-side (request→connected incl. OAuth mint); phone receipt→connected 192 ms; FCM transit ~289 ms | `companion wake` after `shutdown`; relay log `Push-to-connected` |

## Broken / missing / honest gaps

- FCM delivery while the app sits idle in Android's **Restricted standby
  bucket** (bucket 5): GMS logs `result=CANCELLED`, wake dropped. Recent
  foreground use re-enables delivery (all successful cold wakes followed
  recent use). Proper fix: user toggle **Settings → Apps → MotoMirror
  Companion → Battery → Unrestricted** (adb `deviceidle whitelist` +
  `am set-standby-bucket` do not lift it on this user build). Only
  remaining functional gap.
- Full allow+authenticate success CLI result: DONE 2026-12-08 (clean
  `unlocked:true` JSON, grant active).
- Tailscale relay-over-TS app RTT pending a TS-only run (#3 follow-up); tunnel benchmark pending (#4).
- Timeout audit log can double-entry when activity and dispatcher
  deadlines race (mitigated with +2 s grace; cosmetic only).
- `benchmark` lists every local relay address (relay binds all
  interfaces) — labels are per-address, phone path is the `phone` line.

## NEEDS USER

1. ~~Firebase files~~ DONE 2026-12-08 (project + Android app created on
   mini Chrome via cu-core, both files in place, FCM live).
2. ~~One finger unlock~~ DONE 2026-12-08: user tapped Allow +
   authenticated; CLI returned clean `unlocked:true, state:unlocked,
   detail:credential confirmed`, grant active.
3. ~~Tailscale on the phone~~ DONE 2026-12-08: signed in, peer active
   direct (see latency table). Optional follow-up: force TS-only run
   (remove LAN from phone host list temporarily) to measure relay-over-TS
   app RTT; tunnel-level numbers above are the honest proxy until then.
4. **Cloudflare Tunnel**: assessed 2026-12-08 — a plain
   `*.inkwork.studio → tcp://localhost:8765` ingress does NOT work for the
   companion's raw-TCP socket (Cloudflare edge needs a WARP/cloudflared
   client on the phone). Tailscale direct already covers anywhere-access,
   so tunnel fallback is deferred unless a WS transport is built. No
   broken hostname was registered.
5. ~~Motorola battery whitelist~~ DONE 2026-12-08 (adb). Still wanted:
   per-app **Battery → Unrestricted** toggle (Settings) to lift the
   Restricted bucket so idle FCM delivery is reliable (see gaps).
6. After any future APK install/force-stop: re-enable Accessibility
   (Android turns it off) — one tap in the companion app's checklist.

## Log

- Step 0 audit → P1 unlock (2 blocking bugs found+fixed) → P3 parallel
  connect/RTT/eids/act/UI → P2 FCM code + offline queue → P4 skill/CLI/MCP.
- Commits on `phone-use-companion`: b980c1b (P1+P3 core), 1a3074d (FCM+P4),
  c700ef7 + 2af6ded (status), then hardening batch (async-send crash
  guard, network-callback guard, flush-after-welcome, delayed shutdown,
  google-services.json in repo).
