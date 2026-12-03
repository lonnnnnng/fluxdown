plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

import java.util.Properties

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystorePropertiesFile.inputStream().use { keystoreProperties.load(it) }
}
val hasReleaseKeystore =
    keystoreProperties["storeFile"] != null &&
        keystoreProperties["storePassword"] != null &&
        keystoreProperties["keyAlias"] != null &&
        keystoreProperties["keyPassword"] != null

// 作者: long。Debug 与 Profile 真机验收都必须隔离应用身份，不能覆盖用户正式安装。
val runtimeValidation = System.getenv("FLUXDOWN_ANDROID_VALIDATION") == "1"
check(!runtimeValidation || gradle.startParameter.taskNames.none { it.contains("release", ignoreCase = true) }) {
    "独立验证包仅允许 Debug 或 Profile 构建，禁止作为正式发行包。"
}

android {
    namespace = "dev.fluxdown.mobile"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "28.2.13676358"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "dev.fluxdown.mobile"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    packaging {
        jniLibs {
            // 作者: long
            // 第三方插件以预编译 .so 形式提供多 ABI，abiFilters 不会过滤这些输入；
            // 在最终打包阶段排除非 arm64 目录，确保 APK/AAB 不携带无法使用的副本。
            excludes += setOf("**/armeabi-v7a/**", "**/x86_64/**")
        }
    }

    signingConfigs {
        create("release") {
            if (hasReleaseKeystore) {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        debug {
            if (runtimeValidation) applicationIdSuffix = ".validation"
        }
        named("profile") {
            if (runtimeValidation) applicationIdSuffix = ".validation"
        }
        release {
            signingConfig = if (hasReleaseKeystore) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

flutter {
    source = "../.."
}
