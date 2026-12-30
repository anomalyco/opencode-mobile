package ai.opencode.feature.session

import ai.opencode.core.dependencies.dependency
import ai.opencode.core.motion.Motion
import ai.opencode.core.motion.MotionPhase
import ai.opencode.core.motion.rememberReduceMotion
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.openCodeTapTarget
import ai.opencode.feature.composer.DictationClient
import ai.opencode.feature.composer.DictationDrag
import ai.opencode.feature.composer.DictationEnd
import ai.opencode.feature.composer.DictationFeature
import ai.opencode.feature.composer.DictationInput
import ai.opencode.feature.composer.DictationPermissionClient
import ai.opencode.feature.composer.MicPressCallbacks
import ai.opencode.feature.composer.R as ComposerR
import ai.opencode.feature.composer.micPressGesture
import ai.opencode.feature.system.share.ShareDictationClient
import ai.opencode.feature.system.share.ShareDictationController
import ai.opencode.feature.system.share.ShareDictationViews
import ai.opencode.server.model.OpenCodeDelivery
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** The composer's dictation engine, for the share sheet. */
fun composerShareDictationClient(): ShareDictationClient {
    val dictation by lazy { dependency(DictationClient) }
    return ShareDictationClient(
        begin = { dictation.begin(DictationInput()) },
        start = { dictation.start(it) },
        stop = { press ->
            dictation.ends(press, DictationEnd.Insert)
            dictation.stop(press)
        },
        cancel = { press ->
            dictation.ends(press, DictationEnd.Cancel)
            dictation.cancel(press)
        },
        registerPermission = { dependency(DictationPermissionClient).register(it) },
    )
}

/**
 * The share sheet's mic and recording bar: the composer's hold-to-talk mic, scope bar and hold
 * circle, with a × of its own for cancel where the composer's + turns into one.
 */
