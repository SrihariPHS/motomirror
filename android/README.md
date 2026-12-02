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
      WakeReceiver.kt      # BOOT_COMPLETED restart (skipped when FCM is configured — the phone stays off until a push)
      MotoMirrorMessagingService.kt  # FCM push wake (phase 4, protocol §2.7)
      FcmManager.kt        # guarded Firebase access: isConfigured + token fetch
      FcmWake.kt           # pure wake-payload check (type == "wake"), unit-tested
      RelayClient.kt       # outbound wss:// relay client (phase 4, protocol §2.8)
      Discovery.kt         # NSD _motomirror._tcp, TXT id/model/ver=1
      DeviceInfo.kt        # hello_result.device
      MainActivity.kt      # status, pairing code, permissions checklist
      ScreenOffActivity.kt # black overlay for screenOff (true panel-off N/A)
    src/test/java/com/srihari/motomirror/
      WsFrameTest.kt ProtocolTest.kt PairingAndBinaryTest.kt FcmWakeTest.kt RelayClientTest.kt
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

## FCM wake (phase 4, protocol §2.7)

The phone runs no listening service until the Mac calls it: the Mac sends
a high-priority data-only FCM message
(`data: {"type": "wake", "sender": "motomirror-mac"}`, no `notification`
block) to the `fcm_token` the phone reported at pairing / hello, and
`MotoMirrorMessagingService.onMessageReceived` starts `MirrorService` —
the same `MirrorService.start()` used at boot. Any other `data["type"]`
is ignored (logged). `onNewToken` persists rotated tokens in
`PairingStore` (`fcm_token` key, same encrypted prefs as the pairing
token); the Mac picks them up at the next `hello`. `MainActivity` fetches
the token on start (guarded, failure-tolerant) and shows the FCM status
in the setup checklist.

Firebase is opt-in and the app builds with or without it:

- Dependencies: `firebase-bom:35.2.0` + `firebase-messaging` (no version on
  the latter — the BoM pins it) in `app/build.gradle.kts`; the
  `google-services` Gradle plugin `4.6.0` is declared (`apply false`) in
  the root `build.gradle.kts`.
- The plugin is applied **conditionally**: `app/build.gradle.kts` runs
  `apply(plugin = "com.google.gms.google-services")` only when
  `app/google-services.json` exists (the `plugins {}` block is static, so
  the conditional apply sits after it). Without the file the plugin never
  runs and no FirebaseApp is initialised.
- `google-services.json` is user-added (from their Firebase project) and
  gitignored (repo-root `.gitignore`); no Firebase project, app or key is
  in this repo. Without it, `FcmManager.isConfigured()` is false
  (`FirebaseApp.getApps()` empty) and every Firebase access is a no-op —
  the app pairs and mirrors exactly as before, direct connect only.
- The pure wake check (`FcmWake.isWakeMessage`) has no Firebase/Android
  dependency and is unit-tested (`FcmWakeTest`); all Firebase-touching
  code is confined to `MotoMirrorMessagingService` + `FcmManager`.
- **Kotlin version caveat:** BoM 35.2.0's libraries are compiled with
  Kotlin 2.1 (metadata 2.1.0) but this project pins Kotlin 1.9.24, whose
  compiler refuses that metadata — the unconditional
  `firebase-messaging` dependency would fail every build, configured or
  not. `app/build.gradle.kts` therefore passes
  `-Xskip-metadata-version-check` (the suppression the Gradle error
  itself suggests; verified against the real firebase-messaging 26.0.2
  classes). The proper fix is bumping Kotlin to >= 2.1, which needs a
  newer AGP/Gradle than the pinned 8.5.2 / 8.7 — do that bump, then drop
  the flag.
- **Deprecated Firebase APIs (kept deliberately):** in
  firebase-messaging 26.x both `FirebaseMessaging.token` and
  `FirebaseMessagingService.onNewToken` are deprecated in favour of the
  new `register()` / `onRegistered(installationId)` flow — but that flow
  delivers only an installation ID, not the FCM registration token the
  Mac needs to address the phone. `onNewToken` + `getToken()` remain the
  way to obtain the token (protocol §2.7), so both call sites carry
  `@Suppress("DEPRECATION")` with that reasoning in the comment.

## What is NOT implemented (by design)

- `shell`, `logcat`, `adb install`, `push`/`pull` — no companion
  equivalent (protocol §2.6). Not present in the message table.
- `stop_app` — replies `unsupported` (force-stop is not available to a
  normal app).
- Audio (`0x02` Opus) — phase 2. The v1 Mac ignores audio frames; no
  `AudioCapture` yet.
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
