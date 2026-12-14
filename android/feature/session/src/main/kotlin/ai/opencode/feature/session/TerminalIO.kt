package ai.opencode.feature.session

import ai.opencode.server.TerminalConnection

/** Keep bytes and grid updates out of session state. Only resize the remote shell while we own it. */
internal class TerminalIO {
    private var localGrid: TerminalGrid? = null
    private var connection: TerminalConnection? = null
    private var requested = false
    var controlling = false

    fun attach(socket: TerminalConnection) {
        connection = socket
    }

    private var attachment: Any? = null

    fun begin(token: Any) {
        attachment = token
        connection = null
        controlling = false
        requested = false
    }

    fun detach(token: Any) {
        if (token !== attachment) return
        attachment = null
        connection = null
        requested = false
        controlling = false
    }

    fun takeControl() {
        requested = true
        localGrid?.let(::resize)
    }

    fun resize(grid: TerminalGrid) {
        localGrid = grid
        if (!requested && !controlling) return
        requested = false
        connection?.send(grid.cols, grid.rows)
    }

    fun input(text: String) {
        val size = localGrid ?: return
        // Input frames also reclaim control if another device was used last.
        connection?.send(size.cols, size.rows, text)
    }
}