object ShareDictationDock : ShareDictationViews {
    @Composable
    override fun Dock(
        controller: ShareDictationController,
        isEnabled: Boolean,
        modifier: Modifier,
        row: @Composable (mic: @Composable () -> Unit) -> Unit,
    ) {
        val state by controller.state.collectAsStateWithLifecycle()
        val reducedMotion = rememberReduceMotion()
        val density = LocalDensity.current
        val scope = rememberCoroutineScope()
        var drag by remember { mutableStateOf(DictationDrag()) }
        var visuals by remember { mutableStateOf(DictationHoldVisuals()) }
        var guides by remember { mutableStateOf<Job?>(null) }
        var micFrame by remember { mutableStateOf(Rect.Zero) }
        var barFrame by remember { mutableStateOf(Rect.Zero) }
        // The last hold stays drawn while the bar fades out.
        var shownHold by remember { mutableStateOf<DictationFeature.Hold.Pose?>(null) }
        val hold = state.hold?.let { DictationFeature.Hold.Pose(it.isLocked, it.armed?.composerArm) }
        if (hold != null && hold != shownHold) shownHold = hold
        val recording = hold != null
        val phase = when (val current = state.phase) {
            ShareDictationController.Phase.Idle -> DictationFeature.Phase.Idle
            ShareDictationController.Phase.Starting -> DictationFeature.Phase.Preparing
            ShareDictationController.Phase.Recording -> DictationFeature.Phase.Recording
            is ShareDictationController.Phase.Finishing -> DictationFeature.Phase.Finishing(if (current.send) OpenCodeDelivery.Steer else null)
        }
        fun pose(hold: DictationFeature.Hold.Pose) = DictationBarPose(hold, phase, drag, reducedMotion, visuals)

        fun begin() {
            if (state.hold == null) visuals = visuals.begin()
            controller.pressBegan()
            // A hold grows the circle and offers the lock target about 0.1 s in; a quick tap
            // locks before then and never shows them.
            guides?.cancel()
            guides = scope.launch {
                delay(90)
                val current = controller.current.hold ?: return@launch
                if (current.isLocked || controller.current.phase is ShareDictationController.Phase.Finishing) return@launch
                visuals = visuals.copy(showsGuides = true)
            }
        }

        val mic: @Composable () -> Unit = {
            val label = stringResource(R.string.session_dictate_message_description)
            val hint = stringResource(R.string.session_dictate_message_hint)
            val callbacks = MicPressCallbacks(
                onBegan = { begin() },
                onDrag = { drag = it },
                onArmed = { controller.pressArmed(it?.shareArm) },
                onReleased = { controller.pressReleased() },
                onLocked = { controller.pressLocked() },
                onInterrupted = { controller.pressLocked(isTapped = false) },
            )
            Box(
                Modifier
                    .size(48.dp)
                    .micPressGesture(isEnabled = isEnabled && state.hold?.isLocked != true, callbacks = callbacks)
                    .onGloballyPositioned { micFrame = it.boundsInRoot() }
                    .openCodeTapTarget(accessibility = false)
                    .semantics(mergeDescendants = true) {
                        role = Role.Button
                        contentDescription = label
                        onClick(label = hint) {
                            if (controller.current.isDictating) {
                                controller.stop()
                            } else {
                                begin()
                                controller.pressLocked()
                            }
                            true
                        }
                    },
                contentAlignment = Alignment.Center,
            ) {
                OpenCodeIcon(
                    SFSymbol.Mic,
                    contentDescription = null,
                    size = 22.dp,
                    tint = if (isEnabled) OpenCodeTheme.colors.secondaryText else OpenCodeTheme.colors.tertiaryText,
                )
            }
        }

        Column(modifier) {
            val error = state.errorMessage
            if (error != null && !recording) {
                Row(
                    Modifier.fillMaxWidth().padding(horizontal = 4.dp, vertical = 6.dp),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    OpenCodeIcon(SFSymbol.MicSlash, contentDescription = null, size = 14.dp, tint = OpenCodeTheme.colors.secondaryText)
                    Text(error, style = OpenCodeTextStyles.footnote, color = OpenCodeTheme.colors.secondaryText)
                }
            }
            Box(Modifier.fillMaxWidth()) {
                // The row folds away under the bar; the held mic stays mounted, it owns the finger.
                val rowAlpha by animateFloatAsState(
                    if (recording) 0f else 1f,
                    Motion.microIn.animation(if (recording) MotionPhase.Exit else MotionPhase.Enter, reducedMotion),
                    label = "shareDictationRow",
                )
                Box(Modifier.alpha(rowAlpha)) { row(mic) }
                val shown = shownHold
                if (shown != null) {
                    DictationBarPresence(
                        isLeaving = !recording,
                        modifier = Modifier.matchParentSize(),
                        onLeft = {
                            if (controller.current.hold == null) {
                                shownHold = null
                                drag = DictationDrag()
                                visuals = visuals.end()
                            }
                        },
                    ) {
                        Box(Modifier.matchParentSize()) {
                            var barOrigin by remember { mutableStateOf(Offset.Zero) }
                            val micCenter = if (micFrame == Rect.Zero || barFrame == Rect.Zero) {
                                null
                            } else {
                                Offset((micFrame.center.x - barOrigin.x) / density.density, (micFrame.center.y - barOrigin.y) / density.density)
                            }
                            DictationScopeBar(
                                pose = pose(shown),
                                isRunning = false,
                                micCenter = micCenter,
                                onStop = { controller.stop() },
                                onSend = { controller.send() },
                                modifier = Modifier
                                    .align(Alignment.BottomCenter)
                                    .fillMaxWidth()
                                    .padding(bottom = 2.dp)
                                    .onGloballyPositioned {
                                        barFrame = it.boundsInRoot()
                                        barOrigin = barFrame.topLeft
                                    },
                            )
                            // The composer's + turns into this ×; the sheet has no +, so it has its own.
                            Box(
                                Modifier
                                    .align(Alignment.BottomStart)
                                    .padding(bottom = 2.dp)
                                    .size(48.dp)
                                    .clickable(role = Role.Button) { controller.cancel() },
                                contentAlignment = Alignment.Center,
                            ) {
                                OpenCodeIcon(
                                    SFSymbol.Xmark,
                                    contentDescription = stringResource(ComposerR.string.composer_plus_cancel_dictation_description),
                                    size = 18.dp,
                                    tint = OpenCodeTheme.colors.secondaryText,
                                )
                            }
                            DictationHoldLayer(
                                pose = pose(shown),
                                micFrame = micFrame,
                                barFrame = barFrame,
                                modifier = Modifier.matchParentSize(),
                            )
                        }
                    }
                }
            }
        }
    }
}

private val ShareDictationController.Arm.composerArm: DictationFeature.Hold.Arm
    get() = when (this) {
        ShareDictationController.Arm.Lock -> DictationFeature.Hold.Arm.Lock
        ShareDictationController.Arm.Cancel -> DictationFeature.Hold.Arm.Cancel
    }

private val DictationFeature.Hold.Arm.shareArm: ShareDictationController.Arm
    get() = when (this) {
        DictationFeature.Hold.Arm.Lock -> ShareDictationController.Arm.Lock
        DictationFeature.Hold.Arm.Cancel -> ShareDictationController.Arm.Cancel
    }