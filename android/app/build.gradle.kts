import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

// The google-services plugin is applied ONLY when the Firebase config file
// exists. The plugins {} block above is static, so this conditional apply
// lives here, after it. Without google-services.json the app builds and
// runs exactly as before — FCM is simply inactive (protocol §2.7) — and
// every Firebase access is guarded (see FcmManager).
if (file("google-services.json").exists()) {
    apply(plugin = "com.google.gms.google-services")
}

android {
    namespace = "com.srihari.motomirror"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.srihari.motomirror"
        minSdk = 30
        targetSdk = 34
        versionCode = 3
        versionName = "1.0.2"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"

        // Relay URL (protocol §2.8): read from android/relay.properties
        // (gitignored, `relay.url=wss://…`) when present; absent or blank
        // means the relay is disabled (BuildConfig.RELAY_URL = "") and the
        // app builds and runs exactly as before. The value is escaped
        // into a Java string literal — a quote or backslash in the file
        // must not break the build.
        val relayProps = Properties()
        val relayFile = rootProject.file("relay.properties")
        if (relayFile.exists()) {
            relayFile.inputStream().use { relayProps.load(it) }
        }
        val relayUrl = (relayProps.getProperty("relay.url") ?: "").trim()
            .replace("\\", "\\\\").replace("\"", "\\\"")
            .replace("\n", "").replace("\r", "")
        buildConfigField("String", "RELAY_URL", "\"$relayUrl\"")
    }

    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
        // Firebase BoM 35.2.0 ships libraries compiled with Kotlin 2.1
        // (kotlin_module metadata 2.1.0), which the pinned Kotlin 1.9.24
        // compiler refuses to read: "Module was compiled with an
        // incompatible version of Kotlin. The binary version of its
        // metadata is 2.1.0, expected version is 1.9.0." The compiler
        // scans every META-INF/*.kotlin_module on the classpath, so the
        // unconditional firebase-messaging dependency breaks even the
        // no-Firebase-config build. This flag is the compiler's own
        // suppression for that check (it is what the Gradle error itself
        // suggests) and was verified against the real firebase-messaging
        // 26.0.2 classes. The Firebase APIs used here are plain Java-style
        // APIs, so skipping the check is safe. Long-term fix: bump Kotlin
        // to >= 2.1 (which needs a newer AGP/Gradle — AGP 8.5.2 /
        // Gradle 8.7 predate Kotlin 2.1) and drop this flag.
        freeCompilerArgs += "-Xskip-metadata-version-check"
    }
    buildFeatures {
        viewBinding = false
        buildConfig = true
    }
}

dependencies {
    implementation("org.jetbrains.kotlin:kotlin-stdlib:1.9.24")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.8.1")
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.appcompat:appcompat:1.7.0")
    // EncryptedSharedPreferences for the pairing token (see README: known limitations).
    implementation("androidx.security:security-crypto:1.1.0-alpha06")
    // Firebase Cloud Messaging — push wake only (protocol §2.7). The BoM
    // pins compatible library versions; firebase-messaging itself is
    // versionless under the BoM. The dependency is unconditional (the
    // classes must compile), but FCM only activates when google-services.json
    // is present and the google-services plugin runs — see the conditional
    // apply above and FcmManager.isConfigured().
    implementation(platform("com.google.firebase:firebase-bom:35.2.0"))
    implementation("com.google.firebase:firebase-messaging")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlin:kotlin-test:1.9.24")
}
