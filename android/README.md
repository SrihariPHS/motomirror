# MotoMirror companion app (Android)

Companion app for the MotoMirror Find My-style rework. Protocol:
`motomirror-companion/1` — see `../docs/COMPANION-PROTOCOL.md` (frozen).
Design: `../motomirror-study/PLAN.md` §2 (not in this repo; the protocol
doc is the contract both sides build against).

Package `com.srihari.motomirror`, minSdk 30, targetSdk 34, Kotlin +
Coroutines. Plain Android Views in `MainActivity` (no Jetpack Compose —
keeps the build light).

## Layout

```
android/
  settings.gradle.kts / build.gradle.kts / gradle.properties
  app/
    build.gradle.kts
    src/main/AndroidManifest.xml
    src/main/java/com/srihari/motomirror/
      MirrorService.kt     # foreground service: owns server, capture, encoder
      CompanionServer.kt   # hand-rolled WebSocket server (ServerSocket, zero deps)
      WsFrame.kt           # RFC 6455 framing: handshake, encode/decode, masking
      Protocol.kt          # motomirror-companion/1 messages: encode/decode/validate
      Json.kt              # minimal dependency-free JSON parser/serialiser
      PairingStore.kt      # token storage (EncryptedSharedPreferences)
      PairingCode.kt       # 6-digit code (5-min validity) + 32-byte token gen
      ScreenCapture.kt     # MediaProjection + VirtualDisplay + one-shot screenshot
      VideoEncoder.kt      # MediaCodec AVC, explicit sizes 720/1080/1440/1920
      InputService.kt      # AccessibilityService: gestures, text, keys, ui_dump
      WakeReceiver.kt      # BOOT_COMPLETED restart (FCM is phase 4 — not here)
      Discovery.kt         # NSD _motomirror._tcp, TXT id/model/ver=1
      DeviceInfo.kt        # hello_result.device
      MainActivity.kt      # status, pairing code, permissions checklist
      ScreenOffActivity.kt # black overlay for screenOff (true panel-off N/A)
    src/test/java/com/srihari/motomirror/
      WsFrameTest.kt ProtocolTest.kt PairingAndBinaryTest.kt
```

## Build

Prerequisites: JDK 17, Android SDK (platform-tools, platforms;android-34,
build-tools;34.0.0). Android Gradle Plugin 8.5.2, Gradle 8.7.

```sh
export ANDROID_HOME=$HOME/Android/Sdk   # or wherever the SDK lives
export JAVA_HOME=<path to JDK 17>
cd android
./gradlew :app:assembleDebug --no-daemon
./gradlew :app:testDebugUnitTest --no-daemon
```

The APK is at `app/build/outputs/apk/debug/app-debug.apk`. Install with
`adb install app-debug.apk`, or copy it to the phone and tap it.

Gradle is kept deliberately small for low-RAM machines:
`gradle.properties` sets `-Xmx1024m`, no daemon, max 2 workers.

## Permissions

All permissions are in `AndroidManifest.xml` and justified in the setup UI
(`MainActivity` checklist). See `../docs/SETUP-COMPANION.md` for the
phone-side setup: install, one-time grants, battery exemption, Smart Lock /
Extend Unlock guide, pairing flow, troubleshooting.

## Design decisions (deviations from PLAN §2, and why)

- **WebSocket server is hand-rolled on `ServerSocket`** (`CompanionServer.kt`
  + `WsFrame.kt`, ~200–300 lines, zero dependencies), not Ktor server.
  PLAN §2 floated Ktor (CIO) as the recommendation with a hand-rolled
  fallback; the hand-rolled server was chosen directly because Ktor server
  is too heavy for the build VM and adds nothing the protocol needs — the
  framing, handshake, masking, ping/pong and close handling are all in
  `WsFrame.kt` and unit-tested.
- **No OkHttp.** Same reason: the server side is hand-rolled; there is no
  HTTP client in the app.
- **Plain Views, not Compose.** PLAN §2.6 lists `ui/` Compose screens; the
  task spec (and the build budget) call for plain Views. `MainActivity`
  builds its UI in code.
- **VOLUME_UP / VOLUME_DOWN are not `performGlobalAction` calls.** There is
  no such global-action constant; they are implemented in
  `CompanionServer` via `AudioManager.adjustStreamVolume`. The wire
  behaviour is identical (protocol §2.3).
- **POWER maps to `GLOBAL_ACTION_POWER_DIALOG`** (opens the power menu) —
  the closest `performGlobalAction` mapping; there is no power-toggle
  global action for a normal app.
- **JSON is hand-rolled (`Json.kt`), not org.json / kotlinx-serialization.**
  `org.json` is a stub in `android.jar` under JVM unit tests, so protocol
  code built on it cannot be unit-tested without Robolectric; a tiny
  dependency-free parser keeps every message type unit-testable with plain
  JUnit. No new dependency was added for this.

## What is NOT implemented (by design)

- `shell`, `logcat`, `adb install`, `push`/`pull` — no companion
  equivalent (protocol §2.6). Not present in the message table.
- `stop_app` — replies `unsupported` (force-stop is not available to a
  normal app).
- Audio (`0x02` Opus) — phase 2. The v1 Mac ignores audio frames; no
  `AudioCapture` yet.
- FCM wake — phase 4. No Firebase dependency, no `google-services.json`.
  Wake in v1 is the direct connect to the listening service.
- True panel-off for `screenOff: true` — not possible from a normal app
  (`DEVICE_POWER` unavailable). V1 dims to minimum brightness + a black
  overlay (`ScreenOffActivity`).

## Known limitations

- **EncryptedSharedPreferences:** used for the pairing token
  (`PairingStore`). If it fails to initialise on a device (e.g. the
  Android Keystore is unavailable), the store falls back to plain
  `SharedPreferences` and `MainActivity` shows "PLAIN" next to the paired
  status so the downgrade is visible, not silent. Fix before release if
  the fallback is ever hit on a real device: fail pairing instead of
  falling back, or require a working Keystore.
- **Screen-capture consent lasts until the service is killed or the phone
  reboots.** After a reboot the user taps "Start now" once more.
- **Idle draw is unmeasured.** PLAN §2.1 targets < 5 mA idle; measure on
  the Moto in phase 5 and record the real number in
  `../docs/PERFORMANCE.md`.
- **One client at a time for mirroring.** A second `start_mirror` while
  one is running replies `busy` (protocol §2.2).
