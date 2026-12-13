package ai.opencode.feature.session

import ai.opencode.core.R as CoreR
import ai.opencode.core.motion.MotionPhase
import ai.opencode.core.motion.MotionRole
import ai.opencode.core.motion.rememberReduceMotion
import ai.opencode.core.store.StoreOf
import ai.opencode.core.store.observe
import ai.opencode.core.ui.OpenCodeShape
import ai.opencode.core.ui.OpenCodeSurfaces
import ai.opencode.core.ui.inContainer
import ai.opencode.core.ui.openCodeHairline
import ai.opencode.feature.session.SessionFeature.Action
import ai.opencode.feature.session.SessionFeature.State
import androidx.activity.compose.PredictiveBackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.MutableTransitionState
import androidx.compose.animation.core.animate
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.statusBars
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.offset
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

@Composable
internal fun SessionTerminalLayout(
    modifier: Modifier,
    store: StoreOf<State, Action>,
    visible: Boolean,
    content: @Composable BoxScope.() -> Unit,
) {
    BoxWithConstraints(modifier.fillMaxSize()) {
        val docked = maxWidth >= 840.dp
        val panel = remember { MutableTransitionState(false) }
        panel.targetState = visible
        val chat = when {
            !panel.currentState && !visible -> Modifier
            docked -> Modifier.fillMaxWidth(0.5f)
            else -> Modifier.clearAndSetSemantics {}
        }
        Box(chat, content = content)
        val reduced = rememberReduceMotion()
        val fade = reduced || docked
        val short = maxHeight < 520.dp
        var lastTerminal by rememberSaveable(store) { mutableStateOf<String?>(null) }
        AnimatedVisibility(
            visibleState = panel,
            modifier = Modifier.align(Alignment.BottomEnd).fillMaxWidth(if (docked) 0.5f else 1f),
            enter = if (fade) fadeIn(MotionRole.Swap.animation(reduceMotion = reduced))
            else slideInVertically(MotionRole.PanelOpen.animation()) { if (short) it else it / 2 },
            exit = if (fade) fadeOut(MotionRole.Swap.animation(MotionPhase.Exit, reduced))
            else slideOutVertically(MotionRole.PanelClose.animation(MotionPhase.Exit)) { it },
        ) {
            val session by store.observe { it.session }
            val server by store.observe { it.server }
            val covered by store.observe { it.isCovered }
            val current = session ?: return@AnimatedVisibility
            // A restored panel must not restart a shell that the user already ended.
            var firstOpen by rememberSaveable { mutableStateOf(true) }
            key(server, current.id, current.directory) {
                TerminalPanel(
                    server, current, docked, covered, visible,
                    lastTerminal = lastTerminal,
                    createIfEmpty = firstOpen,
                    onSelected = {
                        firstOpen = false
                        lastTerminal = it
                    },
                    onClose = { store.send(Action.ShowTerminal(false)) },
                )
            }
        }
    }
}

@Composable
internal fun TerminalFrame(
    docked: Boolean,
    visible: Boolean,
    expanded: Boolean,
    onExpand: () -> Unit,
    onClose: () -> Unit,
    content: @Composable ColumnScope.(headerModifier: Modifier, full: Boolean) -> Unit,
) {
    val reduced = rememberReduceMotion()
    val scope = rememberCoroutineScope()
    val back = remember { Animatable(0f) }
    PredictiveBackHandler(enabled = visible && !docked) { events ->
        try {
            events.collect { back.snapTo(it.progress) }
            onClose()
        } catch (cancelled: CancellationException) {
            scope.launch { back.animateTo(0f, MotionRole.Release.animation()) }
            throw cancelled
        }
    }
    val label = stringResource(CoreR.string.core_experiment_terminal_title)
    BoxWithConstraints(Modifier.fillMaxSize().clipToBounds()) {
        val full = expanded || docked || maxHeight < 520.dp
        val target = if (full) 1f else 0.5f
        var fraction by remember { mutableFloatStateOf(target) }
        LaunchedEffect(target) {
            if (reduced) fraction = target
            else animate(fraction, target, animationSpec = MotionRole.PanelOpen.animation()) { value, _ -> fraction = value }
        }
        val heightPx = constraints.maxHeight.coerceAtLeast(1)
        val threshold = with(LocalDensity.current) { 48.dp.toPx() }
        var dragOffset by remember { mutableFloatStateOf(0f) }
        val dragHeader = if (docked) Modifier else Modifier.draggable(
            orientation = Orientation.Vertical,
            state = rememberDraggableState { delta ->
                if (full || dragOffset > 0f || (fraction <= 0.5f && delta > 0f)) {
                    dragOffset = (dragOffset + delta).coerceAtLeast(0f)
                } else {
                    fraction = (fraction - delta / heightPx).coerceIn(0.5f, 1f)
                }
            },
            onDragStopped = { velocity ->
                val drag = if (full || dragOffset > 0f) dragOffset else (target - fraction) * heightPx
                when {
                    drag > threshold || velocity > 1000f -> onClose()
                    !full && (drag < -threshold || velocity < -1000f) -> onExpand()
                    dragOffset > 0f -> animate(dragOffset, 0f, animationSpec = MotionRole.Release.animation()) { value, _ -> dragOffset = value }
                    else -> animate(fraction, target, animationSpec = MotionRole.Release.animation()) { value, _ -> fraction = value }
                }
            },
        )
        if (!docked) {
            Box(Modifier.fillMaxSize().clickable(interactionSource = null, indication = null, onClick = onClose).clearAndSetSemantics {})
        }
        val filled by remember(full) { derivedStateOf { full && fraction >= 0.999f } }
        val statusBars = WindowInsets.statusBars.inContainer()
        val shape = if (filled) RectangleShape else OpenCodeShape.sheetTop
        Surface(
            shape = shape,
            color = OpenCodeSurfaces.color,
            shadowElevation = if (filled) 0.dp else OpenCodeSurfaces.popoverShadow,
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .fillMaxWidth()
                .layout { measurable, bounds ->
                    val height = (bounds.maxHeight * fraction.coerceIn(0.5f, 1f)).roundToInt().coerceIn(1, bounds.maxHeight)
                    val child = measurable.measure(bounds.copy(minHeight = height, maxHeight = height))
                    layout(child.width, child.height) { child.place(0, 0) }
                }
                .graphicsLayer {
                    translationY = dragOffset +
                        if (reduced || docked) 0f else size.height * back.value * 0.12f
                    alpha = 1f - back.value * 0.25f
                }
                .then(if (docked || !filled) Modifier.openCodeHairline(shape) else Modifier)
                .semantics { paneTitle = label },
        ) {
            Column(
                Modifier.fillMaxSize()
                    .layout { measurable, bounds ->
                        val progress = (fraction * 2 - 1).coerceIn(0f, 1f)
                        val inset = (statusBars.getTop(this) * progress).roundToInt()
                        val child = measurable.measure(bounds.offset(vertical = -inset))
                        layout(child.width, child.height + inset) { child.place(0, inset) }
                    }
                    .navigationBarsPadding().imePadding(),
            ) {
                content(dragHeader, filled)
            }
        }
    }
}
