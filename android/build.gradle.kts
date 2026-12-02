// Top-level build file.
plugins {
    id("com.android.application") version "8.5.2" apply false
    id("org.jetbrains.kotlin.android") version "1.9.24" apply false
    // Firebase (FCM wake, protocol §2.7). Declared here only; the app module
    // applies it conditionally — only when google-services.json is present
    // (see app/build.gradle.kts) — so the app still builds without Firebase
    // configured. Versions: BoM 35.2.0 / plugin 4.6.0, current per
    // firebase.google.com release notes (Nov 2026).
    id("com.google.gms.google-services") version "4.6.0" apply false
}
