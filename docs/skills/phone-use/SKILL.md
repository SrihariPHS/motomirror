---
name: phone-use
description: Observe and drive a real Android phone through the PocketDeck companion app (no USB, no Wireless debugging): state with stable element ids, batched acts with a change report, screenshots, and consent-based unlock-request/wait-for-unlock. Use when a task needs the phone's UI, apps, notifications, or screen, or when the user says "use my phone", "open it on my phone", "check my phone", "tap", "type", "unlock my phone", or "mirror".
---

# Phone use (companion first)

Drive the phone through `motomirrorctl companion …` (Mac relay + companion
Android app over its outbound connection), or the MCP tools
`companion_*`. Think of it as a small computer with a single window:
observe, act on one thing, observe again. `adb` still works for installs,
files and logcat; it is no longer needed for control.

## Connect first

```bash
motomirrorctl companion status      # relay reachable? phone connected?
motomirrorctl companion ping        # 5 RTTs through relay->phone, median ms
motomirrorctl companion benchmark   # TCP connect per relay address + phone transport
```

- `phone connected: moto g85 5G` — good to go.
- `relay reachable, no phone connected` — the app is not running/reachable.
  Try `companion wake` (FCM push, needs Firebase configured on the relay;
  when it is not, it says so cleanly). Otherwise ask the user to open the
  PocketDeck app on the phone and press Connect.
- `No pairing token` — run `motomirrorctl companion serve` once on the Mac
  (or start the launchd relay) and pair the app with the 6-digit code it
  prints.

Transports, fastest first: LAN, Tailscale. The phone races all
configured addresses in parallel; you never pick one by hand. The
phone-side host field may list several (`192.168.x.x,100.x.y.z,…`).
(Any non-private hostname is raced too, but no tunnel hostname is
currently deployable — Cloudflare-style TCP ingress does not carry this
raw-TCP protocol without a phone-side tunnel client; see STATUS.md.)

## The loop: state → act → verify

```bash
motomirrorctl companion state                 # screen + elements with e-ids
motomirrorctl companion tap --index 3         # act on element #3 (e4)
motomirrorctl companion state                 # verify the screen changed
```

`state` (alias `snapshot`) prints JSON: `package`, `elementCount`, and
`nodes[]` with `index`, `eid` (`e1`, `e2`, …), `text`/`desc`/`id`,
`x/y/w/h`, and flags (`clickable`, `editable`, `scrollable`, …):

```json
{"package":"com.android.settings","elementCount":17,
 "nodes":[{"index":0,"eid":"e1","class":"android.widget.ImageButton",
           "desc":"Navigate up","x":0,"y":140,"w":140,"h":133,"clickable":true}]}
```

- `#N` (`--index N`) and `e{N+1}` (`--eid e12`) target that element in the
  *last explicit `state`/`snapshot` the phone took*, resolved on-device —
  plus `--text`, `--id`, `--desc`, or `--x/--y` selectors.
  Re-read state after every action; if the screen changed since, an
  index/eid may hit the wrong element or error "take a snapshot first".
- Password fields are redacted before they leave the phone. Never ask to
  read a credential field.

### Batched act (preferred for predictable sequences)

One call, several actions, with a change report as verification:

```bash
motomirrorctl companion act --file /tmp/actions.json
# [{"cmd":"launch","args":{"package":"com.android.settings"}},
#  {"cmd":"tap","args":{"text":"Battery"}},
#  {"cmd":"type","args":{"text":"hello"}}]
```

Result: per-action ok/error (stops at first failure) plus `changed` —
package before/after, element counts, and labels that appeared/gone.
A batch that failed part-way exits non-zero (CLI) / `isError` (MCP).
The CLI/MCP client timeout is raised automatically for batches
(phone allows 130 s). `unlock`/`shutdown` are not allowed inside a
batch — run them as their own calls.
If `changed.summary` does not say what you expected, take a fresh `state`
before acting again. Do not fire blind tap sequences through screens you
have not seen.

## Commands (companion CLI)

| Goal | Command |
| --- | --- |
| See screen as elements | `companion state [--max N] [--json]` |
| Screenshot | `companion screenshot --out /tmp/phone.jpg` |
| Tap / long-press | `companion tap --index N\|--eid e12\|--text T\|--id ID\|--x X --y Y` · `longpress …` |
| Type (unicode ok) | `companion text "hello"` · `paste TEXT` |
| Key / global | `companion key back\|home\|recents\|notifications\|quickSettings\|lock\|screenshot` |
| Scroll / swipe / pinch | `companion scroll down\|up\|left\|right` · `swipe X1 Y1 X2 Y2` · `pinch SCALE` |
| Wait for UI | `companion wait --text "Downloaded" --timeout 20` |
| Batch | `companion act --file actions.json\|--args '[…]'` |
| Apps | `companion apps current\|launch` · `companion current` · `companion open URL` |
| Notifications / clipboard / volume / media | `companion notifications\|clipboard\|volume get\|set --level N\|media …` |
| Ping / benchmark | `companion ping` · `companion benchmark` |
| Wake a sleeping phone | `companion wake` (FCM push; needs relay FCM key) |
| Park (stop service) | `companion call shutdown` — phone goes idle at zero relay cost; a later `wake` revives it (cold wake ≈0.4–1.6 s measured). Only park when FCM is live and the app shows Push wake ✓, else the phone stays unreachable until opened by hand |
| Unlock (consent) | `companion unlock-request [REASON] [--timeout SECS] [--grant-minutes N]` |
| Poll unlock state | `companion wait-unlock [--timeout SECS]` · `companion call unlockStatus` |
| Keep screen on | `companion awake --seconds 600` · `companion release` |
| Any command | `companion call CMD [--args JSON] [--timeout SECS] [--json]` |

