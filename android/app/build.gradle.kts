// SPDX-License-Identifier: MIT
plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
}

// The one place the app's version is set; release tags are v<appVersionName>.
val appVersionName = "0.1.0"

// versionCode = MAJOR*1000000 + MINOR*10000 + PATCH*100 + N (N: the rc number 1-98 for
// -rc.N, 99 for a final release). Same rule as scripts/lib/version.sh, which the
// release workflow and both signing scripts apply to the tag; release-apk.sh checks the
// APK's versionCode against it. A versionName outside the rule fails every build. The
// pattern is the library's VERSION_RE without the anchors, character for character.
fun versionCodeOf(name: String): Int {
    val m = Regex(
        """(0|[123456789][0123456789]{0,2}|1[0123456789]{3}|20[0123456789]{2})\.(0|[123456789][0123456789]?)\.(0|[123456789][0123456789]?)(-rc\.([123456789]|[12345678][0123456789]|9[012345678]))?""",
    ).matchEntire(name)
        ?: throw GradleException(
            "versionName '$name' is not MAJOR.MINOR.PATCH[-rc.N] (MAJOR 0-2099, MINOR and PATCH 0-99, N 1-98)",
        )
    val g = m.groupValues
    val n = if (g[5].isEmpty()) 99 else g[5].toInt()
    return g[1].toInt() * 1_000_000 + g[2].toInt() * 10_000 + g[3].toInt() * 100 + n
}

android {
    // The app's identity (owner decision 2026-11-27): the applicationId is
    // permanent once an APK is installed (updates must match it and the
    // signing key).
    namespace = "dev.silas.vault"
    // `platforms;android-37.0`: AGP 9's minor-API form of the pinned compileSdk.
    val (compileMajor, compileMinor) = libs.versions.compileSdk.get().split('.').map(String::toInt)
    compileSdk {
        version = release(compileMajor) { minorApiLevel = compileMinor }
    }
    buildToolsVersion = libs.versions.buildTools.get()
    // Same NDK the toolchain action installs; AGP's native strip/merge tasks use it.
    ndkVersion = libs.versions.ndk.get()

    defaultConfig {
        applicationId = "dev.silas.vault"
        minSdk = libs.versions.minSdk.get().toInt()
        targetSdk = libs.versions.targetSdk.get().toInt()
        versionName = appVersionName
        versionCode = versionCodeOf(appVersionName)
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    buildTypes {
        release {
            // Unsigned here, APK and bundle alike: the owner signs offline (the APK with the
            // app key, the AAB with the Play upload key). No signingConfig, set explicitly so
            // that nothing (a debug key included) can sign bundleRelease; release-aab.sh
            // fails on any META-INF signature file in the AAB.
            signingConfig = null
            isMinifyEnabled = false
        }
    }

    buildFeatures {
        compose = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.toVersion(libs.versions.jvmTarget.get())
        targetCompatibility = JavaVersion.toVersion(libs.versions.jvmTarget.get())
    }

    // No Google-encrypted dependency metadata block, in the APK or in the bundle: Play does
    // not require it (owner decision 2026-12-05: maximum security and privacy).
    dependenciesInfo {
        includeInApk = false
        includeInBundle = false
    }

    lint {
        abortOnError = true
        checkReleaseBuilds = true
    }
}

dependencies {
    implementation(project(":core"))
    implementation(project(":ffi"))

    implementation(platform(libs.compose.bom))
    implementation(libs.compose.ui)
    implementation(libs.compose.material3)
    implementation(libs.activity.compose)
    implementation(libs.kotlinx.coroutines.android)
    implementation(libs.camera.core)
    implementation(libs.camera.camera2)
    implementation(libs.camera.lifecycle)
    implementation(libs.camera.view)
    implementation(libs.zxing.core)

    testImplementation(libs.junit)

    androidTestImplementation(libs.junit)
    androidTestImplementation(libs.androidx.test.core)
    androidTestImplementation(libs.androidx.test.runner)
    androidTestImplementation(libs.androidx.test.ext.junit)
    androidTestImplementation(libs.kotlinx.coroutines.core)
}
