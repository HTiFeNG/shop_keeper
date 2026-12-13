plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.shop.shopkeeper"
    compileSdk = 36
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.shop.shopkeeper"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24
        targetSdk = 36
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // 只打进 arm64 的原生库。
        //
        // ⚠️ 光在命令行加 `--target-platform android-arm64` 是**不够**的：那只管
        // Flutter 引擎（libflutter.so / libapp.so），**第三方插件的 .so 由这里决定**
        // —— 不设的话扫码库等每个 ABI 各带一份，白白多出约 9MB。
        // 本项目只有作者本人使用，用不到 x86_64（模拟器）和 armeabi-v7a（老 32 位机）。
        // 若哪天要在模拟器里跑，把下面这段注释掉即可。
        ndk {
            abiFilters += listOf("arm64-v8a")
        }
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")

            // 挂上自定义的 keep / dontwarn 规则。
            // `proguardFiles(...)` 是**追加**（不是 setProguardFiles 那种覆盖），
            // 所以 Flutter 插件自己注入的规则仍然生效。
            //
            // 需要它是因为 google_mlkit_text_recognition 的 Dart 层引用了 5 种文字
            // 系统的 Options 类，而我们只装了中文那一份 —— 其余 3 个在 R8 眼里是
            // 「缺失类」，会让 minifyReleaseWithR8 直接失败。详见 proguard-rules.pro。
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    // ML Kit 中文文字识别模型。
    //
    // ⚠️ google_mlkit_text_recognition **默认只内置 Latin 识别**，不加这一行
    // 中文会认成乱码（看上去像「识别失败」）。代价是安装包 +约 15MB。
    // 只加中文：日/韩/天城体用不上，加一个就多一份体积。
    implementation("com.google.mlkit:text-recognition-chinese:16.0.1")
}
