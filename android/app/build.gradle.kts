plugins {
    id("opencode.android.application")
}

// The languages the app is translated into (docs/translating.md).
val appLanguages = listOf(
    "en", "am", "ar", "az", "b+pa+Arab", "bg", "bn", "bs", "ca", "cs", "da", "de", "dv", "dz", "el",
    "es", "et", "fa", "fi", "fo", "fr", "hi", "hr", "hu", "hy", "in", "is", "it", "iw", "ja", "ka",
    "km", "ko", "lo", "lt", "lv", "mk", "mn", "ms", "my", "nb", "ne", "nl", "pl", "pt-rBR", "ro",
    "ru", "si", "sk", "sl", "sq", "sr", "sv", "tg", "th", "tk", "tr", "uk", "ur", "uz", "vi",
    "zh-rCN", "zh-rTW",
)

android {
    namespace = "ai.opencode.app"
    // Side-by-side community fork package; never change after the first release.
    val keystorePath: String? = System.getenv("KEYSTORE_PATH")
    signingConfigs {
        if (keystorePath != null) {
            create("release") {
                storeFile = file(keystorePath)
                storePassword = System.getenv("KEYSTORE_PASSWORD")
                keyAlias = System.getenv("KEY_ALIAS")
                keyPassword = System.getenv("KEY_PASSWORD")
            }
        }
    }
    defaultConfig {
        applicationId = "ai.opencode.mobilecode.shen"
        // CI stamps builds so testers can tell them apart: the version code (each build installs
        // over the last), the release's version (OC_VERSION_NAME) for releases, else the short
        // commit SHA in the name.
        // CI stamps the code (see shen-build-release.yml): artifact builds sit strictly between
        // the previous release (91801) and the next tag release (91901), so either installs over
        // the other in the right direction. The local default is the bottom of that window.
        versionCode = providers.environmentVariable("OC_VERSION_CODE").orNull?.toIntOrNull() ?: 91802
        versionName = providers.environmentVariable("OC_VERSION_NAME").orNull
            ?: ("0.9.19-shen.ci.local" + (providers.environmentVariable("OC_VERSION_SUFFIX").orNull?.let { "-$it" } ?: ""))
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }
    // SHΞN flavors: one app, same applicationId and signing config, so either flavor installs
    // over the other (and over shen-v0.9.18.1) keeping data and saved external servers.
    //  - full: embedded on-phone server (arm64-v8a only; the runtime has no 32-bit build).
    //    useLegacyPackaging extracts jniLibs so libopencode.so can be executed from
    //    nativeLibraryDir (see RUNTIME_CONTRACT.md).
    //  - universal: client only, every ABI, external servers exactly as before.
    flavorDimensions += "distribution"
    productFlavors {
        create("full") {
            dimension = "distribution"
            buildConfigField("boolean", "EMBEDDED_SERVER", "true")
            buildConfigField("String", "FLAVOR_NAME", "\"full\"")
            ndk { abiFilters += "arm64-v8a" }
        }
        create("universal") {
            dimension = "distribution"
            buildConfigField("boolean", "EMBEDDED_SERVER", "false")
            buildConfigField("String", "FLAVOR_NAME", "\"universal\"")
        }
    }
    // AGP has no per-flavor packaging, so this applies to both flavors: legacy packaging
    // extracts jniLibs to nativeLibraryDir, which the Full flavor needs to execute
    // libopencode.so and the bundled tools (Universal just extracts its libraries too).
    // The runtime binaries are executables, not linkable libraries: never strip them
    // (see RUNTIME_CONTRACT.md).
    packaging {
        jniLibs {
            useLegacyPackaging = true
            keepDebugSymbols += listOf(
                "**/libopencode.so", "**/libbun.so", "**/libshen-launcher.so",
                "**/libtoybox.so", "**/libbash.so", "**/libgit.so",
                "**/libgit-remote-http.so", "**/libcurlbin.so", "**/librg.so",
                "**/libpythonbin.so", "**/libpython3.14.so",
                "**/libssl_python.so", "**/libcrypto_python.so",
                "**/libsqlite3_python.so",
            )
        }
    }
    // The release bundle is built unsigned; android-release.yml signs it with the Play upload key.
    buildTypes {
        debug {
            applicationIdSuffix = ".debug"
        }
        release {
            // R8 is what makes Compose fast in release: it strips the debug-only paths, inlines
            // and devirtualises the runtime. Libraries ship their own keep rules;
            // proguard-rules.pro holds workarounds.
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            signingConfigs.findByName("release")?.let { signingConfig = it }
        }
        create("benchmark") {
            initWith(getByName("release"))
            matchingFallbacks += "release"
            applicationIdSuffix = ".benchmark"
            signingConfig = signingConfigs.getByName("debug")
            isDebuggable = false
            isProfileable = true
        }
    }
    buildFeatures {
        buildConfig = true
    }
    androidResources {
        // Library (Material, AndroidX) translations are kept only for the app's own languages, so
        // their labels, e.g. a sheet's "Drag handle", never read in a language the app isn't in.
        localeFilters += appLanguages
        // Android's per-app language setting lists the languages that have a values-xx folder.
        generateLocaleConfig = true
    }
}

dependencies {
    implementation(project(":core"))
    implementation(project(":server"))
    implementation(project(":feature:session"))
    implementation(project(":feature:transcript"))
    implementation(project(":feature:composer"))
    implementation(project(":feature:drawer"))
    implementation(project(":feature:settings"))
    implementation(project(":feature:voice"))
    implementation(project(":feature:media"))
    implementation(project(":feature:system"))
    implementation(project(":devtools"))
    implementation(libs.compose.material3)
    implementation(libs.compose.material3.adaptive)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.core.splashscreen)
    implementation(libs.androidx.profileinstaller)
    implementation(libs.androidx.navigation3.runtime)
    implementation(libs.androidx.navigation3.ui)
    implementation(libs.androidx.lifecycle.process)
    implementation(libs.androidx.work.runtime)
    debugImplementation(libs.compose.ui.tooling)
    // TestIsolationGuard, WireFixture and the network block (see AGENTS.md "Tests").
    testImplementation(testFixtures(project(":server")))
    // AppWideWorkTests: real window stores, whose sends need Android's main looper.
    testImplementation(libs.robolectric)
    constraints {
        implementation(libs.androidx.fragment) {
            because("Firebase Messaging's Play services pull in fragment 1.1.0, which Google Play flags as outdated")
        }
        implementation(libs.androidx.navigationevent) {
            because("1.1.x throws when a popup closes during a predictive back gesture")
        }
    }
}
