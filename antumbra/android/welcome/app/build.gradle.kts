// SPDX-License-Identifier: GPL-3.0-or-later

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
}

// Release signing (REL3), only when a keystore is given; otherwise
// assembleRelease writes app-release-unsigned.apk, as before, and CI signs it
// with release/sign.sh. The debug build is never affected.
//   ANTUMBRA_RELEASE_KEYSTORE           the PKCS#12 keystore's path (or the
//                                       Gradle property antumbra.release.keystore)
//   ANTUMBRA_RELEASE_KEYSTORE_PASSWORD  its password, from the environment only
//                                       (a -P property would sit on a command line)
//   ANTUMBRA_RELEASE_KEY_ALIAS          default "antumbra"
// A keystore without its password, or a path that is not a file, stops the
// build: a release is never signed with something else by mistake.
val releaseKeystore: String? = providers.environmentVariable("ANTUMBRA_RELEASE_KEYSTORE")
    .orElse(providers.gradleProperty("antumbra.release.keystore")).orNull?.takeIf { it.isNotBlank() }
val releaseKeystorePassword: String? =
    providers.environmentVariable("ANTUMBRA_RELEASE_KEYSTORE_PASSWORD").orNull?.takeIf { it.isNotEmpty() }
val releaseKeyAlias: String =
    providers.environmentVariable("ANTUMBRA_RELEASE_KEY_ALIAS").orNull?.takeIf { it.isNotBlank() } ?: "antumbra"
if (releaseKeystore != null) {
    if (releaseKeystorePassword == null) {
        throw GradleException("ANTUMBRA_RELEASE_KEYSTORE is set but ANTUMBRA_RELEASE_KEYSTORE_PASSWORD is not")
    }
    if (!file(releaseKeystore).isFile) {
        throw GradleException("ANTUMBRA_RELEASE_KEYSTORE: no file at $releaseKeystore")
    }
}

android {
    namespace = "org.antumbra.welcome"
    compileSdk = 36

    defaultConfig {
        applicationId = "org.antumbra.welcome"
        minSdk = 34
        targetSdk = 36
        versionCode = 1
        versionName = "0.1.0-rc.1"
    }

    if (releaseKeystore != null) {
        signingConfigs {
            create("release") {
                storeFile = file(releaseKeystore)
                storeType = "pkcs12"
                storePassword = releaseKeystorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeystorePassword
                enableV1Signing = false
                enableV2Signing = true
                enableV3Signing = true
                enableV4Signing = false
            }
        }
    }

    buildTypes {
        // Debug builds are marked testOnly (src/debug/AndroidManifest.xml),
        // so a test device owner can be removed again with
        // 'adb shell dpm remove-active-admin'. Release builds are not.
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            // Unsigned unless a keystore is given (above): CI signs release
            // APKs with the project key in release/sign.sh.
            if (releaseKeystore != null) {
                signingConfig = signingConfigs.getByName("release")
            }
        }
        // "phone": the release build, minified and signed alike, but marked
        // testOnly (src/phone/AndroidManifest.xml): the build decision D9 chose
        // for the phone (removable over adb; the test hook keeps adb). Signed
        // with the same app key as a release, so the device owner can be
        // updated. (Gradle refuses build-type names that start with "test".)
        create("phone") {
            initWith(getByName("release"))
            versionNameSuffix = "-testonly"
            matchingFallbacks += listOf("release")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures {
        compose = true
        buildConfig = false
    }

    packaging {
        resources {
            // Build metadata that only bloats the APK.
            excludes += setOf("/META-INF/{AL2.0,LGPL2.1}", "/META-INF/*.version", "/kotlin/**", "DebugProbesKt.bin")
        }
    }

    dependenciesInfo {
        // No dependency metadata block signed into the APK: it is readable
        // only by Google Play, which never distributes this app.
        includeInApk = false
        includeInBundle = false
    }

    lint {
        abortOnError = true
        warningsAsErrors = false
        checkDependencies = false
        lintConfig = file("lint.xml")
    }

    testOptions {
        unitTests.isReturnDefaultValues = false
    }
}

dependencies {
    implementation(platform(libs.compose.bom))
    implementation(libs.compose.ui)
    implementation(libs.compose.material3)
    implementation(libs.activity.compose)

    testImplementation(libs.junit)
    // The real org.json for unit tests; on the device the platform's copy
    // is used.
    testImplementation(libs.org.json)
}
