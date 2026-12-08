# MotoMirror phone-use-companion — STATUS

Updated: 2026-12-08 (session on MacBook Air, real host = Mac mini over SSH;
repo `~/workspace/motomirror` on mini, mirrored at `~/src/motomirror` on Air)

## Where things actually are (Step 0 findings)

- Brief said Mac mini + USB phone + Firebase files present. Reality:
  - This session runs on the MacBook Air; the mini (`192.168.7.229`, SSH host
    `mini`) is the real host: repo at `~/workspace/motomirror`, relay launchd
    service `com.srihari.motomirror-relay` RUNNING (PID 10127, TCP 8765),
    config `~/.config/motomirror/companion.json` present.
  - Phone Moto G85 5G (ZY22K8ZRM8, SDK 36) is on USB **to the mini**, adb OK
    there. An emulator (`emulator-5554`) is also attached on the mini — always
    pass `-s ZY22K8ZRM8`. Companion app v0.1.0 (versionCode 1) installed;
    `motomirrorctl companion status` on mini: **phone connected**.
  - Firebase files do NOT exist on either machine: no
    `companion/app/google-services.json`, no
    `~/.config/motomirror/fcm-service-account.json` (searched both homes).
    Brief's "project motomirror-companion already exists" is unverified here.
    → FCM code will be implemented compile-ready; live push needs those files
    (NEEDS USER below).
  - Tailscale on the phone: no Android peer online in the tailnet (oppo-a96
    offline 7h). Phone Tailscale is off, as brief said.
  - Mini repo was on local `main` (ahead 8 = the companion commits, behind 51
    vs origin/main); switched to tracked `origin/phone-use-companion`
    (10dab27), restored an accidentally deleted `docs/live-emulator.png`.
- Builds:
  - Swift: `swift build` OK, `swift test` 165 tests pass (Air).
  - Android: Air had NO JDK/Gradle/Android SDK (installing via brew).
    Mini has JDK 21 + Android SDK + brew gradle@8, but brew gradle fails to
    load its native lib on this OS; fetching official Gradle 8.10 on mini.
    Existing mini-built `app-debug.apk` (18:14) proves a build path worked.

## Works today (pre-existing, verified by reading + mini status)

- Companion↔relay: outbound TCP, nonce/HMAC auth, pairing code, Bonjour
  discovery, multi-address host list, exponential backoff, network-change
  reconnect, relay heartbeat drops stale phone.
- Commands: snapshot (distilled, password-redacted), tap/longPress/swipe/
  pinch/click/type/paste/scroll/key, screenshot (a11y, rate-limit retry),
  apps/current/launch/openUrl, notifications, clipboard, volume, media,
  keepAwake/releaseAwake, ping/status/deviceInfo.
- CLI: `motomirrorctl companion serve|status|addresses|pair|call|<shortcuts>`
  on mini binary. Skill installed at `~/.agents/skills/phone-use` on mini.
- Unlock today: `unlock` starts UnlockActivity → system credential prompt.
  BUT: returns immediately (agent can't tell granted/denied/timeout), no
  explicit Allow/Deny consent screen, no grant duration, no audit log.

## Broken / missing vs priorities

- P1 unlock consent: no Allow/Deny prompt UI, no time-limited grant, no log,
  no wait-for-unlock result, deny/timeout not reported to agent. EXISTING
  GAP — implementing now.
- P2 wake-on-push: no FCM at all (no dep, no MessagingService, no sender).
  Service is persistent START_STICKY, no idle shutdown, no push→connected
  metric. Candidates tried sequentially with 8 s connect + 45 s auth read
  timeout (slow failover). No tunnel candidate/benchmark. Tailscale pill in
  app opens Tailscale (exists) but no prominent "turn on" button state.
- P3 speed/UX: element ids are numeric `index` only (no e1.. stable ids);
  no batched `act`; no latency/transport label in UI; no consent/grant log
  view; reconnect backoff has no jitter.
- P4 skill/CLI: SKILL.md still adb-first, says "keep phone unlocked"; no
  `unlock-request`/`wait-for-unlock`/`act`/`state` companion commands.
  Installed skill on mini matches repo copy (adb-first).

## Latency measured

- Historical (docs/REMOTE-ACCESS.md, Moto G85 LAN): ping 17–29 ms,
  snapshot 36–85 ms, screenshot 173 ms JPEG. To re-measure this session per
  transport once parallel-connect + RTT reporting land.

## NEEDS USER

1. Phone: plug/leave on USB to mini (already), unlock phone once so adb +
   accessibility survive; enable companion Accessibility + notification
   listener if prompted off (installing new APK turns a11y off — re-enable).
2. Consent test: when agent requests unlock on real phone, a human finger
   must approve + authenticate (biometric/PIN) — agent will trigger prompts;
   state machine will also be verified with simulated taps (honest label).
3. Firebase: provide `companion/app/google-services.json` (project
   `motomirror-companion` if it exists) + service-account key at
   `~/.config/motomirror/fcm-service-account.json` on mini; or confirm we
   may create the project. No password entered by agent.
4. Tailscale on phone: open Tailscale app (companion button) and sign in /
   connect — cannot be done silently.
5. Cloudflare Tunnel (fallback transport): confirm domain/hostname + that
   `cloudflared` TCP ingress to mini:8765 is wanted; then benchmark.

## Log

- 2026-12-08 Step 0 done. Implementing P1→P3→P2→P4 code-side, verifying on
  the real phone via mini (adb -s ZY22K8ZRM8 + relay CLI).
