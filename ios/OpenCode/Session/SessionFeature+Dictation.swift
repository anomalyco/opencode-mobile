import ComposableArchitecture
import Foundation
extension SessionFeature {

  /// The mic and dictation.
  func reduceDictation(_ state: inout State, _ action: Action, _ passes: inout Bool) -> Effect<Action> {
    switch action {
    case .dictation(.micTapped):
      state.cancelPendingCommandSend()
      if state.isDictating {
        haptics.play(.tap)
        return finishDictation(&state, send: nil)
      }
      // A tap while the engine is still finalizing is almost always a
      // double-tap on stop; restarting would race the pending teardown.
      // A call owns the audio session while it lasts.
      guard !state.isFinishingDictation, !state.callOwnsAudio else { return .none }
      haptics.play(.tap)
      return startDictation(&state)

    case .dictation(.micPressBegan):
      state.cancelPendingCommandSend()
      // A call owns the audio session while it lasts.
      guard !state.isDictating, !state.callOwnsAudio else { return .none }
      if case let .finishing(send) = state.dictationPhase {
        // Let go to send and pressed again before its last words landed:
        // that message finalizes and goes out on its own, with its draft,
        // and this press records the next one into an empty composer.
        guard let send, let hold = state.dictationHold, !hold.isLocked, state.sendingDictation == nil,
              !state.isAnsweringRequest,
              !state.pendingFiles.contains(where: \.isUploading) else { return .none }
        var draft = state.draftState
        draft.text = hold.text
        state.sendingDictation = .init(
          recording: state.dictationRecording, draft: draft, delivery: send, base: state.dictationBase, sessionID: state.session?.id
        )
        state.dictationRecording += 1
        state.draftState = .init()
      }
      haptics.play(.tap)
      let start = startDictation(&state)
      state.dictationHold = State.DictationHold(text: state.draft)
      return start

    case .dictation(.micPressReleased):
      state.cancelPendingCommandSend()
      guard let hold = state.dictationHold, !hold.isLocked else { return .none }
      guard state.isSceneActive else {
        // The app is leaving (or Control Center came down) and UIKit ended
        // the touch: that's not letting go to send. Setup (the permission
        // prompt), a slide-up lock, or a recording with words carries on
        // hands-free; an interruption before anything was said discards the
        // accidental press.
        if state.isDictating, DictationHoldTracker.interruption(
          preparing: state.isPreparingDictation,
          heardSpeech: state.dictation.hasHeardSpeech,
          lockArmed: hold.armed == .lock,
          capturedAudio: state.dictation.hasCapturedAudio
        ) == .cancel {
          return cancelHeldDictation(&state)
        }
        state.dictationHold?.isLocked = true
        state.dictationHold?.armed = nil
        return .none
      }
      switch hold.armed {
      case .lock:
        // Stays armed: the bar knows it was slid open, not tapped.
        state.dictationHold?.isLocked = true
        haptics.play(.selection)
        return .none
      case .cancel:
        return .send(.micPressCancelled)
      case nil:
        break
      }
      if state.isPreparingDictation {
        // Let go before the mic was ready: the permission prompt took the
        // touch, or setup was slow. Stopping now would abort setup, so
        // recording goes on hands-free, as after a tap.
        state.dictationHold?.isLocked = true
        return .none
      }
      guard state.dictationPhase == .recording else { return .none }
      haptics.play(.tap)
      return finishDictation(&state, send: .steer)

    case .dictation(.micPressInterrupted):
      guard let hold = state.dictationHold, !hold.isLocked, state.isDictating else { return .none }
      guard DictationHoldTracker.interruption(
        preparing: state.isPreparingDictation,
        heardSpeech: state.dictation.hasHeardSpeech,
        lockArmed: hold.armed == .lock,
        capturedAudio: state.dictation.hasCapturedAudio
      ) == .lock else {
        // The system took a press before anything was said: discard it
        // instead of leaving a silent recording locked on.
        return cancelHeldDictation(&state)
      }
      // The permission prompt, Control Center, a banner, another finger, or
      // the app leaving: none of them is a choice to stop or send, so
      // recording carries on locked and the user picks Stop or Send.
      state.dictationHold?.isLocked = true
      state.dictationHold?.armed = nil
      return .none

    case .dictation(.micPressCancelled):
      state.cancelPendingCommandSend()
      guard state.dictationHold != nil, state.isDictating || state.isFinishingDictation else { return .none }
      return cancelHeldDictation(&state)

    case .dictation(.micPressArmed),
         .dictation(.micPressLocked),
         .dictation(.insertTapped),
         .dictation(.stopRequested),
         .dictation(.sendTapped),
         .dictation(.queueTapped),
         .dictation(.ready):
      state.cancelPendingCommandSend()
      return .none

    case .sceneEnteredBackground:
      if state.hasRenderedFirstContentFrame { state.noteLeaving() }
      // Stop's request carries on under a background task: people tap Stop
      // and lock the phone. Reads stop here and run again on the return.
      state.isBackgrounded = true
      let stopsReads: Effect<Action> = .merge(
        .cancel(id: CancelID.interruptSettle(state.runWorkGeneration)),
        .cancel(id: CancelID.runEndCheck(state.runWorkGeneration)),
        quietServerPolling(&state),
        leaveAfterGlance(&state)
      )
      // (Send Now's wake read comes back with the return's run-state read.)
      // Background audio keeps the mic and the speech model running, so
      // leaving changes nothing: the words keep collecting and the bar is
      // as it was on return. Only a send can't happen from here: if one
      // was still waiting on its last words, they land in the draft.
      state.dictation.enterBackground()
      return .merge(stopsReads, syncAndFlushPersistedComposer(state))

    case .dictation(let .updated(_, recording)) where recording != state.dictationRecording:
      return .none

    case .dictation(let .stopped(errorMessage, recording, audio)) where recording != state.dictationRecording:
      guard let sending = state.sendingDictation, sending.recording == recording else { return .none }
      state.cancelPendingCommandSend()
      state.sendingDictation = nil
      if state.isVoiceAvailable { state.dictationEndedAt = date.now }
      guard errorMessage == nil else {
        haptics.play(.error)
        return sending.draft == .init() ? .none : keepUnsent(sending, in: &state)
      }
      let transcript = sending.draft.text.hasPrefix(sending.base)
        ? String(sending.draft.text.dropFirst(sending.base.count))
        : ""
      let spokeNewWords = !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      // Captured audio is preserved even when it can't ride a send on this
      // model or screen: keeping the bytes is separate from whether they
      // are deliverable here.
      let voice = voiceAttachment(audio, base: sending.base, draft: sending.draft.text, in: state)
      let deliverableVoice = state.deliversVoiceAudio ? voice : nil
      // Sent only into the session it was sent in, while the user is here
      // to see it and the unlocked hold actually captured new words or audio;
      // otherwise its words and audio wait as a draft in that session. A
      // request holding the composer can't take a message: it waits as one.
      guard sending.sessionID == state.session?.id, state.isSceneActive, !sending.keepsAsDraft,
            !state.isAnsweringRequest else {
        return keepUnsent(sending, voice: voice, in: &state)
      }
      guard spokeNewWords || deliverableVoice != nil else {
        return keepUnsent(sending, voice: voice, in: &state)
      }
      // Sent through the composer's own path, with the newer recording's
      // composer set aside and left running. Whatever the decision leaves
      // unconsumed goes back into the live composer without disturbing it.
      let composer = state.draftState
      state.draftState = sending.draft
      let send = sendComposer(delivery: sending.delivery, isDeferred: true, keepsDictation: true, voice: voice, in: &state)
      let leftover = state.draftState
      state.draftState = composer
      if !leftover.text.isEmpty || !leftover.attachments.isEmpty || !leftover.files.isEmpty
        || leftover.location != nil || !leftover.chips.isEmpty || !leftover.quotes.isEmpty {
        // Merging anything into the newer recording locks its hold and
        // disarms an already-released delivery, so no release or last words
        // can auto-send content this press didn't ask to send.
        state.keepAsDraft(leftover)
      }
      return send

    case .dictation(let .updated(transcript, _)):
      guard state.dictation.hasLive else { return .none }
      state.cancelPendingCommandSend()
      if state.dictation.foreign != nil {
        // A private side-question recording carried from another screen
        // keeps its words with its own draft, not this session's composer.
        state.dictation.foreign?.transcript = transcript
        return .none
      }
      state.showDictation(transcript)
      // A held mic's words stay in its bar until it stops, so a cancel
      // leaves the answer exactly as it was.
      if state.dictationHold == nil { state.applyBarEdit() }
      return .none

    case .dictation(let .stopped(errorMessage, _, audio)):
      guard state.isDictating || state.isFinishingDictation else { return .none }
      state.cancelPendingCommandSend()
      state.dictationError = errorMessage
      if errorMessage != nil { haptics.play(.error) }
      if let foreign = state.dictation.foreign {
        // A recording made for another session's private side-question
        // draft returns its words and captured audio there, unsent, rather
        // than landing in this session's ordinary composer.
        let wasFinishing = state.isFinishingDictation
        let stop = errorMessage == nil && wasFinishing
          ? settleDictation(&state)
          : stopDictation(&state)
        // Partial words survive an engine error too; captured audio belongs
        // only to a successful send-intended recording, never to Stop or a
        // failed one.
        var kept = State.DraftState(text: foreign.transcript)
        if errorMessage == nil, foreign.wasSendIntended,
           let voice = voiceAttachment(audio, transcript: foreign.transcript, in: state) {
          kept.attachments.append(voice)
        }
        return .merge(stop, keepDraft(kept, for: foreign.sessionID, continuing: foreign.base, in: &state))
      }
      let delivery: OpenCodeDelivery? = if case let .finishing(send) = state.dictationPhase { send } else { nil }
      // A finishing send disarmed by merged content, a screen change, or
      // leaving the app still keeps its captured audio in the composer, but
      // never auto-sends the draft it merged into. An intentional Stop stays
      // a plain `nil` delivery and discards its audio instead.
      let disarmed = state.isFinishingDictation && delivery == nil && state.dictation.finishingDisarmed
      // A held mic's words reach the draft only now: sent on success, kept
      // for editing if the engine failed.
      let wasUnlockedHold = state.dictationHold?.isLocked == false
      let spokeNewWords = !state.dictation.transcript(in: state.draft).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      if let hold = state.dictationHold {
        state.dictationHold = nil
        state.draft = hold.text
      }
      state.applyBarEdit()
      // A clean finish after Stop/Send already ended the client recording:
      // cancelling it here would discard the last words/audio it delivered.
      // A stream that ends while still preparing/recording was spontaneous
      // and still owns the mic, so its press is cancelled.
      let stop = errorMessage == nil && state.isFinishingDictation
        ? settleDictation(&state)
        : stopDictation(&state)
      let voice = voiceAttachment(audio, base: state.dictationBase, draft: state.draft, in: state)
      let deliverableVoice = state.deliversVoiceAudio ? voice : nil
      if disarmed, errorMessage == nil {
        state.stageVoiceAttachment(voice)
        return stop
      }
      // Never sent from the background, or on an unlocked hold with no new
      // words or deliverable audio. Captured audio is still kept as a draft
      // attachment so a later switch to an audio model can send it.
      guard let delivery, errorMessage == nil, state.isSceneActive else { return stop }
      guard !wasUnlockedHold || spokeNewWords || deliverableVoice != nil else {
        state.stageVoiceAttachment(voice)
        return stop
      }
      // Bound to the request it answered: if that one's gone by then,
      // nothing is sent (never a message draft that came back meanwhile).
      if state.isAnsweringRequest, let id = state.dockRequestID {
        return .merge(stop, .send(.requestBarSent(requestID: id)))
      }
      guard state.hasPromptContent || deliverableVoice != nil else {
        state.stageVoiceAttachment(voice)
        return stop
      }
      state.dictationSendPending = true
      return .merge(stop, .send(.deferredSendReady(delivery, voice: voice)))

    case let .deferredSendReady(delivery, voice, sideQuestion):
      return sendComposer(
        delivery: delivery, isDeferred: true, voice: voice, sideQuestion: sideQuestion, in: &state
      )

    default:
      passes = true
      return .none
    }
  }