MCP equivalents: `companion_status`, `companion_snapshot`,
`companion_tap`, `companion_text`, `companion_key`,
`companion_screenshot`, `companion_notifications`,
`companion_unlock` (waits; args reason/timeoutSeconds/grantMinutes),
`companion_unlock_status`, `companion_act`, `companion_wake`, `companion_keep_awake`.
Client config:

```json
{ "mcpServers": { "motomirror": {
  "command": "/Users/srihari/.local/bin/motomirrorctl", "args": ["mcp"] } } }
```

## Unlocking, with consent (never type a credential)

When the phone is locked, `unlock-request` runs this flow — the agent
never sees, stores or types the PIN/password/pattern, and nothing tries
to bypass the keyguard:

1. Phone shows **“Agent requests access”** with **Allow for N minutes** /
   **Allow once** / **Deny** (skipped while a grant from an earlier Allow
   is still active — the *credential* prompt is never skipped).
2. User authenticates with the system's own fingerprint/face/PIN prompt.
3. Agent gets `unlocked`, or a clean error: `denied: …` /
   `timeout: …` (exit 1). `wait-unlock` polls `unlockStatus` (locked,
   grant, audit events) for scripts that requested earlier.

Rules:

- The Allow tap and the authentication are the **user's**, on the device.
  If nobody responds you will get `timeout:` — report it, don't retry-loop.
- A grant lasts `--grant-minutes` (default 30) and only skips step 1.
  The user can revoke it in the app (Unlock consent log → Revoke).
- If it returns `denied: unlock requests are disabled…`, the user turned
  the app's "Allow agents to request unlock" switch off. Ask them to
  re-enable it in PocketDeck; do not work around it.
- While a consent prompt is up, input commands (tap/type/swipe/key/…)
  are refused with `denied: … awaiting the user` — that is by design so
  the agent cannot tap its own Allow button. Observation
  (`state`/`unlockStatus`) still works.
- Offline (queued) unlock expires after ~115 s waiting for the phone to
  wake+reconnect, then `timeout:` — the prompt wait itself is the
  `--timeout` you passed (default 120 s).
- Keep the phone awake during long tasks with `companion awake`.

## adb fallback (still handy)

```bash
motomirrorctl devices --json
motomirrorctl shell 'dumpsys battery'          # raw adb shell
motomirrorctl files push/pull/ls …             # file transfer
motomirrorctl logcat -n 100
```

Use adb for installing APKs and logcat. UI control through the companion
is ~100× faster than uiautomator dumps (snapshot ≈25–45 ms CLI-end-to-end
vs ≈4 s) and works with the phone away from the Mac (LAN/Tailscale + FCM wake).

## Rules of thumb

- One action (or one `act` batch), then re-observe via the change report.
- Prefer the front door: `apps launch PACKAGE` / `open URL` over tapping
  through menus; `--text`/`--id` selectors over coordinates when stable.
- Scrolling: `scroll down` means “show me what is further down”.
- Destructive or public actions (delete, send, pay, post) need the user's
  confirmation unless they explicitly asked for that outcome.
- Never type a password you were not given; ask the user to enter secrets
  on the phone. Password fields never leave the device.
- Screenshots: the app retries Android's ~1/s accessibility rate limit
  once; a secure window (banking, lock credential) cannot be captured —
  snapshot instead.

## Troubleshooting

- `relay reachable, no phone connected` — open the PocketDeck app on the
  phone (Connect), check Wi-Fi/Tailscale, or `companion wake`. Note the
  service also stops itself after ~5 min without a command (90 s if it
  never connected): a just-parked/idle phone legitimately shows this
  until woken or reopened. During an active session the window renews
  on every command.
- `FCM wake is not configured` — relay has no service-account key at
  `~/.config/motomirror/fcm-service-account.json`. The LAN/Tailscale
  connection itself is unaffected.
- `wake push sent` but phone never reconnects — Android Restricted
  standby bucket is cancelling delivery after long idle. User fix:
  Settings → Apps → PocketDeck → Battery → **Unrestricted** (the app's
  "battery exempt" checklist item/dumpsys whitelist alone is NOT
  sufficient). Opening the app once also restores delivery. Never
  force-stop the app to test wake: force-stopped apps can't receive it
  and lose accessibility — use `companion call shutdown` to park.
- `no phone connected` ~5 min after last use — the service parked
  itself by design (zero standby). `companion wake` or reopen the app.
- `denied: …` / `timeout: …` from unlock — the user declined or didn't
  respond. Surface it; don't retry silently.
- `Accessibility service is off` — after an APK install or force-stop
  Android turns it off. User re-enables: Companion app → Permissions →
  Accessibility (or Settings → Accessibility → PocketDeck phone control).
- `No UI element matched` — fresh `state`; the element may not be exposed
  to accessibility, or the screen changed under you.
- `unauthorized` (adb) — unlock the phone and accept the USB-debugging
  prompt. Companion path does not need USB debugging at all.
- Slow/failing connects — `companion benchmark` (per-address rows are
  Mac→own-address TCP connects; the `phone` line is the phone path and now
  includes relay-measured command RTT): LAN should be single-digit ms.
  Tailscale needs the phone app signed in and on (the companion home
  screen has a one-tap button that opens Tailscale).
