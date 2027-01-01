package ai.opencode.feature.session

import ai.opencode.feature.composer.DraftState
import ai.opencode.core.haptics.Haptic
import ai.opencode.core.sharing.SharedKeys
import ai.opencode.core.sharing.shared
import ai.opencode.core.strings.localized
import ai.opencode.core.store.Effect
import ai.opencode.core.store.Reduced
import ai.opencode.core.store.cancellable
import ai.opencode.core.store.map
import ai.opencode.feature.session.SessionFeature.Action
import ai.opencode.feature.session.SessionFeature.CancelID
import ai.opencode.feature.session.SessionFeature.State
import ai.opencode.feature.composer.DictationContext
import ai.opencode.feature.composer.DictationError
import ai.opencode.feature.composer.DictationFeature
import ai.opencode.feature.composer.DictationHoldRelease
import ai.opencode.feature.composer.extractTranscriptionTurns
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.model.OpenCodeDelivery
import ai.opencode.server.model.OpenCodeOutgoingAttachment
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

// The mic and dictation. `:feature:composer`'s `DictationFeature` owns the recording's state; this
// file is the session's glue.

/** The mic and dictation. Null: the action passes on. */
internal fun SessionFeature.reduceDictation(state: State, action: Action): Reduced<State, Action>? {
    if (action == Action.SceneEnteredBackground) return sceneEnteredBackground(state)
    if (action is Action.DeferredSendReady) return sendComposer(action.delivery, isDeferred = true, voice = action.voice, state = state)
    val dictationAction = (action as? Action.Dictation)?.action ?: return null
    return when (dictationAction) {
        DictationFeature.Action.MicTapped -> {
            if (state.isDictating) {
                haptics.play(Haptic.tap)
                finishDictation(state, send = null)
            } else if (state.isFinishingDictation || state.callOwnsAudio) {
                // A tap while the engine is still finalizing is almost always a double-tap on stop;
                // restarting would race the pending teardown. A call owns the audio session while it lasts.
                Reduced(state)
            } else {
                haptics.play(Haptic.tap)
                startDictation(state)
            }
        }

        DictationFeature.Action.MicPressBegan -> micPressBegan(state)

        DictationFeature.Action.MicPressReleased -> micPressReleased(state)

        DictationFeature.Action.MicPressCancelled -> {
            if (state.dictationHold == null || !(state.isDictating || state.isFinishingDictation)) {
                Reduced(state)
            } else {
                haptics.play(Haptic.cancel)
                // The draft was never touched, so stopping is the whole cancel.
                stopDictation(state.withDictationHold(null))
            }
        }

        is DictationFeature.Action.MicPressArmed,
        DictationFeature.Action.MicPressInterrupted,
        DictationFeature.Action.MicPressLocked,
        DictationFeature.Action.InsertTapped,
        DictationFeature.Action.StopRequested,
        DictationFeature.Action.ErrorDismissed,
        DictationFeature.Action.SendTapped,
        DictationFeature.Action.QueueTapped,
        DictationFeature.Action.Ready,
        -> Reduced(state)

        is DictationFeature.Action.Updated -> {
            if (dictationAction.recording != state.dictationRecording || !state.hasLiveDictation) {
                Reduced(state)
            } else {
                var next = state.showDictation(dictationAction.transcript)
                // A held mic's words stay in its bar until it stops, so a cancel leaves the answer
                // exactly as it was.
                if (next.dictationHold == null) next = next.applyBarEdit()
                Reduced(next)
            }
        }

        is DictationFeature.Action.Stopped ->
            if (dictationAction.recording != state.dictationRecording) {
                sendingDictationStopped(dictationAction, state)
            } else {
                dictationStopped(dictationAction, state)
            }

        DictationFeature.Action.RetryTapped -> retryDictation(state)
        is DictationFeature.Action.RetryFinished -> retryDictationFinished(dictationAction, state)
    }
}

