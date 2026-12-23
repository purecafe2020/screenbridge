plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "io.screenbridge.screenbridge_mobile"
    compileSdk = flutter.compileSdkVersion
    // 与 scripts/build-libtorrent-android.sh 预编译 libtorrent 必须同一 NDK：
    // 不同 NDK 的 libc++ 符号面不同（如 __hash_memory），混链 undefined symbol。
    ndkVersion = "28.2.13676358"

    // Fixed signing key shared by local and CI builds so updates can overwrite
    // each other. Do NOT switch release back to the auto-generated debug key.
    // debug/profile use the SAME key when present (see buildTypes): a
    // debug-signed `flutter run` build cannot overwrite the release app,
    // and the Flutter tool then auto-uninstalls the old app (data loss:
    // license, pairing, login sessions) before reinstalling.
    val releaseKeyFile = file("../../signing/screenbridge.jks")
    signingConfigs {
        create("release") {
            storeFile = releaseKeyFile
            storeType = "PKCS12"
            storePassword = "screenbridge"
            keyAlias = "screenbridge"
            keyPassword = "screenbridge"
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "io.screenbridge.screenbridge_mobile"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // 包体精简：只打 arm64-v8a（CI 亦 --target-platform android-arm64）
        ndk {
            abiFilters.clear()
            abiFilters += "arm64-v8a"
        }
    }

    // 内置磁力引擎（libtorrent 薄桥）：仅当 CI 预编译库就绪
    // （SB_LIBTORRENT_PREFIX 环境变量）时才编原生库；本地无预编译
    // 库时跳过，App 运行时如实提示引擎未内置，不假装可用。
    val sbTorrentPrefix = System.getenv("SB_LIBTORRENT_PREFIX")
    if (!sbTorrentPrefix.isNullOrEmpty()) {
        externalNativeBuild {
            cmake {
                path = file("../../native/sb_torrent/CMakeLists.txt")
                version = "3.22.1"
            }
        }
        defaultConfig {
            externalNativeBuild {
                cmake {
                    arguments += "-DSB_LIBTORRENT_PREFIX=$sbTorrentPrefix"
                    arguments += "-DANDROID_STL=c++_static"
                    arguments += "-DANDROID_PLATFORM=android-24"
                    cppFlags += "-Os"
                }
            }
        }
    }

    buildTypes {
        // debug/profile: same fixed key as release whenever the keystore
        // is present, so `flutter run` / profile builds overwrite the
        // installed release app in place and keep its data. Only a fresh
        // clone without the keystore falls back to the auto debug key so
        // it still builds; such a build CANNOT overwrite a release-signed
        // install (signature conflict; Flutter would uninstall it and
        // wipe data) — restore the keystore before testing on a phone
        // that has the release app. See docs/android-signing.md.
        debug {
            if (releaseKeyFile.exists()) {
                signingConfig = signingConfigs.getByName("release")
            }
        }
        // No bare profile accessor in Kotlin DSL: type-safe accessors
        // exist only for AGP's debug/release. The Flutter Gradle plugin
        // creates the profile build type (initWith debug) when applied
        // in the plugins block above, so getByName finds it; create()
        // would duplicate it and maybeCreate() could silently make a
        // bare one without the debug defaults. (CI 2026-12-23 #48:
        // script compilation error on the bare accessor.)
        getByName("profile") {
            if (releaseKeyFile.exists()) {
                signingConfig = signingConfigs.getByName("release")
            }
        }
        release {
            // ALWAYS sign with the fixed shared keystore. NEVER fall back to
            // the debug key: a debug-signed APK cannot overwrite the release
            // app on a user's phone and causes signature-conflict reinstalls.
            // The keystore must exist (local file or restored from the GitHub
            // Secret in CI); if missing, fail the build instead of producing
            // an incompatible package.
            if (!releaseKeyFile.exists()) {
                throw GradleException(
                    "Release signing key missing: apps/mobile/signing/screenbridge.jks. " +
                    "Restore it before building; debug-signed APKs break update compatibility."
                )
            }
            signingConfig = signingConfigs.getByName("release")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    // 纯 Kotlin 实现的 ADB 客户端，不依赖 adb 二进制或 adb server
    // Apache-2.0；本项目为其二次分发，需在 README/NOTICE 中保留致谢
    //
    // 注意：README 里提到的 com.flyfishxu:kadb-mdns 并未发布到 Maven Central（404），
    // 因此 mDNS 发现改用系统的 NsdManager 自行实现，见 NsdDiscovery.kt。
    // 版本锁定说明：
    // 2.1.2 及以后版本的 AAR 要求 compileSdk >= 37，而本工程受 AGP 9.1.0 限制只能到 36。
    // 2.1.1 是最后一个 minCompileSdk=36 的版本，API 面与后续版本一致。
    implementation("com.flyfishxu:kadb:2.1.1")
    // FileProvider：Android 7+ 不允许用 file:// 安装 APK，必须用 content://
    implementation("androidx.core:core-ktx:1.13.1")
}

flutter {
    source = "../.."
}
