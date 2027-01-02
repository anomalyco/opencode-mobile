plugins {
    id("opencode.android.library")
}

android {
    namespace = "ai.opencode.server"
    ndkVersion = "27.2.12479018"
    defaultConfig {
        externalNativeBuild {
            cmake {
                abiFilters += "arm64-v8a"
            }
        }
    }
    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }
    // Shared test support (WireFixture, the network block's guard plugin) for modules above.
    testFixtures { enable = true }
}

dependencies {
    api(project(":core"))
    api(libs.okhttp)
    implementation(libs.okhttp.sse)
    implementation(libs.tink.android)
    testImplementation(libs.okhttp.mockwebserver)
    testFixturesApi(testFixtures(project(":core")))
}
