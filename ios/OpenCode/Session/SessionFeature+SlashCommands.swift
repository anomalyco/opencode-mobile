import ComposableArchitecture
import Foundation

extension SessionFeature.State {
  /// The server and folder whose command list this screen can use.
  var slashCommandScope: SlashCommandScope {
    SlashCommandScope(server: server, directory: effectiveDirectory)
  }

  /// Whether the scoped server command catalog has loaded.
  var slashCatalogIsKnown: Bool {
    autocomplete.loadedCommandsScope == slashCommandScope
  }

  /// The server commands loaded for the current server and folder.
  var slashServerCommands: [OpenCodeAutocompleteCommand] {
    slashCatalogIsKnown ? autocomplete.commands : []
  }

  var slashCatalog: SlashCommandCatalog {
    SlashCommandCatalog(serverCommands: slashServerCommands)
  }

  func slashCommandAvailability(_ command: BuiltinSlashCommand) -> SlashCommandAvailability {
    switch command {
    case .model:
      return .available
    case .sideQuestion:
      return session != nil ? .available : .unavailable("Side questions need an open session")
    case .newSession:
      return session != nil ? .available : .unavailable("Already starting a new session")
    case .compact:
      guard session != nil else { return .unavailable("Compact needs an open session") }
      guard readsOnView else { return .unavailable("Open the session first") }
      guard sessionSheet?.operation == nil else { return .unavailable("Wait for the current session action to finish") }
      return .available
    case .rename:
      guard session != nil else { return .unavailable("Rename needs an open session") }
      guard readsOnView else { return .unavailable("Open the session first") }
      guard sessionSheet?.operation == nil else { return .unavailable("Wait for the current session action to finish") }
      return .available
    case .feedback:
      return Self.offersFeedback ? .available : .unavailable("Feedback isn’t available in this build")
    }
  }

  var slashCommandAvailabilityMap: [BuiltinSlashCommand: SlashCommandAvailability] {
    Dictionary(uniqueKeysWithValues: BuiltinSlashCommand.allCases.map { ($0, slashCommandAvailability($0)) })
  }

  var availableBuiltinSlashCommands: [BuiltinSlashCommand] {
    BuiltinSlashCommand.allCases.filter { slashCommandAvailability($0).isAvailable }
  }

  func slashResolverContext(commandsAllowed: Bool = true) -> SlashCommandResolver.Context {
    let loaded = slashCatalogIsKnown
    let hasSideQuestionContent = !pendingAttachments.isEmpty || !pendingFiles.isEmpty || !pendingQuotes.isEmpty
      || pendingLocation != nil
    return SlashCommandResolver.Context(
      catalog: SlashCommandCatalog(serverCommands: loaded ? autocomplete.commands : []),
      catalogLoaded: loaded,
      availability: slashCommandAvailabilityMap,
      sessionTitle: session?.title ?? "",
      isShared: isSharedPrompt,
      hasUnsupportedContent: hasSideQuestionContent,
      commandsAllowed: commandsAllowed,
      acceptsEmptySideQuestion: hasSideQuestionContent
    )
  }

  mutating func recomputeAutocompleteRows() {
    let builtins = autocomplete.activeTrigger?.mode == .command ? availableBuiltinSlashCommands : []
    autocomplete.recomputeRows(builtins: builtins, commands: slashServerCommands)
  }

  mutating func clearSlashCommand(leaving rest: String) {
    autocomplete.clearForSend()
    draft = rest
    autocomplete.setCaret(offset: rest.isEmpty ? nil : 0, draftLength: (rest as NSString).length)
  }

  /// What a held slash-command Send is bound to: its submitted composer.
  var pendingCommandComposer: PendingCommandSend.ComposerSnapshot {
    PendingCommandSend.ComposerSnapshot(
      draft: draft,
      chips: autocomplete.chips,
      attachmentIDs: pendingAttachments.map(\.id),
      fileIDs: pendingFiles.map(\.id),
      location: pendingLocation,
      quotes: pendingQuotes,
      sharedMessageID: sharedMessageID,
      isDictating: hasLiveDictation,
      dictationPress: dictationPress,
      sendingRecording: sendingDictation?.recording
    )
  }

  /// Whether the composer still holds what a held slash-command Send was for.
  func composerMatches(_ pending: PendingCommandSend) -> Bool {
    guard !isAnsweringRequest, !hasPendingRequests else { return false }
    return pending.scope == slashCommandScope && pending.composer == pendingCommandComposer
  }

