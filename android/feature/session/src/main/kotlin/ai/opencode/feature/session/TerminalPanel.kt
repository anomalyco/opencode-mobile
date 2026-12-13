package ai.opencode.feature.session

import ai.opencode.core.R as CoreR
import ai.opencode.core.store.Store
import ai.opencode.core.store.collectState
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodeIconButton
import ai.opencode.core.ui.OpenCodeIconButtonStyle
import ai.opencode.core.ui.OpenCodePrimaryButton
import ai.opencode.core.ui.OpenCodeShape
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.feature.session.TerminalFeature.Action
import ai.opencode.feature.session.TerminalFeature.State
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.OpenCodeSession
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.currentStateAsState
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.filterNotNull

@Composable
internal fun TerminalPanel(
    server: OpenCodeServer,
    session: OpenCodeSession,
    docked: Boolean,
    covered: Boolean,
    visible: Boolean,
    lastTerminal: String?,
    createIfEmpty: Boolean,
    onSelected: (String) -> Unit,
    onClose: () -> Unit,
) {
    val display = rememberTerminalDisplay()
    val io = remember { TerminalIO() }
    val store = remember {
        val initial = State(busy = true, createIfEmpty = createIfEmpty)
        Store(initial, TerminalFeature(server, session, display, io, lastTerminal))
    }
    val state by store.collectState()
    LaunchedEffect(state.selected?.id) { state.selected?.let { onSelected(it.id) } }
    // Resizing returns a full screen checkpoint. Skip intermediate IME and drag sizes.
    LaunchedEffect(display) {
        snapshotFlow { display.localGrid }.filterNotNull().collectLatest { grid ->
            delay(80)
            io.resize(grid)
        }
    }
    val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateAsState()
    val active = !covered && lifecycle.isAtLeast(Lifecycle.State.STARTED)
    DisposableEffect(store) { onDispose { store.close() } }
    DisposableEffect(active) {
        if (active) store.send(Action.Start)
        onDispose { if (active) store.send(Action.Pause) }
    }

    val colors = OpenCodeTheme.colors
    TerminalFrame(docked, visible && !covered && !state.picker, state.expanded, { store.send(Action.Expand) }, onClose) { drag, full ->
        Header(state, full, docked, server.displayName, drag, onClose, store::send)
        HorizontalDivider(color = colors.border)
        Box(Modifier.weight(1f).fillMaxWidth().background(colors.canvas), contentAlignment = Alignment.Center) {
            if (state.selected != null) {
                TerminalSurface(
                    display,
                    Modifier.fillMaxSize().padding(horizontal = 10.dp, vertical = 6.dp),
                    inControl = state.controlling && !state.picker && visible,
                    onInput = io::input,
                    onNeedsReplay = { if (active) { store.send(Action.Pause); store.send(Action.Start) } },
                )
            } else {
                EmptyTerminal(state, store::send)
            }
        }
        if (state.selected != null) {
            if (state.controlling && state.error == null) {
                val ime = WindowInsets.ime
                val density = LocalDensity.current
                val shown by remember(ime, density) { derivedStateOf { ime.getBottom(density) > 0 } }
                TerminalKeys(
                    ctrl = display.ctrlLatched,
                    keyboardVisible = shown,
                    onCtrl = { display.ctrlLatched = !display.ctrlLatched },
                    onKey = display::sendKey,
                    onKeyboard = { if (shown) display.hideKeyboard() else display.showKeyboard() },
                )
            } else {
                WatchBar(state, store::send)
            }
        }
    }
    if (state.picker) {
        TerminalPicker(
            state.terminals,
            state.selected?.id,
            onChoose = { store.send(Action.Choose(it)) },
            onNew = { store.send(Action.New) },
            onEnd = { store.send(Action.End(it)) },
            onDismiss = { store.send(Action.Pick(false)) },
        )
    }
}

@Composable
private fun Header(state: State, full: Boolean, docked: Boolean, server: String, modifier: Modifier, onClose: () -> Unit, send: (Action) -> Unit) {
    val colors = OpenCodeTheme.colors
    Box(modifier.fillMaxWidth().padding(horizontal = 4.dp)) {
        if (!full) Spacer(Modifier.align(Alignment.TopCenter).padding(top = 5.dp).size(32.dp, 4.dp).background(colors.border, OpenCodeShape.capsule))
        Row(Modifier.fillMaxWidth().heightIn(min = 56.dp), verticalAlignment = Alignment.CenterVertically) {
            val canPick = state.selected != null && (!state.busy || state.picker)
            Row(
                Modifier.weight(1f).heightIn(min = 48.dp)
                    .clickable(enabled = canPick, role = Role.Button) { send(Action.Pick(true)) }.padding(horizontal = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                OpenCodeIcon(SFSymbol.Terminal, null, size = 20.dp, tint = colors.text)
                Column(Modifier.weight(1f, fill = false)) {
                    Text(
                        state.selected?.title ?: stringResource(CoreR.string.core_experiment_terminal_title),
                        style = OpenCodeTextStyles.headline, color = colors.text, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    )
                    if (full) Text(server, style = OpenCodeTextStyles.caption1, color = colors.secondaryText, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                if (state.selected != null) OpenCodeIcon(SFSymbol.ChevronDown, null, size = 16.dp, tint = colors.secondaryText)
            }
            if (!full) {
                OpenCodeIconButton(
                    SFSymbol.ArrowUpRight, stringResource(R.string.session_terminal_expand),
                    onClick = { send(Action.Expand) }, style = OpenCodeIconButtonStyle.Standard,
                )
            }
            OpenCodeIconButton(
                if (full || docked) SFSymbol.Xmark else SFSymbol.ChevronDown, stringResource(R.string.session_terminal_hide),
                onClick = onClose, style = OpenCodeIconButtonStyle.Standard,
            )
        }
    }
}

@Composable
private fun EmptyTerminal(state: State, send: (Action) -> Unit) {
    val colors = OpenCodeTheme.colors
    Column(Modifier.padding(16.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        val label = state.error ?: if (state.busy) R.string.session_terminal_connecting else R.string.session_terminal_empty
        Text(stringResource(label), style = OpenCodeTextStyles.subheadline, color = colors.secondaryText)
        if (!state.busy && state.error != R.string.session_terminal_unsupported) {
            val retry = state.error != null
            OpenCodePrimaryButton(stringResource(if (retry) CoreR.string.common_retry else R.string.session_terminal_new), {
                send(if (retry) Action.Start else Action.New)
            })
        }
    }
}

@Composable
private fun WatchBar(state: State, send: (Action) -> Unit) {
    val colors = OpenCodeTheme.colors
    HorizontalDivider(color = colors.border)
    Row(
        Modifier.fillMaxWidth().padding(start = 16.dp, end = 10.dp, top = 8.dp, bottom = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        val label = state.error ?: if (state.connected) R.string.session_terminal_watching else R.string.session_terminal_connecting
        if (state.connected && state.error == null) Spacer(Modifier.size(7.dp).background(colors.diffAddedText, OpenCodeShape.circle))
        Text(stringResource(label), Modifier.weight(1f), style = OpenCodeTextStyles.footnote, color = colors.secondaryText)
        if (state.error != null) {
            OpenCodePrimaryButton(stringResource(CoreR.string.common_retry), { send(Action.Start) })
        } else {
            OpenCodePrimaryButton(onClick = { send(Action.Control) }, enabled = state.connected) {
                OpenCodeIcon(SFSymbol.Keyboard, null, size = 18.dp)
                Text(stringResource(R.string.session_terminal_control), Modifier.padding(start = 8.dp), maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}
