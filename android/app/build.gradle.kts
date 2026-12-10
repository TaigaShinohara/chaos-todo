import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 署名はプロジェクト専用キーストア（.local/ 配下、VM交換でも残る場所）を使う。
// 既定デバッグ鍵は使わない（鍵が変わると上書きインストールできずデータが消えるため）。
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("../.local/key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

android {
    namespace = "jp.dobulab.chaos_todo"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    signingConfigs {
        create("chaosTodo") {
            keyAlias = keystoreProperties["keyAlias"] as String?
            keyPassword = keystoreProperties["keyPassword"] as String?
            storeFile = keystoreProperties["storeFile"]?.let { rootProject.file(it as String) }
            storePassword = keystoreProperties["storePassword"] as String?
        }
    }

    defaultConfig {
        applicationId = "jp.dobulab.chaos_todo"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // ML Kit GenAI Prompt API (genai-prompt) が minSdk 26 を要求するため引き上げる。
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        debug {
            signingConfig = signingConfigs.getByName("chaosTodo")
        }
        release {
            signingConfig = signingConfigs.getByName("chaosTodo")
            // ★ 端末AI（ML Kit GenAI）を使うため R8 は明示的に切る。
            // 未指定だと Flutter Gradle Plugin が release で
            // isMinifyEnabled=true を既定で入れてしまい（FlutterPlugin.kt）、
            // R8 が ML Kit GenAI のクラスを変換して実機で生成だけが
            // 静かに死ぬ（アイデアホリホリで実踏み済み。
            // docs/ONDEVICE_NPE_INVESTIGATION.md 参照）。
            // v0.5.3 以前の交付 APK は mapping.txt に ML Kit の改名が
            // 残っており、R8 が有効だったことが実物で確認できている。
            isMinifyEnabled = false
            isShrinkResources = false
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    // 端末AI（Gemini Nano）は v0.6.0 から flutter_device_ai プラグイン
    // 経由。自前の genai-prompt 直依存は外した（プラグイン同梱版と
    // 版が競合しないようにするため）。
}

flutter {
    source = "../.."
}
