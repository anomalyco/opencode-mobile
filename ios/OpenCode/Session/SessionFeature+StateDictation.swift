import ComposableArchitecture
import Foundation

extension SessionFeature.State {
    var isDictating: Bool { dictation.isDictating }
    var isPreparingDictation: Bool { dictation.isPreparing }
    var isFinishingDictation: Bool { dictation.isFinishing }

    /// Recording, or finalizing its last words, in this screen's composer.
    /// A private side-question recording carried from another screen stays
    /// out of this composer's projection and keys.
    var hasLiveDictation: Bool { dictation.hasLive && dictation.foreign == nil }

    var isRetryingDictation: Bool { dictation.isRetrying }
    var canRetryDictation: Bool { dictation.canRetry }

    /// A cached retry WAV from the screen this one replaced, deleted at `.task`.
    var discardedRetryFile: String? {
      get { dictation.discardedRetryFile }
      set { dictation.discardedRetryFile = newValue }
    }

    nonisolated static let raiseToTalkGrace: TimeInterval = DictationFeature.State.raiseToTalkGrace

    /// Raise to Talk never starts a call while the mic records or finalizes
    /// a message (held, locked, or tapped dictation, or an earlier one still
    /// finalizing to send), nor within `raiseToTalkGrace` after one ends.
    func dictationBlocksRaise(at now: @autoclosure () -> Date) -> Bool {
      dictation.blocksRaise(at: now)
    }

    /// Shows the words after what was typed: in the hold while the mic is
    /// held or locked, otherwise straight in the draft.
    mutating func showDictation(_ transcript: String) {
      if let text = dictation.show(transcript), text != draft {
        cancelPendingCommandSend()
        draft = text
        autocomplete.setCaret(offset: nil, draftLength: (text as NSString).length)
      }
    }

    /// The composer as typed, without the running recording's words.
    var composerWithoutDictation: DraftState {
      var composer = draftState
      if hasLiveDictation, dictationHold == nil {
        composer.text = String(dictationBase.dropLast(dictationBase.hasSuffix(" ") ? 1 : 0))
      }
      return composer
    }

    /// The typed text changed under a running recording (something shared,
    /// Catch Up's composer coming back): its words follow the new text.
    mutating func rebaseDictation(onto typed: String) {
      guard dictation.foreign == nil else { return }
      if let text = dictation.rebase(onto: typed, draft: draft) { draft = text }
    }

    /// Whether the composer targets a built-in `/btw` or `/side` side
    /// question, independently of whether it can run here (a new-session
    /// draft resolves to `.keep`, and a cold catalog waits). A picked chip
    /// keeps its identity, typed spellings honor server-command precedence,
    /// and an unloaded catalog treats the built-in spellings conservatively
    /// so a private recording never merges into another composer. A shared
    /// prompt never becomes a slash command.
    func composesSideQuestion() -> Bool {
      guard !isSharedPrompt else { return false }
      guard let parsed = ParsedSlashCommand.parse(draft, chips: autocomplete.chips) else { return false }
      if let target = parsed.target {
        guard case .builtin(.sideQuestion) = target else { return false }
        return true
      }
      let side = BuiltinSlashCommand.sideQuestion
      guard ([side.name] + side.aliases).contains(parsed.spelling) else { return false }
      guard slashCatalogIsKnown else { return true }
      guard let definition = slashCatalog.definition(forSpelling: parsed.spelling) else { return false }
      guard case .builtin(.sideQuestion) = definition.source else { return false }
      return true
    }

    var carriedDictation: CarriedDictation? {
      guard dictation.hasLive || sendingDictation != nil || dictation.foreign != nil else { return nil }
      var foreign = dictation.foreign
      if foreign == nil, dictation.hasLive, !isAnsweringRequest, composesSideQuestion() {
        let wasSendIntended: Bool = if case .finishing(send: .some) = dictationPhase {
          true
        } else {
          dictation.finishingDisarmed
        }
        foreign = DictationFeature.State.Foreign(
          sessionID: session?.id,
          base: dictationBase,
          transcript: dictation.transcript(in: draft),
          wasSendIntended: wasSendIntended
        )
      }
      return CarriedDictation(
        phase: dictationPhase, recording: dictationRecording, press: dictationPress, hold: dictationHold,
        transcript: foreign?.transcript ?? dictation.transcript(in: draft),
        sending: sendingDictation,
        isAnswer: isAnsweringRequest && hasLiveDictation,
        finishingDisarmed: dictation.finishingDisarmed,
        capture: dictation.capture,
        foreign: foreign
      )
    }

    /// Text typed into the composer by the app (a failed send coming back,
    /// a setup prompt): a running recording's words follow it.
    mutating func setTyped(_ text: String) {
      cancelPendingCommandSend()
      if hasLiveDictation { rebaseDictation(onto: text) } else { draft = text }
    }