private fun SessionFeature.micPressBegan(state: State): Reduced<State, Action> {
    // A call owns the audio session while it lasts.
    if (state.isDictating || state.callOwnsAudio) return Reduced(state)
    var next = state
    val phase = next.dictationPhase
    if (phase is DictationFeature.Phase.Finishing) {
        // Let go to send and pressed again before its last words landed: that message finalizes
        // and goes out on its own, with its draft, and this press records the next one into an
        // empty composer.
        val send = phase.send
        val hold = next.dictationHold
        if (send == null || hold == null || next.sendingDictation != null || next.isAnsweringRequest ||
            next.pendingFiles.any { it.isUploading }
        ) {
            return Reduced(next)
        }
        val draft = next.draftState.copy(text = hold.text)
        next = next.withSendingDictation(
            DictationFeature.Sending(
                recording = next.dictationRecording,
                draft = draft,
                delivery = send,
                base = next.dictationBase,
                sessionID = next.session?.id,
            ),
        )
        next = next.withDictationRecording(next.dictationRecording + 1).withDraftState(DraftState())
    }
    haptics.play(Haptic.tap)
    val start = startDictation(next)
    return Reduced(start.state.withDictationHold(DictationFeature.Hold(text = start.state.draft)), start.effect)
}

private fun SessionFeature.micPressReleased(state: State): Reduced<State, Action> {
    val hold = state.dictationHold
    if (hold == null || hold.isLocked) return Reduced(state)
    if (!state.isSceneActive) {
        // The app is leaving (or the notification shade came down) and the system ended the touch:
        // that's not letting go to send. Recording carries on hands-free, and the bar waits for
        // Send when the user is back.
        return Reduced(state.withDictationHold(hold.copy(isLocked = true, armed = null)))
    }
    when (hold.armed) {
        DictationFeature.Hold.Arm.Lock -> {
            // Stays armed: the bar knows it was slid open, not tapped.
            haptics.play(Haptic.selection)
            return Reduced(state.withDictationHold(hold.copy(isLocked = true)))
        }
        DictationFeature.Hold.Arm.Cancel -> return Reduced(state, Effect.send(Action.micPressCancelled))
        null -> Unit
    }
    if (state.isPreparingDictation) {
        // Let go before the mic was ready: the permission prompt took the touch, or setup was slow.
        // Stopping now would abort setup, so recording goes on hands-free, as after a tap.
        return Reduced(state.withDictationHold(hold.copy(isLocked = true)))
    }
    if (state.dictationPhase != DictationFeature.Phase.Recording) return Reduced(state)
    haptics.play(Haptic.tap)
    return finishDictation(state, send = OpenCodeDelivery.Steer)
}

private fun SessionFeature.sceneEnteredBackground(state: State): Reduced<State, Action> {
    var next = state
    if (next.hasRenderedFirstContentFrame) next = next.noteLeaving()
    // Stop's request carries on under a background task: people tap Stop and lock the phone. Reads
    // stop here and run again on the return.
    next = next.copy(isBackgrounded = true)
    val quiet = quietServerPolling(next)
    next = quiet.state
    val stopsReads = Effect.merge(
        Effect.cancel(
            listOf(
                CancelID.InterruptSettle(next.runWorkGeneration),
                CancelID.RunEndCheck(next.runWorkGeneration),
            ),
        ),
        quiet.effect,
    )
    // (Send Now's wake read comes back with the return's run-state read.) Background audio keeps
    // the mic and the speech model running, so leaving changes nothing: the words keep collecting
    // and the bar is as it was on return. Only a send can't happen from here: if one was still
    // waiting on its last words, they land in the draft.
    next = next.updateDictation { it.enterBackground() }
    return Reduced(next, Effect.merge(stopsReads, syncAndFlushPersistedComposer(next)))
}

