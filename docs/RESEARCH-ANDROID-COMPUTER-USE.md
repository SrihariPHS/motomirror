# Android phone computer use: research notes

Why this document exists: MotoMirror now exposes a phone-use skill to agents and
ships an on-device companion that gives remote control without enabling
Wireless debugging. These notes collect the open-source prior art we compared
against, what each project teaches, and the Android platform constraints that
shape the design.

## Executive summary

Every phone agent is a choice along three axes:

1. **Transport** - how commands reach the phone: USB adb, wireless adb,
   an on-device accessibility app, or a mix.
2. **Perception** - what the model sees: the accessibility/view hierarchy,
   a screenshot, or both.
3. **Action** - how input is injected: `adb shell input`, accessibility
   gestures, or instrumentation.

The tools that scale best in practice combine a cheap structured observation
(the accessibility tree) with a screenshot fallback, and keep the action space
small and verifiable (tap, long-press, swipe, type, key, scroll). MotoMirror's
`ui snapshot` follows that pattern: distilled elements, numbered in reading
order, with a screenshot on demand.

## Comparison

| Project | URL | Observe | Act | What it teaches |
| --- | --- | --- | --- | --- |
| scrcpy | https://github.com/Genymobile/scrcpy | screen video | input via adb control socket | The mirror/control transport. MotoMirror already drives it. |
| uiautomator2 | https://github.com/openatx/uiautomator2 | accessibility XML | instrumentation (UiAutomator) | Reliable element selection by text/id/desc; the value of a stable selector model. |
| Appium + uiautomator2 driver | https://github.com/appium/appium-uiautomator2-driver | accessibility | instrumentation | A long-lived session with a documented action vocabulary. |
| DroidBot | https://github.com/honeynet/droidbot | view hierarchy | adb input events | State-model-driven exploration; no app instrumentation needed. |
| AutoDroid | https://github.com/MobileLLM/AutoDroid | hierarchy + screenshot | adb input | LLM task automation on top of DroidBot, with app-specific memory. |
| AutoDroid-V2 | https://github.com/MobileLLM/AutoDroid-V2 | hierarchy | generated scripts | Generating multi-step scripts beats one action per model call. |
| AndroidWorld | https://github.com/google-research/android_world | accessibility + pixels | adb | A reproducible benchmark and environment interface for agents. |
| Mobile-Agent | https://github.com/X-PLUG/MobileAgent | screenshot | adb | Multimodal agents need visual grounding, not just text trees. |
| AppAgent | https://github.com/mnotgod96/AppAgent | screenshot | adb | Exploration memory: learn the app once, reuse it later. |
| DroidAgent | https://github.com/coinse/droidagent | hierarchy | uiautomator2 scripts | Intent-driven testing with multiple cooperating LLM roles. |
| google/amot | https://github.com/google/amot | - | adb key/text input | A tiny, composable TUI proves the core shell vocabulary is enough. |
| Airtest | https://github.com/AirtestProject/Airtest | image recognition | touch templates | Image-based targeting when the tree is blind (games, canvases). |
| Shizuku | https://github.com/RikkaApps/Shizuku | - | privileged API proxy | Apps can borrow system APIs without root, but still need adb once to start. |
| termux-adb | https://github.com/nohajc/termux-adb | - | adb from the phone | The phone can be its own adb host; useful for self-management. |
| browser-use | https://github.com/browser-use/browser-use | DOM snapshot | browser events | The observe-distill-act loop and numbered element references transfer directly. |
| OpenHands | https://github.com/All-Hands-AI/OpenHands | mixed | code + tools | Agent runtimes benefit from a uniform tool protocol (MCP). |
| opencode | https://github.com/sst/opencode | - | terminal agent | Skills and MCP are the packaging layer for agent capabilities. |
| Tailscale Android | https://github.com/tailscale/tailscale-android | - | VPN | Makes a phone reachable from anywhere without port forwarding. |

## What each family teaches

**Mirroring tools (scrcpy).** Video is for humans; the control socket is the
real API. For agents, the useful parts are input injection, screen capture, and
the fact that everything runs over one adb connection.

**Instrumentation frameworks (uiautomator2, Appium).** Element selectors
(text, resource id, content description, class, bounds) are the stable
interface. Bare coordinates are a fallback. This is why `ui snapshot` exposes
all four fields per element and why tap accepts either a selector or a
coordinate.

**Research agents (DroidBot, AutoDroid, AndroidWorld, Mobile-Agent,
AppAgent).** They converge on: keep a compact observation, act one step at a
time, verify the resulting state, and reuse app knowledge. Several also show
that the hierarchy alone misses icon-only screens, so a screenshot path is not
optional. AndroidWorld is the best reference for making the environment
deterministic and testable.

**General agent runtimes (browser-use, OpenHands, opencode).** The interface
matters as much as the model: a small numbered snapshot, a tool schema, and a
loop that re-observes after every action. MCP is the clean way to expose the
same tools to any client.

## Platform constraints for control without Wireless debugging

These are the facts that shaped the companion design.