  /// The recording's audio attachment for a finished dictation. Captured
  /// bytes are kept regardless of the current model: whether the audio can
  /// ride a send is decided when the composer sends or an unlocked hold
  /// checks for deliverable content, so a model switch while the engine
  /// finalizes preserves the clip instead of dropping it.
  private func voiceAttachment(
    _ audio: Data?,
    base: String,
    draft: String,
    in state: State
  ) -> OpenCodeOutgoingAttachment? {
    guard !state.isAnsweringRequest else { return nil }
    let suffix = draft.hasPrefix(base) ? String(draft.dropFirst(base.count)) : ""
    return voiceAttachment(audio, transcript: suffix, in: state)
  }

  private func voiceAttachment(
    _ audio: Data?,
    transcript: String,
    in state: State
  ) -> OpenCodeOutgoingAttachment? {
    guard let audio, !audio.isEmpty, state.sendVoiceAsAudio else { return nil }
    return OpenCodeOutgoingAttachment(
      data: audio, mime: "audio/wav", name: "voice.wav",
      voiceTranscript: transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    )
  }

  /// Discards the held recording without touching the draft: the draft was
  /// never touched, so stopping is the whole cancel.
  private func cancelHeldDictation(_ state: inout State) -> Effect<Action> {
    state.dictationHold = nil
    haptics.play(.cancel)
    return stopDictation(&state)
  }

