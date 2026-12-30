package ai.opencode.app.embedded

import ai.opencode.server.OpenCodeServer
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow

/** Universal flavor: client only. External servers (Termux/PC) work exactly as before. */
object EmbeddedServerProvider {
    fun create(): EmbeddedServerClient = UniversalEmbeddedServerClient
}

private object UniversalEmbeddedServerClient : EmbeddedServerClient {
    override fun runtimeAvailability() = EmbeddedAvailability.NotInThisFlavor
    override suspend fun start(): Result<OpenCodeServer> =
        Result.failure(IllegalStateException("The embedded server is only in the Full flavor."))
    override fun stop() {}
    override fun current(): OpenCodeServer? = null
    override fun setSessionActive(active: Boolean) {}
    override val restarted: Flow<OpenCodeServer> = emptyFlow()
}
