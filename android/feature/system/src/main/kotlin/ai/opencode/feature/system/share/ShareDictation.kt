package ai.opencode.feature.system.share

import ai.opencode.core.dependencies.DependencyKey
import ai.opencode.core.haptics.Haptic
import ai.opencode.core.haptics.HapticsClient
import ai.opencode.core.strings.localized
import ai.opencode.feature.system.R
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.channels.consumeEach
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * The speech engine the share sheet dictates with: the composer's own, installed by the app
 * (`:feature:system` can't see `:feature:composer`). Same press tokens as `DictationClient`.
 */
class ShareDictationClient(
    /** A new press: the mic starts at once. Returns its token. */
    val begin: () -> Int = { 0 },
    /** Adopts the press's recording; each element is the whole transcript so far. */
    val start: suspend (press: Int) -> ReceiveChannel<String> = { Channel<String>().also { it.close() } },
    /** Finalizes: the last transcript arrives, then the channel closes. */
    val stop: suspend (press: Int) -> Unit = {},
    /** Discards the press and what it heard. */
    val cancel: suspend (press: Int) -> Unit = {},
    /** How the sheet asks for the microphone while it's in front; returns the removal. */
    val registerPermission: (suspend () -> Boolean) -> (() -> Unit) = { {} },
) {
    companion object Key : DependencyKey<ShareDictationClient> {
        override val liveValue = ShareDictationClient()
        override val testValue = ShareDictationClient()
    }
}

/**
 * The composer's mic and recording bar, drawn around the sheet's message row. Installed by the
 * app; null where nothing installed it.
 */
interface ShareDictationViews {
    /** Draws [row], handing it the mic to place; the bar covers the row while recording. */
    @Composable
    fun Dock(
        controller: ShareDictationController,
        isEnabled: Boolean,
        modifier: Modifier,
        row: @Composable (mic: @Composable () -> Unit) -> Unit,
    )

    companion object Key : DependencyKey<ShareDictationViews?> {
        override val liveValue: ShareDictationViews? = null
        override val testValue: ShareDictationViews? = null
    }
}

/** Dictated words after the draft: one space between, none before closing punctuation. */
object ShareDictationText {
    private const val CLOSING_PUNCTUATION = ".,!?;:)]}…。、，！？；："

    fun combined(draft: String, words: String): String {
        val trimmed = words.trim()
        if (trimmed.isEmpty()) return draft
        if (draft.isEmpty() || draft.last().isWhitespace()) return draft + trimmed
        if (trimmed.first() in CLOSING_PUNCTUATION) return draft + trimmed
        return "$draft $trimmed"
    }
}

/**
 * Share sheet dictation, as the composer's mic works: touch and hold to record, let go to send,
 * slide up to lock or left to cancel, tap to dictate hands-free. The words stay out of the draft
 * until the recording ends; then [onLanded] gets them, with whether to send.
 */
class ShareDictationController(
    private val scope: CoroutineScope,
    private val client: ShareDictationClient,
    private val haptics: HapticsClient,
) {
    sealed interface Phase {
        data object Idle : Phase
        /** The mic is on but the speech model is still setting up. */
        data object Starting : Phase
        data object Recording : Phase
        data class Finishing(val send: Boolean) : Phase
    }

    enum class Arm { Lock, Cancel }

    /** The press behind the recording: held, or locked hands-free. */
    data class Hold(
        val isLocked: Boolean = false,
        /** What sliding has armed while held. Locked by sliding keeps [Arm.Lock]; a tap leaves it null. */
        val armed: Arm? = null,
    )

    data class State(
        val phase: Phase = Phase.Idle,
        /** Set from the press until the recording ends: the bar shows while it is. */
        val hold: Hold? = null,
        val errorMessage: String? = null,
    ) {
        val isActive: Boolean get() = phase != Phase.Idle
        val isDictating: Boolean get() = phase == Phase.Starting || phase == Phase.Recording
    }

    private val mutableState = MutableStateFlow(State())
    val state: StateFlow<State> = mutableState.asStateFlow()
    val current: State get() = mutableState.value

    /** The recording ended: its words (maybe empty) and whether to send. Set by the sheet. */
    var onLanded: (words: String, send: Boolean) -> Unit = { _, _ -> }

    /**
     * The sheet is in front. Away from it, letting go never sends, and a send waiting on its last
     * words leaves them in the draft.
     */
    var isHostActive: Boolean = true
        set(value) {
            field = value
            if (!value && current.phase == Phase.Finishing(send = true)) {
                mutableState.update { it.copy(phase = Phase.Finishing(send = false)) }
            }
        }

    private var job: Job? = null
    private var press: Int? = null
    private var generation = 0

    /** The words heard so far: never in the draft until the recording ends. */
    private var transcript = ""

    // The mic's press

    /** The finger landed on the mic: recording starts at once, held. */
    fun pressBegan() {
        if (current.isActive) return
        haptics.play(Haptic.tap)
        start()
        mutableState.update { it.copy(hold = Hold()) }
    }

    /** Sliding armed lock or cancel, or left both. */
    fun pressArmed(arm: Arm?) {
        val hold = current.hold ?: return
        if (hold.isLocked || hold.armed == arm || !current.isDictating) return
        mutableState.update { it.copy(hold = hold.copy(armed = arm)) }
        haptics.play(if (arm == null) Haptic.selection else Haptic.threshold)
    }

    /** Let go: commits what's armed; with nothing armed, finishes and sends. */
    fun pressReleased() {
        val hold = current.hold ?: return
        if (hold.isLocked) return
        if (!isHostActive) {
            // The sheet went behind something and the touch ended: not a choice to send.
            mutableState.update { it.copy(hold = Hold(isLocked = true)) }
            return
        }
        when (hold.armed) {
            Arm.Lock -> {
                // Stays armed: the bar knows it was slid open, not tapped.
                mutableState.update { it.copy(hold = hold.copy(isLocked = true)) }
                haptics.play(Haptic.selection)
                return
            }
            Arm.Cancel -> {
                cancel()
                return
            }
            null -> {}
        }
        if (current.phase == Phase.Starting) {
            // Let go before the mic was ready (the permission prompt took the touch, or setup was
            // slow): recording goes on hands-free.
            mutableState.update { it.copy(hold = hold.copy(isLocked = true)) }
            return
        }
        if (current.phase != Phase.Recording) return
        haptics.play(Haptic.tap)
        finish(send = true)
    }

    /** A quick tap ([isTapped]), or the system taking the touch: recording carries on hands-free. */
    fun pressLocked(isTapped: Boolean = true) {
        val hold = current.hold ?: return
        if (hold.isLocked || !current.isDictating) return
        mutableState.update { it.copy(hold = Hold(isLocked = true)) }
        if (isTapped) haptics.play(Haptic.selection)
    }

    // The bar

    /** Stop: finalizes the words into the draft. */
    fun stop() {
        if (!current.isDictating) return
        haptics.play(Haptic.tap)
        finish(send = false)
    }

    /** Send: finalizes the words into the draft, then sends (only while the sheet is in front). */
    fun send() {
        if (current.phase == Phase.Finishing(send = false)) {
            // Send after Stop, while the last words are still landing.
            haptics.play(Haptic.tap)
            mutableState.update { it.copy(phase = Phase.Finishing(send = isHostActive)) }
            return
        }
        if (!current.isDictating) return
        haptics.play(Haptic.tap)
        finish(send = isHostActive)
    }

    /** Cancel: the words go; the draft was never touched. */
    fun cancel() {
        if (!current.isActive) return
        haptics.play(Haptic.cancel)
        discard()
    }

    /** The sheet closing: stops at once, silently, keeping nothing. */
    fun teardown() = discard()

    // Recording

    private fun start() {
        val press = client.begin()
        generation += 1
        val id = generation
        this.press = press
        transcript = ""
        mutableState.update { it.copy(phase = Phase.Starting, errorMessage = null) }
        job = scope.launch {
            try {
                val transcripts = client.start(press)
                if (generation != id || !current.isActive) return@launch
                if (current.phase == Phase.Starting) mutableState.update { it.copy(phase = Phase.Recording) }
                transcripts.consumeEach { words ->
                    if (generation != id || !current.isActive) return@launch
                    transcript = words
                }
                if (generation != id || !current.isActive) return@launch
                land(send = current.phase == Phase.Finishing(send = true))
            } catch (cancellation: CancellationException) {
                if (isActive && generation == id && current.isActive) land(send = false)
                throw cancellation
            } catch (error: Exception) {
                if (generation != id || !current.isActive) return@launch
                // Words heard before a failure still land, for editing; never sent.
                land(send = false)
                mutableState.update { it.copy(errorMessage = error.message ?: localized(R.string.system_share_dictation_failed)) }
                haptics.play(Haptic.error)
            }
        }
    }

    private fun finish(send: Boolean) {
        val press = press ?: return
        mutableState.update { it.copy(phase = Phase.Finishing(send)) }
        scope.launch { client.stop(press) }
    }

    /** The recording ended: its words land after what was typed, then it sends if asked. */
    private fun land(send: Boolean) {
        val words = transcript
        endSession()
        onLanded(words, send)
    }

    private fun discard() {
        if (!current.isActive && current.hold == null) return
        val press = press
        job?.cancel()
        endSession()
        if (press != null) scope.launch { client.cancel(press) }
    }

    private fun endSession() {
        generation += 1
        press = null
        job = null
        transcript = ""
        mutableState.update { it.copy(phase = Phase.Idle, hold = null) }
    }
}