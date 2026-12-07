# MotoMirror

MotoMirror mirrors an Android phone on a Mac. It is a native SwiftUI app that
drives `adb` and `scrcpy`. It is built for the Moto G85 and works with any
Android 11+ device.

![MotoMirror with sample Moto G85 data](docs/screenshot.png)

> The screenshot uses the app's demo state with sample Moto G85 data. The live
> emulator run renders the same interface with real device values. See
> `docs/live-emulator.png` and `docs/mirror-frame.png` for the live proof.

## Requirements

- macOS 13 Ventura or newer.
- Android 11 or newer. The Moto G85 is supported.
- A USB-C cable that carries data. Charge-only cables do not work.
- Xcode Command Line Tools to build: `xcode-select --install`.
- Homebrew for `make setup`.

For local wireless mirroring, the Mac and the phone must be on the same Wi-Fi
network. Tailscale can connect them across networks; see
[Tailscale](#tailscale-remote-adb).

## Quick start

From the repository folder:

```bash
make setup
make app
open dist/MotoMirror.app
```

`make setup` installs `scrcpy` and Android platform-tools with Homebrew when
they are missing. `make app` builds `dist/MotoMirror.app`, generates the icon,
and signs the app locally. No sudo is needed.

To copy the app into your Applications folder:

```bash
make install
open ~/Applications/MotoMirror.app
```

`make install` builds first, then copies the app. Add `--open` when calling the
script directly to launch it after install:

```bash
./scripts/install.sh --open
```

## Enable USB debugging on the Moto G85

1. Connect the phone to the Mac with a USB-C data cable.
2. Open **Settings > About phone**.
3. Tap **Build number** seven times. Enter your PIN or pattern when asked.
4. Open **Settings > System > Developer options**.
5. Turn on **USB debugging**.
6. Unlock the phone and watch the screen. A dialog titled **Allow USB
   debugging?** shows an RSA key fingerprint.
7. Check **Always allow from this computer** and tap **Allow**.
8. On the Mac, verify the connection:

```bash
adb devices -l
```

A working USB device looks like this:

```text
List of devices attached
ZY22ABCDEF    device usb:1-2 product:... model:Moto_G_85 device:... transport_id:1
```

If the list is empty, see [Troubleshooting](#troubleshooting) and
`docs/SETUP-MOTO-G85.md`.

## Wireless debugging

### Pair in the app (recommended)

1. Keep the phone and the Mac on the same Wi-Fi network. Turn off VPNs.
2. On the phone, open **Settings > System > Developer options > Wireless
   debugging** and turn it on.
3. Tap **Pair device with pairing code** and leave that dialog open. It shows a
   pairing address like `192.168.1.42:37123` and a six-digit code.
4. In MotoMirror, click **Wireless…**, then **Discover**. The app reads
   Android's mDNS pairing advertisement and fills the host and both ports. Enter
   the six-digit code and click **Pair & Connect**.
5. Pick the phone in the sidebar and click **Start Mirroring**. MotoMirror
   remembers the wireless endpoint. If Wi-Fi drops, it re-runs `adb connect` and
   restarts the mirror when the phone returns.

The CLI exposes the same discovery step for diagnostics:

```bash
motomirrorctl wireless discover --json
```

### Pair with the CLI (Android 11+)

1. Keep the phone and the Mac on the same Wi-Fi network. Turn off VPNs.
2. On the phone, open **Settings > System > Developer options > Wireless
   debugging** and turn it on.
3. Tap **Pair device with pairing code**. The phone shows a pairing address
   like `192.168.1.42:37123` and a six-digit code.
4. On the Mac, run the command with the address from the phone:

```bash
adb pair 192.168.1.42:37123
```

Enter the six-digit code when prompted.

5. Go back to the **Wireless debugging** screen. Find the IP address and port
   under **IP address & Port**. This port is not the pairing port. Connect:

```bash
adb connect 192.168.1.42:5555
adb devices -l
```

MotoMirror also exposes the same pairing flow in its Wireless panel.

### Alternative: switch a USB connection to TCP/IP

Works on Android 11+ and keeps port 5555 until the phone reboots.

1. Connect the phone over USB and authorize it. Confirm with `adb devices -l`.
2. Switch the USB daemon to TCP/IP:

```bash
adb tcpip 5555
```

3. Find the phone IP address on **Settings > About phone > Status > IP
   address**, or read it from the routing table:

```bash
adb shell ip route
```

The address after `src` is the phone IP, for example `192.168.1.42`.

4. Connect and unplug the USB cable:

```bash
adb connect 192.168.1.42:5555
adb devices -l
```

## Tailscale (remote ADB)

Tailscale puts the Mac and the phone on a private network. Use it when the
phone is not on the same Wi-Fi. MotoMirror's peer discovery is read-only.

1. Install Tailscale on the Mac from
   <https://tailscale.com/download/mac> and on the phone from Google Play.
   Sign in to the same tailnet on both devices.
2. Turn Tailscale on for both devices. On the Mac, confirm the phone is online.
   If the `tailscale` CLI is on `PATH`:

```bash
tailscale status
tailscale ping 100.x.y.z
```

3. Connect the phone over USB and authorize it. Fix ADB to port 5555:

```bash
adb tcpip 5555
```

4. Test the phone's Tailscale address:

```bash
nc -vz 100.x.y.z 5555
```

5. Connect and verify:

```bash
adb connect 100.x.y.z:5555
adb devices -l
```

6. In MotoMirror, open **Wireless…**, click **Find Tailscale phones**, and pick
   the phone. The app fills the phone's 100.x address and port `5555` from
   read-only peer discovery. To list Android peers from the CLI:

```bash
motomirrorctl tailscale peers --json
```

Caveats:

- The phone must run Tailscale and allow inbound ADB.
- Android may block inbound VPN connections. `adb tcpip 5555` fixes the port.
  If `nc` still fails, use USB or same-LAN wireless.
- Re-run `adb tcpip 5555` after a phone reboot.
- Mac-side Tailscale is installed. The Moto had no online Tailscale node during
  testing, so this path is documented but not live-proven on the Moto G85.

Full setup details: [docs/SETUP-MOTO-G85.md](docs/SETUP-MOTO-G85.md#7-tailscale-remote-adb).

## Features

- Native SwiftUI device list with USB and wireless transports.
- Device detail panel: model, Android version, battery, storage, screen size.
- Live mirror through scrcpy 5.0.1.
- Quality, Balanced, and Battery Saver presets, plus manual overrides.
- Screenshot capture and MP4 recording.
- Wireless pairing with `adb pair` and `adb connect`.
- Read-only Tailscale peer discovery for 100.x addresses.
- Automatic reconnect after a dropped USB or wireless session.
- In-app setup guidance for developer options, USB debugging, and RSA prompts.
- Logs for every adb and scrcpy command.
- `motomirrorctl` command line tool.
- Agent phone-use tools: numbered UI snapshots, tap by index, long press,
  scroll, drag, wait-for-element, notifications, and a 34-tool MCP server.
- Android companion app for remote control without Wireless debugging
  (accessibility gestures, screenshots, and an outbound relay connection).
- Demo mode with sample devices for UI review without a phone.

## Agent control

Agents can drive the phone from the CLI or MCP. The full reference is in
[docs/AGENT.md](docs/AGENT.md).

```bash
motomirrorctl apps launch com.android.settings
motomirrorctl ui snapshot                       # numbered elements, reading order
motomirrorctl ui tap --index 3                   # act on one
motomirrorctl ui tap --text "Search settings"
motomirrorctl ui text "battery"
motomirrorctl ui scroll down
motomirrorctl ui wait --text "Battery" --timeout 10
motomirrorctl ui notifications --limit 10
motomirrorctl screenshot --out /tmp/phone.png
motomirrorctl mcp
```

`motomirrorctl mcp` is a stdio MCP server with 34 tools. The Mac app has an
**Agent** panel for the same actions. The packaged skill lives at
[docs/skills/phone-use/SKILL.md](docs/skills/phone-use/SKILL.md); install it for
your agents with `make install-skill`.

For cable-only agents, add `--usb` or set `MOTOMIRROR_TRANSPORT=usb`. This
requires no wireless debugging and no pairing.

![Agent panel](docs/agent-panel.png)

## Companion app (no Wireless debugging)

`companion/` is a small Android app that gives an agent remote access to the
phone without enabling Wireless debugging or plugging in a cable. It uses an
accessibility service for observation, gestures, text entry, global actions and
screenshots, and keeps an outbound connection to a relay on the Mac, so the
phone needs no inbound port. A pairing token authenticates both ends.

On the Mac:

```bash
motomirrorctl companion serve          # prints the address and a token
motomirrorctl companion status
motomirrorctl companion snapshot
motomirrorctl companion tap --text Settings
motomirrorctl companion screenshot --out /tmp/phone.png
```

Build the APK:

```bash
cd companion
JAVA_HOME=/opt/homebrew/opt/openjdk@21 ANDROID_HOME=/opt/homebrew/share/android-commandlinetools \
  gradle :app:assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

Open the app, enter the relay address and token, enable the accessibility
service, and press **Save and connect**. The relay can run as a launchd service
so it comes back after a reboot. For access from outside the LAN, put the phone
and the Mac on the same Tailscale tailnet (or add an FCM wake channel; see the
research notes).

Design notes and prior art: [docs/RESEARCH-ANDROID-COMPUTER-USE.md](docs/RESEARCH-ANDROID-COMPUTER-USE.md).

## Mirror presets

Open **Mirror options** and pick a preset. The preset fills resolution, bitrate,
frame rate, audio, and screen behavior. Manual edits switch the preset to
**Custom**.

| Preset | Max size | Bitrate | FPS | Audio | Screen | Use |
| --- | ---: | ---: | ---: | --- | --- | --- |
| Quality | 1920 px | 12 Mbps | 60 | On | On | Sharpest text and video |
| Balanced | 1440 px | 8 Mbps | 60 | On | On | Everyday default |
| Battery Saver | 720 px | 4 Mbps | 30 | Off | Off | Long sessions on battery |

**Balanced is the default.** The first launch of this version migrates stored
old options to Balanced once.

Battery guidance:

| Priority | Preset | What to expect |
| --- | --- | --- |
| Best image | Quality | Highest detail, highest phone battery draw. |
| Everyday use | Balanced | Good detail with a steadier power draw. |
| Longest run | Battery Saver | Lowest draw. The phone screen turns off, but the Mac still shows the phone. |

Battery Saver measured about 434 mA on a Moto G85 over wireless, against about
600 mA for the old 720 / 20 Mbps / 90 fps / audio profile. That is about 28%
lower. The runs were short and not lab-grade. See
[docs/PERFORMANCE.md](docs/PERFORMANCE.md).

Pressing the phone power button while Battery Saver is active turns the phone
screen back on. Touch input keeps working through the Mac window.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| `unauthorized` in `adb devices -l` | Unlock the phone and tap **Allow** on the RSA dialog. Enable **Always allow from this computer**. Then run `adb kill-server && adb start-server`. |
| Device shows `offline` | Replug the cable. Run `adb reconnect offline`. Turn USB debugging off and on. |
| `adb` not found | Run `make setup`. Open a new terminal. Check `which adb`; Homebrew installs it in `/opt/homebrew/bin`. |
| Black screen | Battery Saver turns the phone screen off by design; the Mac still shows the mirror. Otherwise unlock the phone, accept the RSA prompt, and keep the screen on. Apps with `FLAG_SECURE` block capture. |
| No audio | Battery Saver turns audio off; choose Balanced or Quality. Audio needs Android 11+ and scrcpy 5.x. Raise the phone media volume. Try USB instead of wireless. |
| Wireless drops | Use the same non-guest Wi-Fi network. Turn off VPN. Reconnect with `adb connect <ip>:<port>`. MotoMirror retries automatically. |
| Phone not listed after plugging in | Use a data cable, not a charge-only cable. Try another USB port without a hub. See `docs/SETUP-MOTO-G85.md`. |

## Verification

Run the offline checks:

```bash
make verify
```

Run the live suite against the Moto G85:

```bash
make verify-live
```

The live target expands to:

```bash
./scripts/verify.sh --live --target moto --wait-for-device 120
```

The suite runs 100 weighted checks. It covers the build, tool discovery, device
parsing, command construction, live mirroring, screenshot capture, recording,
and cleanup. The live run starts scrcpy and waits up to 120 seconds for the
phone. The pass bar is **99/100 with zero failed checks**. Reports and evidence
are written under `verification/`.

### Current verification status

- Static gate: **58/58** checks.
- Unit tests: **148 tests, 0 failures**.
- Live gate on Android 15 (Google APIs emulator, 1080x2400): **100/100**, run `20261111-090535`.
- Live mirror proof: H.264 video at 1080x2400 with 124 frames, plus Opus audio.
- Wireless proof: connect, screenshot, mirror, and disconnect over
  `127.0.0.1:5555`.
- Wireless reconnect proof: after `adb disconnect 127.0.0.1:5555`, the app
  re-ran `adb connect` and a new scrcpy child started on the wireless serial.
- mDNS discovery parser: 9 tests, plus `motomirrorctl wireless discover --json`.
- Auto-reconnect proof: killing the scrcpy child under a running app produced
  a new scrcpy child with the same parent.
- Battery benchmark: Moto G85 Android 16 over wireless. Battery Saver averaged
  about 434 mA against about 600 mA for the old profile, about 28% lower. Short
  runs, two repeats, not lab-grade. See
  [docs/PERFORMANCE.md](docs/PERFORMANCE.md).
- Tailscale peer discovery: documented, not live-proven on the Moto G85. The
  phone had no online Tailscale node during testing.
- Agent feature suite: **24/24** live checks on the emulator, 27 MCP tools.
- Emulator access was paused twice for Parakey v1.0.2/v1.0.3; the final gate is clean.
- Physical Moto G85 gate: pending the phone. Run `make verify-live` with the
  phone connected and USB debugging authorized.

The emulator run proves the full pipeline, but it cannot prove the Moto-specific
model and transport checks (USB or wireless ADB). Those are the final points of
the physical gate.
The app warns instead of claiming success when the phone is absent.

For a continuous gate while the phone is connected:

```bash
./scripts/verify-loop.sh 0 600
```

The first argument is the attempt count (`0` means forever) and the second is
the delay in seconds between attempts. Every attempt writes a fresh
`verification/REPORT.md` and exits nonzero until the gate reaches 99/100.

## Architecture

```text
Sources/MotoMirror       SwiftUI app, windows, views, app state
Sources/MotoMirrorCore   Models, binary locator, ADB service, scrcpy command
                         builder, process runner
Sources/MotoMirrorCLI    motomirrorctl command line tool
companion                Android companion app (Kotlin, Gradle)
docs/skills/phone-use    Agent skill for driving the phone
Resources                Info.plist and generated app icon
scripts                  Setup, app packaging, installer, icon, verification
```

MotoMirror does not reimplement screen capture. It starts `scrcpy` as a child
process and controls it through command line options. It uses `adb` for device
discovery, screenshots, wireless setup, and device details.

## Privacy

MotoMirror itself has no account, no cloud service, and no telemetry. ADB
connects over USB, the local network, or your optional Tailscale tailnet.
Screenshots and recordings stay on the Mac.

## Uninstall

```bash
rm -rf ~/Applications/MotoMirror.app
defaults delete com.srihari.motomirror 2>/dev/null || true
```

Remove build output from the repository:

```bash
make clean
```

## License

MIT. Copyright 2026 Srihari. See [LICENSE](LICENSE).