  private func startDictation(_ state: inout State) -> Effect<Action> {
    let capture = state.sendVoiceAsAudio && !state.isAnsweringRequest && state.currentModelReads("audio")
    return DictationFeature.start(&state.dictation, draft: state.draft, capturesAudio: capture, dictation: dictation)
      .map(Action.dictation)
  }

  /// Clears dictation state once its recording ended on its own (stopped):
  /// the client already finalized it, so no cancel goes out.
  private func settleDictation(_ state: inout State) -> Effect<Action> {
    let endedAt: Date? = state.dictationPhase != .idle && state.isVoiceAvailable ? date.now : nil
    DictationFeature.settle(&state.dictation, endedAt: endedAt)
    return .none
  }

  /// Discards dictation: tears down the mic at once, drops audio not yet
  /// transcribed, and cancels the transcript stream so nothing else lands in
  /// the draft. For cancels, sends and manual edits, where a late result
  /// would clobber what the user committed to. Safe to call
  /// unconditionally: a no-op unless dictation is active.
  func stopDictation(_ state: inout State) -> Effect<Action> {
    // Every keystroke comes through here: an in-place mutation of `dictation`
    // notifies its observers even if it changes nothing.
    guard state.dictation.phase != .idle || state.dictation.hold != nil else { return .none }
    let endedAt: Date? = state.dictationPhase != .idle && state.isVoiceAvailable ? date.now : nil
    return DictationFeature.stop(&state.dictation, endedAt: endedAt, dictation: dictation)
      .map(Action.dictation)
  }

