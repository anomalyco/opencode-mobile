package ai.opencode.feature.session

import ai.opencode.core.ui.openCodeTapTarget
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.PressInteraction
import androidx.compose.foundation.layout.Box
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.PointerInputChange
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.input.pointer.changedToUp
import androidx.compose.ui.input.pointer.isOutOfBounds
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds

/**
 * How long a press on the run's Stop may last. A thumb or palm resting on the bottom corner while
 * the phone is held stays down far longer than a tap; its release must do nothing.
 */
object ComposerCallPress {
    /** A press released within this is a tap. Past it the release does nothing, however far the finger drifted. */
    val tapWindow: Duration = 350.milliseconds

    /**
     * Whether a press that began at [began] and was released at [released] (uptime millis) was
     * a tap. A release with no touch-down seen (assistive activation) counts as one.
     */
    fun isTap(began: Long?, released: Long): Boolean {
        if (began == null) return true
        return released - began < tapWindow.inWholeMilliseconds
    }
}

/**
 * The run's Stop. Only a tap stops the run: a press held past [ComposerCallPress.tapWindow] (a
 * resting thumb, drifting or not) or slid off the button does nothing on release. TalkBack's
 * activation always stops.
 */
@Composable
fun ComposerStopButton(
    onStop: () -> Unit,
    modifier: Modifier = Modifier,
    label: @Composable () -> Unit,
) {
    val currentOnStop by rememberUpdatedState(onStop)
    val interactions = remember { MutableInteractionSource() }
    Box(
        modifier
            .indication(interactions, ripple(bounded = false, radius = 22.dp))
            .pointerInput(Unit) {
                timedPresses(interactions, onTap = { currentOnStop() })
            }
            .semantics {
                role = Role.Button
                onClick { currentOnStop(); true }
            }
            .openCodeTapTarget(accessibility = false),
        contentAlignment = Alignment.Center,
    ) { label() }
}

/**
 * Times each press from touch-down. Movement never resets the timing, so a thumb that drifts while
 * resting is still timed from when it landed. A release on the control within
 * [ComposerCallPress.tapWindow] runs [onTap]; one later, slid off, or taken by a scroll does
 * nothing.
 */
private suspend fun PointerInputScope.timedPresses(
    interactions: MutableInteractionSource,
    onTap: () -> Unit,
) {
    coroutineScope {
        val emitScope = this
        awaitEachGesture {
            val down = awaitFirstDown()
            val began = down.uptimeMillis
            val press = PressInteraction.Press(down.position)
            emitScope.emit(interactions, press)
            var release: PointerInputChange? = null
            while (true) {
                val event = awaitPointerEvent()
                val change = event.changes.firstOrNull { it.id == down.id } ?: break
                if (change.changedToUp()) {
                    if (!change.isConsumed && !change.isOutOfBounds(size, extendedTouchPadding)) release = change
                    break
                }
                // A scroll or another gesture took the touch.
                if (change.isConsumed) break
            }
            val tapped = release
            emitScope.emit(interactions, if (tapped != null) PressInteraction.Release(press) else PressInteraction.Cancel(press))
            if (tapped != null && ComposerCallPress.isTap(began, tapped.uptimeMillis)) {
                tapped.consume()
                onTap()
            }
        }
    }
}

private fun CoroutineScope.emit(interactions: MutableInteractionSource, interaction: PressInteraction) {
    launch { interactions.emit(interaction) }
}
