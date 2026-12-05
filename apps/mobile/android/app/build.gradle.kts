plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "io.screenbridge.screenbridge_mobile"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    // Fixed signing key shared by local and CI builds so updates can overwrite
    // each other. Do NOT switch release back to the auto-generated debug key.
    signingConfigs {
        create("release") {
            storeFile = file("../../signing/screenbridge.jks")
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
    }

    buildTypes {
        release {
            // Use the fixed shared keystore when present (restored from GitHub
            // Secret in CI). Fall back to debug signing for local dev builds
            // without the key so `flutter build` still works out of the box.
            val keyFile = file("../../signing/screenbridge.jks")
            signingConfig = if (keyFile.exists()) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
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