/** A recording let go to send while a newer one records: its last words landed. */
private fun SessionFeature.sendingDictationStopped(action: DictationFeature.Action.Stopped, state: State): Reduced<State, Action> {
    val (errorMessage, recording, audio) = action
    val sending = state.sendingDictation
    if (sending == null || sending.recording != recording) return Reduced(state)
    var next = state.withSendingDictation(null)
    if (next.isVoiceAvailable) next = next.withDictationEndedAt(date.now())
    if (errorMessage != null) {
        haptics.play(Haptic.error)
        val retryFile = action.retryFile
        if (!next.isDictating && !next.isFinishingDictation || next.dictationError == null) {
            if (retryFile != null) {
                val failed = DictationFeature.FailedRecording(
                    audioFile = retryFile,
                    delivery = sending.delivery,
                    base = sending.base,
                    sessionID = sending.sessionID,
                    isAnsweringRequest = false,
                    directory = next.effectiveDirectory,
                    draft = sending.draft.text,
                )
                val displaced = next.dictation.retry?.audioFile?.takeIf { it != retryFile }
                val updated = next.withDictationError(errorMessage).withDictationRetry(failed)
                val cleanup: Effect<Action> = if (displaced != null) deleteRetryAudioEffect(displaced) else Effect.none()
                return Reduced(updated, cleanup)
            }
            val displaced = next.dictation.retry?.audioFile
            val updated = next.withDictationError(errorMessage).withDictationRetry(null)
            val cleanup: Effect<Action> = if (displaced != null) deleteRetryAudioEffect(displaced) else Effect.none()
            return Reduced(updated, cleanup)
        }
        val cleanup: Effect<Action> = if (retryFile != null) deleteRetryAudioEffect(retryFile) else Effect.none()
        return Reduced(next, cleanup)
    }
    // Sent only into the session it was sent in, while the user is here to see it; otherwise its
    // words wait as a draft in that session. A request holding the composer can't take a message:
    // it waits as one.
    if (sending.sessionID != next.session?.id || !next.isSceneActive || sending.keepsAsDraft || next.isAnsweringRequest) {
        return keepUnsent(sending, next)
    }
    // Sent through the composer's own path, with the newer recording's composer set aside and left running.
    val composer = next.draftState
    val sent = sendComposer(
        sending.delivery, isDeferred = true, keepsDictation = true, state = next.withDraftState(sending.draft),
        voice = voiceAttachment(audio, sending.base, sending.draft.text),
    )
    return Reduced(sent.state.withDraftState(composer), sent.effect)
}

/** The live recording ended: its words land, and a send waiting on them goes. */
private fun SessionFeature.dictationStopped(action: DictationFeature.Action.Stopped, state: State): Reduced<State, Action> {
    val errorMessage = action.errorMessage
    if (!(state.isDictating || state.isFinishingDictation)) {
        val lateRetry = action.retryFile
        return if (lateRetry != null) Reduced(state, deleteRetryAudioEffect(lateRetry)) else Reduced(state)
    }
    val phase = state.dictationPhase
    val delivery = (phase as? DictationFeature.Phase.Finishing)?.send
    val oldRetry = state.dictation.retry?.audioFile
    val retryFile = action.retryFile
    var next = state.withDictationError(errorMessage)
    if (errorMessage != null) haptics.play(Haptic.error)
    // A held mic's words reach the draft only now: sent on success, kept for editing if the engine failed.
    val hold = next.dictationHold
    val failedDraft = hold?.text ?: next.draft
    val failedBase = next.dictationBase
    val newRetry = if (errorMessage != null && retryFile != null) {
        DictationFeature.FailedRecording(
            audioFile = retryFile,
            delivery = delivery,
            base = failedBase,
            sessionID = next.session?.id,
            isAnsweringRequest = next.isAnsweringRequest,
            directory = next.effectiveDirectory,
            draft = failedDraft,
        )
    } else {
        null
    }
    if (hold != null) next = next.withDictationHold(null).withDraft(hold.text)
    next = next.applyBarEdit()
    val stop = stopDictation(next)
    next = stop.state.withDictationRetry(newRetry)
    val displaced = oldRetry?.takeIf { it != newRetry?.audioFile }
    val baseEffect = Effect.merge(stop.effect, if (displaced != null) deleteRetryAudioEffect(displaced) else Effect.none())
    // Never sent from the background: the words wait in the draft.
    if (delivery == null || errorMessage != null || !next.isSceneActive) return Reduced(next, baseEffect)
    // Bound to the request it answered: if that one's gone by then, nothing is sent (never a
    // message draft that came back meanwhile).
    val requestID = next.dockRequestID
    if (next.isAnsweringRequest && requestID != null) {
        return Reduced(next, Effect.merge(baseEffect, Effect.send(Action.requestBarSent(requestID))))
    }
    val voice = voiceAttachment(action.audio, next.dictationBase, next.draft)
    if (!next.hasPromptContent && voice == null) return Reduced(next, baseEffect)
    next = next.withDictationSendPending(true)
    return Reduced(next, Effect.merge(baseEffect, Effect.send(Action.DeferredSendReady(delivery, voice))))
}

