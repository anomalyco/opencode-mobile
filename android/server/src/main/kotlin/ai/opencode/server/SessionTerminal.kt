package ai.opencode.server

import ai.opencode.server.live.OpenCodeReadCache

data class SessionTerminal(
    val id: String,
    val title: String,
    val process: String?,
    val cwd: String,
)

interface TerminalConnection {
    // A null input takes control or resizes; a non-null input types at that size.
    fun send(cols: Int, rows: Int, input: String? = null): Boolean
}

sealed interface TerminalEvent {
    // Reset the display before applying these VT bytes.
    class Checkpoint(val cols: Int, val rows: Int, val data: ByteArray) : TerminalEvent

    data class Attached(val connection: TerminalConnection, val cols: Int, val rows: Int) : TerminalEvent

    class Output(val data: ByteArray) : TerminalEvent

    data object Ready : TerminalEvent

    data class ControlChanged(val controller: Boolean) : TerminalEvent

    data object Ended : TerminalEvent

    data class Failed(val failure: TerminalFailure) : TerminalEvent
}

enum class TerminalFailure {
    Unavailable,
    Disconnected,
}

// Unknown until the first /api/info response.
fun OpenCodeServer.supportsTerminal(): Boolean? = OpenCodeReadCache.shared.terminalSupport(persistenceID)
