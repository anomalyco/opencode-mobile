package ai.opencode.app.embedded

import ai.opencode.app.BuildConfig
import ai.opencode.core.dependencies.DependencyKey
import ai.opencode.server.OpenCodeServer
import android.os.Build
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow

/** Why the embedded server can or cannot run here. */
enum class EmbeddedAvailability {
    /** Full flavor, arm64-v8a, runtime binaries present. */
    Available,

    /** Full flavor on a CPU the runtime has no build for (Bun is aarch64/x86_64 only). */
    UnsupportedAbi,

    /** The Universal (client-only) flavor; external servers only, by design. */
    NotInThisFlavor,

    /** Full flavor, but the runtime binaries are not in this APK (see RUNTIME_CONTRACT.md). */
    RuntimeMissing,
}

/**
 * The on-phone OpenCode server (Full flavor). Starting it returns the loopback server to connect
 * to, with a fresh per-boot password; it is never saved with the external servers. The Universal
 * flavor's implementation is inert. See RUNTIME_CONTRACT.md at the repo root for the binaries,
 * layout and environment this expects.
 */
interface EmbeddedServerClient {
    /** [EmbeddedAvailability.Available] or [EmbeddedAvailability.RuntimeMissing] in Full; inert in Universal. */
    fun runtimeAvailability(): EmbeddedAvailability

    /** Starts (or returns the running) server and waits until `GET /api/info` answers. */
    suspend fun start(): Result<OpenCodeServer>

    /** Stops the server process and its foreground service. Saved external servers are untouched. */
    fun stop()

    /** The running server, if any. */
    fun current(): OpenCodeServer?

    /** A session is open on the embedded server: hold a wake lock so a run survives screen-off. */
    fun setSessionActive(active: Boolean)

    /** Emits the new endpoint after a crash restart (new port and password). */
    val restarted: Flow<OpenCodeServer>

    companion object Key : DependencyKey<EmbeddedServerClient> {
        override val liveValue: EmbeddedServerClient get() = EmbeddedServerProvider.create()
        override val testValue: EmbeddedServerClient = InertEmbeddedServerClient
    }
}

private object InertEmbeddedServerClient : EmbeddedServerClient {
    override fun runtimeAvailability() = EmbeddedAvailability.NotInThisFlavor
    override suspend fun start(): Result<OpenCodeServer> =
        Result.failure(IllegalStateException("The embedded server is not in this build."))
    override fun stop() {}
    override fun current(): OpenCodeServer? = null
    override fun setSessionActive(active: Boolean) {}
    override val restarted: Flow<OpenCodeServer> = emptyFlow()
}

/** Flavor + ABI gate, shared by the reducer and the connection screen. */
object EmbeddedServerGate {
    const val REQUIRED_ABI = "arm64-v8a"

    val supportedAbis: List<String> get() = Build.SUPPORTED_ABIS?.toList().orEmpty()

    val hasRequiredAbi: Boolean get() = REQUIRED_ABI in supportedAbis

    fun availability(client: EmbeddedServerClient): EmbeddedAvailability = when {
        !BuildConfig.EMBEDDED_SERVER -> EmbeddedAvailability.NotInThisFlavor
        !hasRequiredAbi -> EmbeddedAvailability.UnsupportedAbi
        else -> client.runtimeAvailability()
    }
}