private fun SessionFeature.deleteRetryAudioEffect(path: String): Effect<Action> = Effect.run<Action> {
    withContext(Dispatchers.IO) { dictation.deleteRetry(path) }
}

private fun SessionFeature.retryDictation(state: State): Reduced<State, Action> {
    val failed = state.dictation.retry ?: return Reduced(state)
    if (state.dictation.isRetrying || state.isDictating || state.isFinishingDictation) return Reduced(state)
    val next = state.updateDictation { it.copy(isRetrying = true) }
    val sameSession = state.session?.id == failed.sessionID
    val context = DictationContext(
        useServer = true,
        server = state.server,
        directory = failed.directory ?: state.effectiveDirectory,
        draft = if (sameSession) state.draft else failed.draft,
        turns = if (sameSession) extractTranscriptionTurns(state.items) else emptyList(),
    )
    val effect = Effect.run<Action>(
        onError = { error, send ->
            val message = (error as? DictationError)?.errorDescription
                ?: error.message?.takeIf { it.isNotBlank() }
                ?: localized(ai.opencode.feature.composer.R.string.composer_dictation_server_failed)
            val canRetry = error !is DictationError.ServerUnsupported && !(error is OpenCodeClientError && error.isUnsupported)
            send(Action.Dictation(DictationFeature.Action.RetryFinished(null, message, canRetry = canRetry)))
        },
    ) { send ->
        val text = dictation.retry(failed.audioFile, context)
        send(Action.Dictation(DictationFeature.Action.RetryFinished(text, null)))
    }.cancellable(DictationFeature.RetryCancelID, cancelInFlight = true)
    return Reduced(next, effect)
}

private fun SessionFeature.retryDictationFinished(action: DictationFeature.Action.RetryFinished, state: State): Reduced<State, Action> {
    val failed = state.dictation.retry ?: return Reduced(state.updateDictation { it.copy(isRetrying = false) })
    val errorMessage = action.errorMessage
    if (errorMessage != null) {
        haptics.play(Haptic.error)
        if (!action.canRetry) {
            return Reduced(
                state.updateDictation { it.copy(retry = null, isRetrying = false, error = errorMessage) },
                deleteRetryAudioEffect(failed.audioFile),
            )
        }
        return Reduced(state.updateDictation { it.copy(isRetrying = false, error = errorMessage) })
    }
    val text = action.text?.trim()
    if (text == null) return Reduced(state.updateDictation { it.copy(isRetrying = false) })
    val delete = deleteRetryAudioEffect(failed.audioFile)
    var next = state.updateDictation { it.copy(retry = null, isRetrying = false, error = null) }
    if (text.isEmpty()) return Reduced(next, delete)

    if (next.session?.id == failed.sessionID && next.draft == failed.draft) {
        next = next.withDraft(failed.base + text).applyBarEdit()
        val requestID = next.dockRequestID
        if (failed.isAnsweringRequest && next.isAnsweringRequest && requestID != null && next.isSceneActive && failed.delivery != null) {
            return Reduced(next, Effect.merge(delete, Effect.send(Action.requestBarSent(requestID))))
        }
        val delivery = failed.delivery
        if (!failed.isAnsweringRequest && !next.isAnsweringRequest && next.isSceneActive && delivery != null && next.hasPromptContent) {
            next = next.withDictationSendPending(true)
            return Reduced(next, Effect.merge(delete, Effect.send(Action.DeferredSendReady(delivery, null))))
        }
        return Reduced(next, delete)
    }

    val base = DictationFeature.State.base(after = next.draft)
    next = next.withDraft(base + text).applyBarEdit()
    return Reduced(next, delete)
}