    /// Text the app adds (What’s New’s Try It) below what's already
    /// typed, never over it, and once: a repeat tap finds it there. Words a
    /// running recording is writing stay as they are.
    mutating func typeBelow(_ text: String) {
      let added = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if draft.isEmpty {
        setTyped(text)
      } else if !hasLiveDictation, !added.isEmpty, !draft.contains(added) {
        cancelPendingCommandSend()
        draft = SharedComposerDraft.joined(draft, text)
      }
    }

    /// Keeps a recording that couldn't go with its send as a composer
    /// attachment, so it can ride a later send instead of being discarded.
    mutating func stageVoiceAttachment(_ voice: OpenCodeOutgoingAttachment?) {
      guard let voice else { return }
      if var parked = parkedComposer {
        guard !parked.attachments.contains(where: { $0.id == voice.id }) else { return }
        parked.attachments.append(voice)
        parkedComposer = parked
      } else {
        guard !pendingAttachments.contains(where: { $0.id == voice.id }) else { return }
        pendingAttachments.append(voice)
      }
    }

    /// Words that won't be sent after all land in this composer, after
    /// what's there, with their attachments.
    mutating func keepAsDraft(_ kept: DraftState) {
      let hasContent = !kept.text.isEmpty || !kept.attachments.isEmpty || !kept.files.isEmpty
        || kept.location != nil || !kept.chips.isEmpty || !kept.quotes.isEmpty
      applySessionComposer { $0.append(kept) }
      if parkedComposer == nil { clearEditedUndoDraft() }
      if hasContent { protectMergedDictation() }
    }

    /// Content landed in this composer while a recording is live or
    /// finalizing: that content wasn't meant for the recording. Lock a held
    /// mic and disarm any delivery a finishing recording already armed, so
    /// neither letting go nor its last words auto-send merged content.
    mutating func protectMergedDictation() {
      if dictationHold != nil {
        dictationHold?.isLocked = true
        dictationHold?.armed = nil
      }
      if case .finishing(send: .some) = dictationPhase {
        dictationPhase = .finishing(send: nil)
        dictation.finishingDisarmed = true
      }
    }

    /// Takes over a recording from the screen this one replaces. Its words
    /// follow this composer's text; what was typed there stays there. A held
    /// mic carries on locked, so only Send sends it. A send asked for on the
    /// other screen lands here as a draft instead of going to a session the
    /// user didn't send in. A private side-question recording stays with the
    /// draft it was recorded for until this screen is that draft.
    mutating func adoptDictation(_ carried: CarriedDictation) {
      dictationRecording = carried.recording
      dictationPress = carried.press
      sendingDictation = carried.sending
      dictation.capture = carried.capture
      dictation.finishingDisarmed = false
      guard carried.phase != .idle else {
        dictation.foreign = nil
        return
      }
      if carried.isAnswer {
        // An answer's words never land in another session: the mic stops
        // when this screen's task starts.
        dictation.foreign = nil
        discardedDictation = .init(recording: carried.recording, press: carried.press)
        dictationRecording += 1
        return
      }
      if let foreign = carried.foreign, foreign.sessionID != session?.id {
        // Screen transfer is not a same-composer merge: this recording's
        // words and captured audio return to its own side-question draft,
        // not this session's ordinary composer. Keep it entirely outside
        // this composer's base, hold and projection.
        dictation.foreign = foreign
        dictationBase = ""
        dictationHold = nil
        if case .finishing(send: .some) = carried.phase {
          dictationPhase = .finishing(send: nil)
          dictation.finishingDisarmed = true
          dictation.foreign?.wasSendIntended = true
        } else {
          dictationPhase = carried.phase
          dictation.finishingDisarmed = carried.finishingDisarmed
        }
        return
      }
      dictation.foreign = nil
      // A message's recording is never an answer: the request waits for it.
      if isAnsweringRequest { endAnswering() }
      if case .finishing(send: .some) = carried.phase {
        dictationPhase = .finishing(send: nil)
        dictation.finishingDisarmed = true
      } else {
        dictationPhase = carried.phase
        dictation.finishingDisarmed = carried.finishingDisarmed
      }
      dictationBase = DictationFeature.State.base(after: draft)
      if var hold = carried.hold {
        if !hold.isLocked {
          hold.isLocked = true
          hold.armed = nil
        }
        hold.text = draft
        dictationHold = hold
      }
      showDictation(carried.transcript)
    }

    /// A dictated message on its way to Send: a request arriving meanwhile
    /// waits for it, so the words never become an answer or a denial.
    var dictationSendPending: Bool {
      get { dictation.sendPending }
      set { dictation.sendPending = newValue }
    }
    /// An answer's recording carried here from the screen it answered on,
    /// to stop as this screen's task starts.
    var discardedDictation: DiscardedDictation? {
      get { dictation.discarded }
      set { dictation.discarded = newValue }
    }
}
