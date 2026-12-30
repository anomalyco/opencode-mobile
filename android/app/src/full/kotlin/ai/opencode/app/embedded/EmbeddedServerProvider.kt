package ai.opencode.app.embedded

/** Full flavor: the real on-phone server. */
object EmbeddedServerProvider {
    fun create(): EmbeddedServerClient = EmbeddedServerManager
}