private fun voiceAttachment(audio: ByteArray?, base: String, draft: String): OpenCodeOutgoingAttachment? {
    if (audio == null) return null
    val suffix = if (draft.startsWith(base)) draft.removePrefix(base).trim() else ""
    return OpenCodeOutgoingAttachment(data = audio, mime = "audio/wav", name = "voice.wav", voiceTranscript = suffix)
}

private fun SessionFeature.startDictation(state: State): Reduced<State, Action> {
    val capture = state.sendVoiceAsAudio.value && !state.isAnsweringRequest && state.currentModelReads("audio")
    val context = if (shared(SharedKeys.remoteDictation).value) {
        DictationContext(
            useServer = true,
            server = state.server,
            directory = state.effectiveDirectory,
            draft = state.draft,
            turns = extractTranscriptionTurns(state.items),
        )
    } else {
        null
    }
    val started = DictationFeature.start(state.dictation, draft = state.draft, dictation = dictation, capturesAudio = capture, context = context)
    return Reduced(state.copy(dictation = started.state), started.effect.map(Action::Dictation))
}

/**
 * Discards dictation. Tears down the mic at once, drops audio not yet transcribed, and cancels the
 * transcript stream so nothing else lands in the draft. For cancels, sends and manual edits, where
 * a late result would clobber what the user committed to. Safe to call unconditionally: a no-op
 * unless dictation is active.
 */
internal fun SessionFeature.stopDictation(state: State): Reduced<State, Action> {
    val endedAt = if (state.dictationPhase != DictationFeature.Phase.Idle && state.isVoiceAvailable) date.now() else null
    val stopped = DictationFeature.stop(state.dictation, endedAt = endedAt, dictation = dictation)
    return Reduced(state.copy(dictation = stopped.state), stopped.effect.map(Action::Dictation))
}

/**
 * Something else takes the mic (a call). Stops at once, keeping the words heard so far in the
 * draft, as an interruption does. Finishes once the recording is discarded and dictation has let go
 * of the audio session.
 */
internal fun SessionFeature.yieldDictation(state: State): Reduced<State, Action> {
    val hold = state.dictationHold
    val kept = if (hold != null) state.withDraft(hold.text) else state
    val stop = stopDictation(kept)
    return Reduced(stop.state, Effect.concatenate(stop.effect, releaseDictationHold(DictationHoldRelease.Call)))
}

/**
 * Ends a dictation audio session still held ready after a recording, if [reason] applies to it; a
 * recording still running or finalizing isn't held after it.
 */
internal fun SessionFeature.releaseDictationHold(reason: DictationHoldRelease): Effect<Action> {
    val dictation = dictation
    return Effect.run { dictation.releaseHold(reason) }
}

/**
 * Finishes dictation intentionally (mic tap). Stops capture but keeps the transcript stream alive
 * so the engine's finalized text — often the only accurate result — still lands in the draft before
 * the stream ends.
 */
private fun SessionFeature.finishDictation(state: State, send: OpenCodeDelivery?): Reduced<State, Action> {
    val finished = DictationFeature.finish(state.dictation, send = send, dictation = dictation)
    return Reduced(state.copy(dictation = finished.state), finished.effect.map(Action::Dictation))
}