  mutating func cancelPendingCommandSend() {
    if autocomplete.pendingCommandSend != nil {
      autocomplete.pendingCommandSend = nil
    }
  }

  /// Carries out a decision that acts on the app itself. Returns nil for a
  /// decision Send or the row chooser handles elsewhere.
  mutating func applySlashCommandDecision(
    _ decision: SlashCommandDecision,
    leaving rest: String = "",
    taps: Bool = true,
    haptics: HapticsClient
  ) -> Effect<SessionFeature.Action>? {
    switch decision {
    case .run(.newSession):
      // Home opens the draft and clears this composer's command if it can.
      autocomplete.closePopover()
      return Effect<SessionFeature.Action>.send(.delegate(.newSession(leaving: rest, taps: taps)))
    case .run(.compact):
      guard ensureSessionSheet() else {
        haptics.play(.error)
        return Effect<SessionFeature.Action>.none
      }
      clearSlashCommand(leaving: rest)
      if taps { haptics.play(.tap) }
      return Effect<SessionFeature.Action>.send(.sessionMenu(.compactTapped))
    case let .run(.rename(currentTitle, title)):
      guard ensureSessionSheet() else {
        haptics.play(.error)
        return Effect<SessionFeature.Action>.none
      }
      sessionSheet?.renameOriginalTitle = currentTitle
      sessionSheet?.renameDraft = title
      clearSlashCommand(leaving: rest)
      if taps { haptics.play(.tap) }
      return Effect<SessionFeature.Action>.send(.sessionSheet(.renameSubmitted))
    case .open(.modelPicker):
      clearSlashCommand(leaving: rest)
      if taps { haptics.play(.tap) }
      return Effect<SessionFeature.Action>.send(.modelButtonTapped)
    case .open(.feedback):
      clearSlashCommand(leaving: rest)
      if taps { haptics.play(.tap) }
      return Effect<SessionFeature.Action>.send(.sendFeedbackTapped)
    case let .open(.renamePrompt(currentTitle)):
      guard ensureSessionSheet() else {
        haptics.play(.error)
        return Effect<SessionFeature.Action>.none
      }
      sessionSheet?.renameOriginalTitle = currentTitle
      sessionSheet?.renameDraft = currentTitle
      sessionSheet?.isRenaming = true
      clearSlashCommand(leaving: rest)
      if taps { haptics.play(.tap) }
      return Effect<SessionFeature.Action>.none
    case .fill, .askSideQuestion, .executeServer, .prompt, .waitForCatalog, .keep:
      return nil
    }
  }

  private static var offersFeedback: Bool {
    @Dependency(\.feedback) var feedback
    return feedback.isAvailable()
  }
}

extension SessionFeature {
  /// Keeps the draft and says why a recognized command couldn't run.
  func keepSlashCommand(reason: String, in state: inout State) -> Effect<Action> {
    haptics.play(.error)
    state.dictationError = reason
    state.recomputeAutocompleteRows()
    return .none
  }

  /// Holds a Send until the scoped command catalog resolves and starts the read.
  func holdSlashCommandSend(
    delivery: OpenCodeDelivery,
    isDeferred: Bool,
    keepsDictation: Bool = false,
    voice: OpenCodeOutgoingAttachment? = nil,
    in state: inout State
  ) -> Effect<Action> {
    // Stage the recording in the composer before holding: the pending send
    // must never own the only copy of audio, so a duplicate Send, a scope
    // change, a request taking the composer, or a failed catalog read can't
    // lose it.
    state.stageVoiceAttachment(voice)
    let scope = state.slashCommandScope
    let composer = state.pendingCommandComposer
    // The same Send again while that one is already waiting changes nothing.
    if let pending = state.autocomplete.pendingCommandSend,
       pending.delivery == delivery, pending.scope == scope, pending.composer == composer {
      return ComposerAutocompleteReducer.loadCommandsIfNeeded(
        in: &state,
        client: openCodeClient,
        cancelCommandsID: CancelID.autocompleteCommands
      )
    }
    state.autocomplete.pendingCommandSend = PendingCommandSend(
      delivery: delivery,
      isDeferred: isDeferred,
      scope: scope,
      keepsDictation: keepsDictation,
      composer: composer
    )
    return ComposerAutocompleteReducer.loadCommandsIfNeeded(
      in: &state,
      client: openCodeClient,
      cancelCommandsID: CancelID.autocompleteCommands
    )
  }
}