  /// Something else takes the mic (a call): stops at once, keeping the
  /// words heard so far in the draft, as an interruption does. Finishes
  /// once the recording is discarded and dictation has let go of the audio
  /// session.
  func yieldDictation(_ state: inout State) -> Effect<Action> {
    if let foreign = state.dictation.foreign {
      let kept = State.DraftState(text: foreign.transcript)
      let keep = keepDraft(kept, for: foreign.sessionID, continuing: foreign.base, in: &state)
      return .concatenate(keep, stopDictation(&state), releaseDictationHold(.call))
    }
    if let hold = state.dictationHold { state.draft = hold.text }
    return .concatenate(stopDictation(&state), releaseDictationHold(.call))
  }

  /// Ends a dictation audio session still held ready after a recording, if
  /// `reason` applies to it (`DictationHoldRelease`); a recording still
  /// running or finalizing isn't held after it.
  func releaseDictationHold(_ reason: DictationHoldRelease) -> Effect<Action> {
    let dictation = dictation
    return .run { _ in await dictation.releaseHold(reason) }
  }

  /// Finishes dictation intentionally (mic tap): stops capture but keeps the
  /// transcript stream alive so the engine's finalized text — often the only
  /// accurate result — still lands in the draft before the stream ends.
  private func finishDictation(
    _ state: inout State,
    send delivery: OpenCodeDelivery?
  ) -> Effect<Action> {
    DictationFeature.finish(&state.dictation, send: delivery, dictation: dictation)
      .map(Action.dictation)
  }
}
