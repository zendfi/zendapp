import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    id("kotlin-android")
    id("dev.flutter.flutter-gradle-plugin")
}

// The Ziro merchant app (lib/main_ziro.dart) is this same project built as a second app, so a
// merchant can install it next to Zend (or without it):
//
//   ZIRO_APP=true flutter build apk --release -t lib/main_ziro.dart
//
// Left unset, nothing here changes: the Zend app keeps its id, manifest and Firebase set-up. When
// set, the build gets its own application id and manifest (src/ziro/AndroidManifest.xml: its own
// name, no Zend links, sign-in coming back through ziro.usezend.app) and leaves Firebase out
// (push is Zend's; google-services.json has no entry for the Ziro id).
val isZiro = System.getenv("ZIRO_APP") == "true"
if (!isZiro) {
    apply(plugin = "com.google.gms.google-services")
}

// Load signing config from key.properties (local dev) or CI env vars
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

fun prop(key: String): String? =
    keystoreProperties.getProperty(key)?.takeIf { it.isNotBlank() }

android {
    namespace = "com.zendfi.zendapp"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    signingConfigs {
        create("release") {
            keyAlias     = prop("keyAlias")     ?: System.getenv("KEY_ALIAS")      ?: "zend"
            keyPassword  = prop("keyPassword")  ?: System.getenv("KEY_PASSWORD")   ?: ""
            storeFile    = file(prop("storeFile") ?: "zend.jks")
            storePassword = prop("storePassword") ?: System.getenv("STORE_PASSWORD") ?: ""
        }
    }

    defaultConfig {
        applicationId = if (isZiro) "com.zendfi.ziro" else "com.zendfi.zendapp"
        minSdk        = flutter.minSdkVersion
        targetSdk     = flutter.targetSdkVersion
        versionCode   = flutter.versionCode
        versionName   = flutter.versionName
    }

    sourceSets {
        if (isZiro) {
            getByName("main") {
                manifest.srcFile("src/ziro/AndroidManifest.xml")
                res.srcDir("src/ziro/res")
            }
        }
    }
    buildTypes {
        release {
            signingConfig   = signingConfigs.getByName("release")
            isMinifyEnabled = false
            isShrinkResources = false
        }
        debug {
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    // Core library desugaring — required by flutter_local_notifications
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    // Firebase BoM — manages compatible versions across all Firebase libraries
    implementation(platform("com.google.firebase:firebase-bom:34.0.0"))
    implementation("com.google.firebase:firebase-messaging")
    // firebase-analytics intentionally omitted: there is no firebase_analytics
    // Dart package and no analytics call anywhere in lib/, so it only added
    // weight and a data-collection disclosure obligation on the Play Data
    // Safety form. FCM push delivery does not require it — analytics is only
    // needed for Notifications-composer campaign metrics, which we do not use.
}
