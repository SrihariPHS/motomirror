---
name: phone-use
description: Observe and drive a real Android phone from an agent using motomirrorctl (adb + scrcpy). Use when a task needs the phone's UI, apps, notifications, files, or screen, or when the user says "use my phone", "open it on my phone", "check my phone", "tap", "type", or "mirror".
---

# Phone use

You can see and operate a physical Android phone through `motomirrorctl` (this
repo) or its MCP server. Think of it as a small computer with a single window:
observe, act on one thing, observe again.

## Connect first

```bash
motomirrorctl devices            # what is attached?
motomirrorctl info               # model, Android, battery, screen
```

One device is enough; pass `--serial SERIAL` only when several are attached.
USB or wireless both work. If the list is empty, ask the user to connect the
phone (USB with debugging authorized, or Wireless debugging on the same
network) instead of guessing.

## The loop

```bash
motomirrorctl ui snapshot                      # numbered elements, reading order
motomirrorctl ui tap --index 3                  # act on one
motomirrorctl ui snapshot                      # verify the screen changed
```

`ui snapshot` prints one line per meaningful element:

```
screen 1080x2400 portrait · 17 elements · 12 shown
#0 [button] "Navigate up" @70,201 (140x133) clickable
#1 [container] "Wireless debugging" id=com.android.settings:id/collapsing_toolbar @540,353 (1080x490)
#2 [text] "192.168.4.83:41619" id=android:id/summary @227,1184 (294x47)
```

- `#N` is the index for `ui tap --index N`. It is only valid for the snapshot
  you just read; re-read after every action.
- Prefer a stable target when you have one:
  `ui tap --text "Battery"`, `ui tap --id settings:id/search`, `ui tap --desc "Search settings"`.
- `ui find --text ... --json` returns full element records (bounds, id, class).

## Commands

| Goal | Command |
| --- | --- |
| See the screen as elements | `ui snapshot [--max N] [--json]` |
| Screenshot | `ui snapshot --screenshot /tmp/phone.png` or `screenshot --out /tmp/phone.png` |
| Tap | `ui tap --index N` · `ui tap --text T` · `ui tap --id ID` · `ui tap --x 540 --y 1200` |
| Long press | `ui longpress --text T` or `ui longpress --x X --y Y --duration 800` |
| Scroll content | `ui scroll down` (finger up, reveals lower content), `up`, `left`, `right` |
| Drag | `ui drag X1 Y1 X2 Y2 --duration 600` |
| Type into the focused field | `ui text "hello world"` |
| Key event | `ui key KEYCODE_ENTER` (names such as `HOME`, `BACK`, `KEYCODE_TAB`) |
| Swipe | `ui swipe X1 Y1 X2 Y2 --duration 300` |
| Navigate | `ui nav back` · `ui nav home` · `ui nav recents` |
| Wait for something | `ui wait --text "Downloaded" --timeout 20` |
| Read notifications | `ui notifications --limit 20 [--json]` |
| Apps | `apps current` · `apps launch com.android.settings` · `apps stop ...` · `apps list --system` |
| Open a link | `open https://example.com` |
| Files | `files push ./a.txt /sdcard/Download/a.txt` · `files pull ...` · `files ls /sdcard` |
| Raw shell | `shell 'dumpsys battery'` |
| Screen and volume | `screen wake` · `screen sleep` · `screen rotate 1` · `volume get` · `volume set 8` |
| Logs | `logcat -n 100` |

Add `--json` to commands that support it when you need machine-readable output.

## Rules of thumb

- Keep the phone unlocked while you work. A locked screen hides the real app
  from uiautomator and may show a secure window you cannot read.
- One action, then re-observe. Do not fire a batch of taps into a screen you
  have not seen.
- `ui text` goes through Android's `input text`: ASCII only, spaces become `%s`.
  For unicode or emoji, set the text with a companion-app `setText` action or
  paste it into the field another way.
- Prefer the front door: `apps launch PACKAGE` or `open URL` instead of tapping
  through menus.
- Scrolling: `ui scroll down` means "show me what is further down", so the
  finger travels upward.
- Destructive or public actions (delete, send, pay, post) need the user's
  confirmation unless they explicitly asked for that outcome.
- Never type a password you were not given, and do not read credential fields.
  Ask the user to enter secrets on the phone.

## MCP

`motomirrorctl mcp` is a stdio MCP server with 34 tools: `devices_list`,
`device_info`, `screenshot`, `apps_*`, `open_url`, `ui_snapshot`, `ui_find`,
`ui_tap`, `ui_longpress`, `ui_scroll`, `ui_drag`, `ui_wait`, `ui_navigate`,
`input_text`, `input_key`, `swipe`, `notifications`, `files_*`, `shell`,
`screen`, `volume`, `logcat`, `wait_for_app`, `mirror_*`.

Client config:

```json
{
  "mcpServers": {
    "motomirror": {
      "command": "/Users/srihari/.local/bin/motomirrorctl",
      "args": ["mcp"]
    }
  }
}
```

From the command line, `motomirrorctl agent call ui_snapshot --args '{"serial":"192.168.4.83:41619"}' --json`
is the same call without an MCP client.

## Fast path

When the companion app is running (`motomirrorctl companion status`), prefer it
for repeated UI reads. On a Moto G85: `ui snapshot` over adb takes about 4 s
(uiautomator dump), while `companion snapshot` takes about 40 ms through the
accessibility service. Keep adb for installing APKs, pushing files, and logcat.
The companion also works when the phone is away from the Mac, over Tailscale.

## When the phone is elsewhere

Wireless debugging uses a random port and advertises over mDNS:

```bash
motomirrorctl wireless discover --json     # host, pairing and connect ports
motomirrorctl wireless pair --host H --port P --code 123456
motomirrorctl wireless connect --host H --port P
```

If the phone is on another network, put both ends on Tailscale and use the
phone's 100.x address; `motomirrorctl tailscale peers` lists Android peers.

## Troubleshooting

- `No usable Android device` — connect the phone; `devices --json` shows `offline` or `unauthorized` states.
- `unauthorized` — unlock the phone and accept the USB debugging prompt.
- `uiautomator produced no hierarchy` — screen locked, a secure screen (banking, password manager), or a transient dump failure; retry once, then screenshot instead.
- `No UI element matched` — take a fresh snapshot; text may be truncated or the element may not be exposed to accessibility.
- Mirroring needs `scrcpy`; UI control only needs `adb`.
