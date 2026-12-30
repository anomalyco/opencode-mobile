package ai.opencode.server

/**
 * SHΞN embedded server identity. The server that runs inside the Full flavor is never saved with
 * the external servers: its port and password are per-boot, so a saved entry would be stale on the
 * next launch and could shadow a real Termux/PC server. It is recognised by [MARKER] in
 * [OpenCodeServer.reportedHostname] plus a loopback address, and [placeholder] is the synthetic
 * entry menus show before it has started.
 */
object ShenEmbeddedServer {
    const val MARKER = "shen-embedded"
    const val DISPLAY_NAME = "This phone (SHΞN)"
    const val USERNAME = "opencode"

    /** The menu entry for the embedded server before it runs; port 0 means "not started yet". */
    val placeholder: OpenCodeServer
        get() = OpenCodeServer(
            url = "http://127.0.0.1:0",
            username = USERNAME,
            password = "",
            name = DISPLAY_NAME,
            reportedHostname = MARKER,
        )

    fun at(port: Int, password: String): OpenCodeServer = OpenCodeServer(
        url = "http://127.0.0.1:$port",
        username = USERNAME,
        password = password,
        name = DISPLAY_NAME,
        reportedHostname = MARKER,
    )
}

/** The embedded on-phone server (running, or [ShenEmbeddedServer.placeholder]). */
val OpenCodeServer.isShenEmbedded: Boolean
    get() = reportedHostname == ShenEmbeddedServer.MARKER &&
        (url.startsWith("http://127.0.0.1:") || url.startsWith("http://localhost:"))
