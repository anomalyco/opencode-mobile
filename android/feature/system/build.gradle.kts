plugins {
    id("opencode.android.feature")
}

val notifyRelayUrl = providers.gradleProperty("opencode.notifyRelayUrl")
    .orElse(providers.environmentVariable("OPENCODE_NOTIFY_RELAY_URL"))
    .orElse("https://opencode-notify-relay.anomalyco.workers.dev")
    .get()
val notifyRelayTransport = providers.gradleProperty("opencode.notifyRelayTransport")
    .orElse(providers.environmentVariable("OPENCODE_NOTIFY_RELAY_TRANSPORT"))
    .orElse("fcm")
    .get()

android {
    namespace = "ai.opencode.feature.system"
    buildFeatures {
        buildConfig = true
    }
    defaultConfig {
        buildConfigField("String", "NOTIFY_RELAY_URL", "\"$notifyRelayUrl\"")
        buildConfigField("String", "NOTIFY_RELAY_TRANSPORT", "\"$notifyRelayTransport\"")
    }
}

// The graph is acyclic: media, voice, system < transcript, composer, settings < session < drawer <
// app.
dependencies {
    implementation(libs.glance.appwidget)
    implementation(libs.glance.material3)
    implementation(libs.androidx.work.runtime)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.lifecycle.process)
    implementation(libs.firebase.messaging)
    implementation(libs.androidx.datastore.preferences)
    // Share encoder pixels, AppSearch documents, MimeTypeMap and the live inbox's Context in the ported JVM tests.
    testImplementation(libs.robolectric)
}
