package ai.opencode.feature.session

import ai.opencode.core.dependencies.dependency
import ai.opencode.core.store.Effect
import ai.opencode.core.store.Reduced
import ai.opencode.core.store.Reducer
import ai.opencode.core.store.cancellable
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.SessionTerminal
import ai.opencode.server.TerminalEvent
import ai.opencode.server.TerminalFailure
import ai.opencode.server.model.OpenCodeSession
import ai.opencode.server.supportsTerminal

/** One visible attachment. Leaving the panel cancels the subscription, never the remote process. */
internal class TerminalFeature(
    private val server: OpenCodeServer,
    private val session: OpenCodeSession,
    private val display: TerminalDisplay,
    private val io: TerminalIO,
    private val lastTerminal: String?,
) : Reducer<TerminalFeature.State, TerminalFeature.Action> {
    data class State(
        val createIfEmpty: Boolean = false,
        val terminals: List<SessionTerminal> = emptyList(),
        val selected: SessionTerminal? = null,
        val picker: Boolean = false,
        val busy: Boolean = false,
        val connected: Boolean = false,
        val controlling: Boolean = false,
        val expanded: Boolean = false,
        val error: Int? = null,
    )

    sealed interface Action {
        data object Start : Action
        data object Pause : Action
        data class Listed(val items: List<SessionTerminal>) : Action
        data class Pick(val show: Boolean) : Action
        data class Choose(val terminal: SessionTerminal) : Action
        data object New : Action
        data class Created(val terminal: SessionTerminal) : Action
        data class End(val terminal: SessionTerminal) : Action
        data class Removed(val id: String) : Action
        data class Failed(val message: Int) : Action
        data object Expand : Action
        data object Control : Action
        data class Controller(val ours: Boolean) : Action
        data object Connected : Action
        data object Disconnected : Action
    }

    private enum class Request { List, Change, Stream }

    override fun reduce(state: State, action: Action): Reduced<State, Action> = when (action) {
        Action.Start -> list(state.copy(error = null))
        Action.Pause -> Reduced(
            state.copy(connected = false, controlling = false, picker = false, busy = false),
            Effect.cancel(listOf(Request.Stream, Request.List, Request.Change)),
        )
        is Action.Pick -> if (action.show) list(state.copy(picker = true)) else Reduced(state.copy(picker = false))
        is Action.Listed -> {
            val selected = action.items.firstOrNull { it.id == (state.selected?.id ?: lastTerminal) }
            val next = state.copy(createIfEmpty = false, terminals = action.items, busy = false, error = null)
            when {
                state.createIfEmpty && action.items.isEmpty() -> create(next)
                state.picker -> Reduced(next.copy(selected = selected ?: state.selected, error = state.error))
                selected != null && state.connected -> Reduced(next.copy(selected = selected))
                action.items.isEmpty() -> Reduced(next.copy(selected = null, connected = false, controlling = false), Effect.cancel(Request.Stream))
                else -> attach(next, selected ?: action.items.first(), false)
            }
        }
        is Action.Choose -> if (action.terminal.id == state.selected?.id && state.connected) {
            Reduced(state.copy(picker = false))
        } else {
            attach(state, action.terminal, false)
        }
        Action.New -> create(state)
        is Action.Created -> attach(state.copy(terminals = state.terminals + action.terminal, expanded = true), action.terminal, true)
        is Action.End -> {
            val client = dependency(OpenCodeClient)
            change(state, R.string.session_terminal_end_failed) {
                client.removeTerminal(server, action.terminal.id)
                Action.Removed(action.terminal.id)
            }
        }
        is Action.Removed -> {
            val next = state.copy(terminals = state.terminals.filterNot { it.id == action.id }, busy = false, picker = false)
            val other = next.terminals.firstOrNull()
            when {
                action.id != state.selected?.id -> Reduced(next)
                other == null -> Reduced(State(expanded = state.expanded), Effect.cancel(Request.Stream))
                else -> attach(next, other, false)
            }
        }
        is Action.Failed -> Reduced(state.copy(error = action.message, busy = false, picker = false))
        Action.Expand -> Reduced(state.copy(expanded = true))
        Action.Control -> Reduced(state.copy(expanded = true), Effect.run { io.takeControl() })
        is Action.Controller -> Reduced(state.copy(controlling = action.ours))
        Action.Connected -> Reduced(state.copy(connected = true, busy = false))
        Action.Disconnected -> Reduced(
            state.copy(connected = false, controlling = false, busy = false, error = R.string.session_terminal_lost),
        )
    }

    private fun list(state: State): Reduced<State, Action> {
        val client = dependency(OpenCodeClient)
        val effect = Effect.run<Action>(onError = { _, send -> send(Action.Failed(R.string.session_terminal_failed)) }) { send ->
            if (server.supportsTerminal() ?: client.persistentPty(server)) {
                send(Action.Listed(client.listTerminals(server, session.id)))
            } else {
                send(Action.Failed(R.string.session_terminal_unsupported))
            }
        }
        return Reduced(state.copy(busy = true), effect.cancellable(Request.List, cancelInFlight = true))
    }

    private fun create(state: State): Reduced<State, Action> {
        val client = dependency(OpenCodeClient)
        return change(state, R.string.session_terminal_create_failed) {
            Action.Created(client.createTerminal(server, session.id, session.directory, state.terminals))
        }
    }

    private fun change(state: State, error: Int, operation: suspend () -> Action): Reduced<State, Action> {
        if (state.busy && !state.picker) return Reduced(state)
        val effect = Effect.run<Action>(onError = { _, send -> send(Action.Failed(error)) }) { send -> send(operation()) }
        return Reduced(state.copy(busy = true, picker = false), Effect.merge(Effect.cancel(Request.List), effect.cancellable(Request.Change)))
    }

    private fun attach(state: State, item: SessionTerminal, takeControl: Boolean): Reduced<State, Action> {
        val client = dependency(OpenCodeClient)
        val next = state.copy(selected = item, connected = false, controlling = false, busy = true, picker = false, error = null)
        val stream = Effect.run<Action>(onError = { _, send -> send(Action.Disconnected) }) { send ->
            val attachment = Any()
            io.begin(attachment)
            if (state.selected?.id != item.id) display.resize(80, 24, reset = true)
            try {
                client.connectTerminal(server, item.id).collect { event ->
                    when (event) {
                        is TerminalEvent.Checkpoint -> display.resize(event.cols, event.rows, event.data, reset = true)
                        is TerminalEvent.Output -> display.write(event.data)
                        is TerminalEvent.Attached -> {
                            io.attach(event.connection)
                            display.resize(event.cols, event.rows)
                        }
                        TerminalEvent.Ready -> {
                            send(Action.Connected)
                            if (takeControl) io.takeControl()
                        }
                        is TerminalEvent.ControlChanged -> {
                            io.controlling = event.controller
                            send(Action.Controller(event.controller))
                        }
                        TerminalEvent.Ended -> send(Action.Removed(item.id))
                        is TerminalEvent.Failed -> when (event.failure) {
                            TerminalFailure.Unavailable -> send(Action.Removed(item.id))
                            else -> send(Action.Disconnected)
                        }
                    }
                }
            } finally {
                io.detach(attachment)
            }
        }
        return Reduced(next, Effect.merge(Effect.cancel(Request.List), stream.cancellable(Request.Stream, cancelInFlight = true)))
    }
}