- **AccessibilityService** can read `rootInActiveWindow`, inject gestures with
  `dispatchGesture` (tap, long press, swipe, multi-stroke pinch), set text with
  `ACTION_SET_TEXT` (unicode-safe, unlike `adb shell input text`), click nodes,
  perform global actions (back, home, recents, notifications, quick settings,
  lock, screenshot on newer APIs), and, since API 30, take screenshots with
  `takeScreenshot` without MediaProjection consent. It cannot send arbitrary key
  events. The user must enable it once in Settings; there is no way around that.
- **MediaProjection** is the screenshot fallback for API < 30 or when the
  accessibility screenshot is throttled. It requires a consent dialog per
  capture session (stricter on Android 14+), and secure windows stay black.
- **Foreground service** with a declared type keeps the relay alive. Android 13+
  needs `POST_NOTIFICATIONS` for the notification to be visible, Android 14+
  needs a type (`specialUse` here), and Doze still suspends networking unless
  the app is exempt.
- **Battery optimization** (Doze, and Motorola's own app battery manager) is the
  main practical enemy of an always-reachable phone. The app asks for
  `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`, and the user should whitelist it.
- **Background activity starts**: on the Android 15 test emulator, our
  accessibility-backed service was able to start Settings by package, which is
  consistent with the accessibility exemption. Always report failure honestly
  instead of assuming the launch happened.
- **FCM** is how Find My Device and Messages wake a phone with near-zero idle
  cost: a high-priority push wakes the app briefly, then it can open a socket.
  It needs a Firebase project (`google-services.json`) and Google Play services.
  The companion treats it as an optional extension; the default transport is an
  outbound TCP connection to the relay, which works over LAN, Tailscale, or any
  routable network.
- **Reachability without inbound ports**: the phone dials the relay, so NAT and
  cellular are fine. For "from anywhere", either the phone and relay share a
  Tailscale tailnet, or the relay runs on a public host (or FCM wakes the app).
- **Security**: a shared pairing token on every connection, no unauthenticated
  control port, and the relay should only be exposed on a trusted network or
  tailnet. The token is stored in app-private SharedPreferences and in
  `~/.config/motomirror/companion.json`.

## What MotoMirror implements

**adb path (MotoMirrorCore + motomirrorctl).**

- `ui snapshot [--max N] [--screenshot PATH]`: distilled, numbered elements.
- `ui tap --index N` / `--text` / `--id` / `--desc` / `--x --y`.
- `ui longpress`, `ui scroll up|down|left|right`, `ui drag`, `ui wait`,
  `ui nav back|home|recents`, `ui notifications`.
- The same operations as 34 MCP tools (`motomirrorctl mcp`).
- Skill: `docs/skills/phone-use/SKILL.md`, installed with `make install-skill`.

**Companion path (`companion/`, Android).**

- AccessibilityService for observation, gestures, text, global actions, and
  screenshots; NotificationListenerService for notifications.
- An outbound, token-authenticated TCP relay client with exponential backoff, so
  no inbound port or Wireless debugging is needed on the phone.
- Foreground service, boot auto-start, and a settings screen for relay host,
  port, and token.
- Mac relay and control CLI: `motomirrorctl companion serve|status|pair|call`
  plus shortcuts (`snapshot`, `tap`, `text`, `key`, `scroll`, `swipe`,
  `longpress`, `pinch`, `screenshot`, `notifications`, `apps`, `open`,
  `clipboard`, `current`).

## Citations

- scrcpy - https://github.com/Genymobile/scrcpy
- uiautomator2 - https://github.com/openatx/uiautomator2
- Appium uiautomator2 driver - https://github.com/appium/appium-uiautomator2-driver
- DroidBot - https://github.com/honeynet/droidbot
- AutoDroid - https://github.com/MobileLLM/AutoDroid
- AutoDroid-V2 - https://github.com/MobileLLM/AutoDroid-V2
- AndroidWorld - https://github.com/google-research/android_world
- Mobile-Agent - https://github.com/X-PLUG/MobileAgent
- AppAgent - https://github.com/mnotgod96/AppAgent
- DroidAgent - https://github.com/coinse/droidagent
- google/amot - https://github.com/google/amot
- Airtest - https://github.com/AirtestProject/Airtest
- Shizuku - https://github.com/RikkaApps/Shizuku
- termux-adb - https://github.com/nohajc/termux-adb
- browser-use - https://github.com/browser-use/browser-use
- OpenHands - https://github.com/All-Hands-AI/OpenHands
- opencode - https://github.com/sst/opencode
- Tailscale Android - https://github.com/tailscale/tailscale-android
- Android accessibility service docs -
  https://developer.android.com/reference/android/accessibilityservice/AccessibilityService
- Android MediaProjection docs -
  https://developer.android.com/media/grow/media-projection
- Android foreground service types -
  https://developer.android.com/develop/background-work/services/fgs/service-types
- Android Doze and app standby -
  https://developer.android.com/training/monitoring-device-state/doze-standby
- Firebase Cloud Messaging message priority -
  https://firebase.google.com/docs/cloud-messaging/android/message-priority
