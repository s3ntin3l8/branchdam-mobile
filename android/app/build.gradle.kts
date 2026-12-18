plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "com.branchdam.mobile"
    // Compose 1.13 (BOM 2026.12.00) declares minCompileMinorSdk = 1, so the
    // app compiles against android-37.1 rather than 37.0.
    compileSdk {
        version = release(37) {
            minorApiLevel = 1
        }
    }

    val appVersionName = System.getenv("APP_VERSION_NAME")?.removePrefix("v") ?: run {
        val manifestFile = rootProject.file("../.release-please-manifest.json")
        if (manifestFile.exists()) {
            // release-please's manifest is a JSON object keyed by package
            // path ("." for the root). Parse it via JsonSlurper rather than
            // a regex on the raw text so the read survives future schema
            // changes (extra package keys, comments, etc). Wrap in
            // runCatching so a malformed manifest on a dev box falls back
            // to a hardcoded default rather than failing the build with a
            // noisy stack trace.
            runCatching {
                @Suppress("UNCHECKED_CAST")
                (groovy.json.JsonSlurper().parse(manifestFile) as Map<String, Any>)["."] as? String
            }.getOrNull() ?: "0.2.0"
        } else {
            "0.2.0"
        }
    }
    // versionCode layout: MAJOR*1_000_000 + MINOR*10_000 + PATCH*100 + PRE.
    // PRE is the trailing integer after the first `-` of the patch segment
    // (e.g. "1-rc3" → 3), so each pre-release of a given semver gets a
    // unique, monotonic code that Google Play will accept. Falls back to
    // APP_VERSION_CODE when explicitly set, so callers can override.
    val appVersionCode = System.getenv("APP_VERSION_CODE")?.toIntOrNull() ?: run {
        val parts = appVersionName.split(".")
        val major = parts.getOrNull(0)?.toIntOrNull() ?: 0
        val minor = parts.getOrNull(1)?.toIntOrNull() ?: 0
        val patchFull = parts.getOrNull(2) ?: ""
        val patch = patchFull.substringBefore("-").toIntOrNull() ?: 0
        val pre = patchFull.substringAfter("-", "")
            .let { Regex("""^[A-Za-z]+(\d+)$""").find(it) }
            ?.groupValues?.get(1)
            ?.toIntOrNull() ?: 0
        major * 1_000_000 + minor * 10_000 + patch * 100 + pre
    }

    defaultConfig {
        applicationId = "com.branchdam.mobile"
        minSdk = 28
        targetSdk = 35
        versionCode = appVersionCode.coerceAtLeast(1)
        versionName = appVersionName
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"

        // 64-bit ABIs only: arm64-v8a and x86_64. Required for 16KB page-size
        // compliance on Android 15+ (PT_LOAD p_align >= 0x4000 in the bundled
        // .so). 32-bit ABIs are exempt from the 16KB rule but are dropped
        // because Google Play requires 64-bit, and dropping them cuts APK
        // size and gomobile build time.
        ndk {
            abiFilters += listOf("arm64-v8a", "x86_64")
        }
    }

    // gomobile's AAR bundles a per-ABI JNI shim. Pick them up from app/libs.
    sourceSets {
        getByName("main") {
            jniLibs.srcDirs("libs")
        }
    }

    signingConfigs {
        create("release") {
            // No debug-keystore fallback. The Android debug key's credentials
            // (android / androiddebugkey) ship in the Android SDK and in every
            // tutorial, and Android's upgrade check compares signing
            // CERTIFICATES, not keys -- so an APK signed with it can be
            // replaced by any third party and still be accepted as an
            // in-place upgrade of this app. A release build with no project
            // keystore must fail instead of shipping such an artifact.
            //
            // The block stays tolerant of a missing KEYSTORE_FILE because it
            // is evaluated at configuration time for EVERY Gradle invocation
            // (test, lint, assembleDebug) and the project runs with the
            // configuration cache on. AGP's own validateSigningRelease task
            // fails the release variant when this config is incomplete, and
            // .github/workflows/release-please.yml refuses to publish at all when
            // the keystore secret is absent.
            val keystorePath = System.getenv("KEYSTORE_FILE")
            if (!keystorePath.isNullOrEmpty()) {
                val kFile = file(keystorePath)
                require(kFile.exists()) { "KEYSTORE_FILE does not exist at: $keystorePath" }
                val storePass = System.getenv("KEYSTORE_PASSWORD")
                val kAlias = System.getenv("KEY_ALIAS")
                val kPass = System.getenv("KEY_PASSWORD")
                require(!storePass.isNullOrEmpty()) { "KEYSTORE_PASSWORD must be provided when KEYSTORE_FILE is set" }
                require(!kAlias.isNullOrEmpty()) { "KEY_ALIAS must be provided when KEYSTORE_FILE is set" }
                require(!kPass.isNullOrEmpty()) { "KEY_PASSWORD must be provided when KEYSTORE_FILE is set" }
                storeFile = kFile
                storePassword = storePass
                keyAlias = kAlias
                keyPassword = kPass
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            signingConfig = signingConfigs.getByName("release")
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_21
        targetCompatibility = JavaVersion.VERSION_21
    }

    // F plan: unit tests for Android framework-touching code
    // (BootReceiver, MediaStoreObserver) run on the JVM without
    // Robolectric. `isReturnDefaultValues = true` makes the test
    // JVM return default values (null, 0, false) for Android
    // framework method calls instead of throwing RuntimeException.
    //
    // Trade-off: this turns every android.jar method into a silent
    // default-returning stub, which can mask real behavior (e.g.
    // WorkManager.getInstance chains, ContentResolver paths) and
    // give false confidence. The lifecycle/onChange paths that
    // depend on real framework behavior are covered by
    // instrumentation tests in androidTest/. The structural tests
    // here verify the API surface and contract, not the full
    // lifecycle.
    testOptions {
        unitTests {
            isReturnDefaultValues = true
            isIncludeAndroidResources = true
        }
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_21)
        freeCompilerArgs.add("-opt-in=androidx.compose.material3.ExperimentalMaterial3Api")
    }
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2026.12.00"))
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.core:core-ktx:1.19.1")
    implementation("androidx.core:core-splashscreen:1.2.0")
    implementation("androidx.documentfile:documentfile:1.1.0")
    implementation("androidx.security:security-crypto:1.1.0")
    implementation("androidx.work:work-runtime-ktx:2.12.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.11.0")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.11.0")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.11.0")
    implementation("androidx.navigation:navigation-compose:2.10.2")
    implementation("androidx.compose.material3:material3-window-size-class")
    implementation("androidx.compose.ui:ui-tooling-preview")
    debugImplementation("androidx.compose.ui:ui-tooling")
    implementation("io.coil-kt:coil-compose:2.7.0")
    implementation("io.coil-kt:coil-video:2.7.0")
    implementation("androidx.exifinterface:exifinterface:1.3.7")

    // Media3 / ExoPlayer for inline video playback
    val media3Version = "1.9.0"
    implementation("androidx.media3:media3-exoplayer:$media3Version")
    implementation("androidx.media3:media3-ui:$media3Version")

    // QR code scanning via CameraX + ML Kit (bundled, no network needed).
    val cameraxVersion = "1.7.0"
    implementation("androidx.camera:camera-core:$cameraxVersion")
    implementation("androidx.camera:camera-camera2:$cameraxVersion")
    implementation("androidx.camera:camera-lifecycle:$cameraxVersion")
    implementation("androidx.camera:camera-view:$cameraxVersion")
    implementation("com.google.mlkit:barcode-scanning:17.3.0")

    // branchdam Go engine, gomobile-bound. The .aar is produced by
    // `make mobile-build-android` (scripts/build-mobile.sh) and dropped into
    // app/libs/. File-tree dep is conditional so the project still builds
    // when the AAR hasn't been produced yet (e.g. unit-test runs on CI without
    // ANDROID_NDK_HOME). Sub-issue D will switch the consumer to the
    // gomobile-bound Engine API; until then, NativeBridge.kt's
    // loadLibrary("branchdamcore") stub is the runtime path.
    val branchdamAar = file("libs/branchdam.aar")
    if (branchdamAar.exists()) {
        implementation(files(branchdamAar))
    }

    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.11.0")
    testImplementation("androidx.arch.core:core-testing:2.2.0")
    testImplementation("org.mockito:mockito-core:5.25.0")
    testImplementation("org.mockito.kotlin:mockito-kotlin:6.4.0")
    // Robolectric is only used by tests that exercise real Bundle /
    // ContentResolver / ApplicationProvider / WorkManager behavior
    // (PR #130 MediaScannerTest, PR #131 SyncStatusViewModelTest,
    // PR #132 MotionPhotoExtractorTest). Other tests stay on
    // `isReturnDefaultValues = true` so they keep working without a
    // shadow runtime. The Robolectric annotation (`@RunWith(...)`)
    // is the seam that opts a single class out of the module-wide
    // default.
    testImplementation("org.robolectric:robolectric:4.18.1")
    testImplementation(platform("androidx.compose:compose-bom:2026.12.00"))
    testImplementation("androidx.compose.ui:ui-test-junit4")
    // Hosts the empty ComponentActivity createComposeRule needs under Robolectric.
    debugImplementation("androidx.compose.ui:ui-test-manifest")
    testImplementation("androidx.test:core:1.6.1")
    testImplementation("androidx.test.ext:junit:1.2.1")
    // work-testing is the in-test seam for WorkManager.getInstance.
    // `WorkManagerTestInitHelper.initializeTestWorkManager(...)`
    // registers a synchronous WorkManager against the test
    // Application so SyncStatusViewModel can be instantiated without
    // the production WorkManagerInitializer firing.
    testImplementation("androidx.work:work-testing:2.12.0")
}
