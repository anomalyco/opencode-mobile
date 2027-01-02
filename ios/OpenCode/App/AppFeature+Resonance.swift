import ComposableArchitecture
import Foundation

/// The first run's Resonance onboarding over the real pairing flow: its
/// requests run the same scan, paste, manual entry and deep link pairing as
/// the rest of the app, and while its view is on screen the flow's progress
/// is mirrored into it (`ResonanceFeature.Landing`) so Pairing and Connected
/// keep their beats. Nothing here runs while the onboarding isn't showing.
extension AppFeature {
  var resonanceRequests: some Reducer<State, Action> {
    Reduce { state, action in
      if case .resonance(.appeared) = action, state.savedServers.isEmpty {
        // It leads until this pairing lands, though the server is saved before its sessions load.
        state.resonance.isFirstRun = true
      }
      if case .resonance(.landingFinished) = action {
        state.resonancePreviousHome = nil
        return .none
      }
      guard case let .resonance(.delegate(request)) = action else { return .none }
      switch request {
      case .scan:
        state.pasteError = nil
        let opening = beginScanningPairingCode(&state)
        return .merge(opening, cancelResonanceAttempt(&state))

      case .cancelScan:
        state.isScanningPairingCode = false
        state.pasteError = nil
        return cancelResonanceAttempt(&state)

      case let .scanned(text):
        return pair(withCode: text, tap: false, &state)

      case .openManual:
        // The form's fields as Add Server fills them (the last failed entry, or blank), without the full form.
        beginNewServer(&state)
        state.isEditingServer = false
        state.resonance.retryArrival = nil
        return cancelResonanceAttempt(&state)

      case .openAdvanced:
        beginNewServer(&state)
        state.resonance.retryArrival = nil
        return cancelResonanceAttempt(&state)

      case let .pasteLink(text):
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if OpenCodePairingLink.decode(trimmed) != nil || OpenCodePairingLink.isPairingEndpoint(trimmed),
           state.manualPairingName == nil {
          state.serverName = ""
        }
        state.serverURL = text
        return .none

      case .connect:
        let typed = state.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if OpenCodePairingLink.decode(typed) != nil {
          // Only a name newly entered in this form session names the paired computer.
          let name = state.manualPairingName
          state.resonance.isManualOpen = false
          state.serverURL = ""
          return pair(withCode: typed, tap: true, naming: name, &state)
        }
        if OpenCodePairingLink.isPairingEndpoint(typed) {
          state.resonance.isManualOpen = false
          return .send(.connectButtonTapped)
        }
        guard Self.isServerAddress(typed) else {
          haptics.play(.error)
          state.resonance.manualProblem = resonanceLinkProblemMessage
          return .none
        }
        // An address: if it fails, the full form opens with what was typed (`mirrorResonance`).
        haptics.play(.tap)
        state.resonance.isManualOpen = false
        state.resonance.manualAttempt = true
        return .send(.connectButtonTapped)

      case .cancelPairing:
        state.resonance.manualAttempt = false
        state.resonance.retryLink = nil
        state.resonance.retryArrival = nil
        // When adding over an existing server, restore the Home we came from (including Settings)
        // even if a new Home already loaded inside Pairing's minimum beat. On first run, Cancel drops Home.
        if !state.resonance.isPresented {
          state.home = nil
          let rollback = rollbackResonancePairing(&state)
          return .merge(cancelConnection(&state), rollback, .send(.resonance(.pairingEnded)))
        }
        if let previous = state.resonancePreviousHome,
           state.home?.server.persistenceID != previous.server.persistenceID {
          state.home = previous
          state.load(previous.server)
        } else if state.resonancePreviousHome == nil,
                  let homeID = state.home?.server.persistenceID,
                  state.resonance.priorServerIDs?.contains(homeID) == false,
                  state.resonance.savedServerIDs.contains(homeID) {
          state.home = nil
        }
        let rollback = rollbackResonancePairing(&state)
        return .merge(cancelResonanceAttempt(&state), rollback, .send(.resonance(.pairingEnded)))

      case .tryAgain:
        if state.pairingError != nil {
          state.pairingError = nil
          return .none
        }
        switch state.errorPhase {
        case .pair:
          let terminalFailure = state.errorContext?.details.contains {
            Self.isTerminalPairingStatus($0.statusCode)
          } == true
          guard !terminalFailure, let link = state.resonance.retryLink else {
            state.resonance.retryLink = nil
            state.resonance.retryArrival = nil
            return .send(.resonance(.scanTapped))
          }
          return redeem(link, &state)
        case .connect, .loadSessions:
          return selectServer(
            state.server,
            &state,
            keepingHome: state.resonance.isPresented && state.home != nil,
            pairing: state.resonance.retryArrival
          )
        case nil:
          return .none
        }

      case .backToOnboarding:
        state.pairingError = nil
        state.pasteError = nil
        state.resonance.manualAttempt = false
        state.resonance.retryLink = nil
        state.resonance.retryArrival = nil
        let rollback = rollbackResonancePairing(&state)
        return .merge(cancelResonanceAttempt(&state), rollback)

      case .dismiss:
        state.isScanningPairingCode = false
        state.pasteError = nil
        state.pairingError = nil
        state.pendingPairing = nil
        state.resonancePreviousHome = nil
        return cancelResonanceAttempt(&state)
      }
    }
  }

  private struct PendingResonanceSave {
    var targetID: String
    var beforeIDs: Set<String>
    var beforeServers: [OpenCodeServer]
    var beforeSavedServerID: String?
    var installHistory: InstallHistory
  }

  private struct ResonanceWatchedValues {
    var old: State.ResonanceFlow?
    var pendingSave: PendingResonanceSave?
    var cancelsOnboardingEdit: Bool
  }

  func watchingResonance<Base: Reducer<State, Action>>(_ base: Base) -> Reduce<State, Action> {
    Reduce { state, action in
      let old = Self.makeResonanceWatches(&state, action)
      let effect = base._reduce(into: &state, action: action)
      guard let followUp = applyResonanceWatches(from: old, into: &state) else { return effect }
      return .merge(effect, followUp)
    }
  }

  @inline(never)
  private static func makeResonanceWatches(
    _ state: inout State,
    _ action: Action
  ) -> ReducerWatchBox<ResonanceWatchedValues>? {
    guard state.resonance.isShowing else { return nil }
    let old = state.resonanceFlow
    let pendingSave = capturePendingResonanceSave(before: action, state: &state)
    let cancelsOnboardingEdit: Bool
    if case .cancelEditingTapped = action,
       state.isEditingServer,
       state.editingSavedServer == nil,
       state.home == nil || state.resonance.isPresented,
       state.resonance.priorServerIDs != nil {
      cancelsOnboardingEdit = true
    } else {
      cancelsOnboardingEdit = false
    }
    return ReducerWatchBox(ResonanceWatchedValues(
      old: old,
      pendingSave: pendingSave,
      cancelsOnboardingEdit: cancelsOnboardingEdit
    ))
  }

  @inline(never)
  private func applyResonanceWatches(
    from oldBox: ReducerWatchBox<ResonanceWatchedValues>?,
    into state: inout State
  ) -> Effect<Action>? {
    let old = oldBox?.value.old
    let cancelsOnboardingEdit = oldBox?.value.cancelsOnboardingEdit ?? false
    if let pendingSave = oldBox?.value.pendingSave,
       !pendingSave.beforeIDs.contains(pendingSave.targetID),
       let savedTarget = state.knownServers.first(where: { $0.persistenceID == pendingSave.targetID }) {
      if state.resonance.priorServerIDs == nil {
        state.resonance.priorServerIDs = pendingSave.beforeIDs
        state.resonance.priorSavedServerID = pendingSave.beforeSavedServerID
        state.resonance.priorInstallHistory = pendingSave.installHistory
      }
      let priorIDs = state.resonance.priorServerIDs ?? pendingSave.beforeIDs
      if !priorIDs.contains(pendingSave.targetID) {
        state.resonance.savedServerIDs.insert(pendingSave.targetID)
      }
      let afterIDs = Set(state.knownServers.map(\.persistenceID))
      for existing in pendingSave.beforeServers
      where !afterIDs.contains(existing.persistenceID)
        && priorIDs.contains(existing.persistenceID)
        && savedTarget.supersedes(existing)
        && !state.resonance.supersededServers.contains(where: { $0.persistenceID == existing.persistenceID }) {
        state.resonance.supersededServers.append(existing)
      }
    }
    if !cancelsOnboardingEdit, old == state.resonanceFlow { return nil }
    var rollback: Effect<Action> = .none
    if cancelsOnboardingEdit {
      state.resonance.manualAttempt = false
      state.resonance.retryLink = nil
      state.resonance.retryArrival = nil
      rollback = rollbackResonancePairing(&state)
    }
    let mirror = old != state.resonanceFlow ? mirrorResonance(from: old, &state) : .none
    return .merge(rollback, mirror)
  }

  /// Captures the target server and baseline right before a matching health response
  /// persists a server while Resonance is still on screen, leaving pre-save failures,
  /// retries, ordinary saved-server edits, and other windows untouched.
  private static func capturePendingResonanceSave(
    before action: Action,
    state: inout State
  ) -> PendingResonanceSave? {
    guard case let .healthResponse(attemptID, .success(server)) = action,
          state.connectionAttempt?.id == attemptID,
          state.connection == .connecting,
          state.editingSavedServer == nil,
          state.resonance.isShowing,
          state.resonance.landing != .connected
    else { return nil }
    let targetID = server.keepingAddressOrder(of: state.connectionAttempt?.server).persistenceID
    var beforeIDs: Set<String> = []
    var beforeServers: [OpenCodeServer] = []
    for existing in state.knownServers where beforeIDs.insert(existing.persistenceID).inserted {
      beforeServers.append(existing)
    }
    @Shared(.installHistory) var installHistory
    return PendingResonanceSave(
      targetID: targetID,
      beforeIDs: beforeIDs,
      beforeServers: beforeServers,
      beforeSavedServerID: state.savedServer?.persistenceID,
      installHistory: installHistory
    )
  }

  private func rollbackResonancePairing(_ state: inout State) -> Effect<Action> {
    let prior = state.resonance.priorServerIDs
    let priorSavedServerID = state.resonance.priorSavedServerID
    let priorHistory = state.resonance.priorInstallHistory
    let savedByFlow = state.resonance.savedServerIDs
    let superseded = state.resonance.supersededServers
    state.resonance.priorServerIDs = nil
    state.resonance.priorSavedServerID = nil
    state.resonance.priorInstallHistory = nil
    state.resonance.savedServerIDs = []
    state.resonance.supersededServers = []
    guard let prior else { return .none }
    let removableIDs = savedByFlow.subtracting(prior)
    var seen: Set<String> = []
    var added: [OpenCodeServer] = []
    for server in state.knownServers
    where removableIDs.contains(server.persistenceID) && seen.insert(server.persistenceID).inserted {
      added.append(server)
    }
    guard !added.isEmpty else { return .none }
    let removedIDs = Set(added.map(\.persistenceID))
    let remaining = state.knownServers.filter { !removedIDs.contains($0.persistenceID) }
    var seenRestored: Set<String> = []
    let restored = superseded.filter { server in
      seenRestored.insert(server.persistenceID).inserted
        && added.contains { $0.supersedes(server) }
        && !remaining.contains { $0.supersedes(server) }
    }
    if !restored.isEmpty {
      state.$savedServers.withLock { servers in
        for server in restored where !servers.contains(where: { $0.persistenceID == server.persistenceID }) {
          if server.persistenceID == priorSavedServerID,
             let index = servers.firstIndex(where: { removedIDs.contains($0.persistenceID) && $0.supersedes(server) }) {
            servers.insert(server, at: index)
          } else {
            servers.append(server)
          }
        }
      }
      if let current = state.savedServer,
         removedIDs.contains(current.persistenceID),
         let replacement = restored.first(where: { $0.persistenceID == priorSavedServerID && current.supersedes($0) }),
         state.home == nil || state.home?.server.persistenceID == replacement.persistenceID {
        state.$savedServer.withLock { $0 = replacement }
      }
    }
    let hasRemainingServers = !remaining.isEmpty || !restored.isEmpty
    if !hasRemainingServers, let priorHistory, priorHistory != .paired {
      @Shared(.installHistory) var installHistory
      if installHistory != priorHistory {
        $installHistory.withLock { $0 = priorHistory }
      }
    }
    return .merge(added.map { .send(.serverDeleted($0)) })
  }

  /// Opens the shared Resonance pairing flow to add another server without disturbing the active connection.
  func openAddServerResonance(_ state: inout State) {
    state.resonance = ResonanceFeature.State(isPresented: true, mode: state.resonance.mode)
    state.resonancePreviousHome = state.home
    state.pasteError = nil
    state.pairingError = nil
  }

  /// Cancels any in-flight pairing or connection started from Resonance. When Resonance is covering
  /// an existing Home, preserves Home and restores `.connected` instead of dropping into `.picking`.
  func cancelResonanceAttempt(_ state: inout State) -> Effect<Action> {
    if let home = state.home {
      if state.savedServer?.persistenceID != home.server.persistenceID {
        state.$savedServer.withLock { $0 = home.server }
      }
      state.home?.switchingTo = nil
      state.returnServer = nil
      return cancelConnection(&state, connection: .connected)
    }
    return cancelConnection(&state)
  }

  /// Mirrors the pairing flow into the onboarding while it shows: a pairing
  /// or connection starting, failing or being cancelled, and the computer's
  /// sessions loading under it.
  func mirrorResonance(from old: State.ResonanceFlow?, _ state: inout State) -> Effect<Action> {
    guard let old, let new = state.resonanceFlow, old != new else { return .none }
    let landedNewHome = new.hasHome && (!old.hasHome || new.homeLoadCount != old.homeLoadCount)
    if landedNewHome, let server = state.home?.server {
      state.resonance.manualAttempt = false
      return .send(.resonance(.homeLanded(name: server.friendlyName)))
    }
    if new.isInProgress, !old.isInProgress {
      return state.resonance.landing == .none ? .send(.resonance(.pairingBegan)) : .none
    }
    if old.isInProgress, !new.isInProgress, !landedNewHome {
      if new.isFailed, state.resonance.manualAttempt {
        // The sheet's address didn't connect: the full form, with its values and the error.
        state.resonance.manualAttempt = false
        state.isEditingServer = true
      }
      return .send(.resonance(.pairingEnded))
    }
    return .none
  }

  /// HTTP 4xx pairing failures other than transient 408 (timeout) and 429
  /// (rate limit) cannot succeed by re-redeeming the same token.
  static func isTerminalPairingStatus(_ statusCode: Int?) -> Bool {
    guard let statusCode, (400..<500).contains(statusCode) else { return false }
    return statusCode != 408 && statusCode != 429
  }

  /// Text that can be tried as a server's address: one token, with or
  /// without a scheme, naming a host.
  static func isServerAddress(_ text: String) -> Bool {
    guard !text.isEmpty, !text.contains(where: \.isWhitespace),
          let components = URLComponents(string: withDefaultScheme(text)),
          ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
          let host = components.host, !host.isEmpty
    else { return false }
    return true
  }
}

extension AppFeature.State {
  /// The onboarding leads the app: no server yet, opened explicitly to add a
  /// server, or a pairing started in it is still on its way in (its Pairing
  /// and Connected beats).
  var showsResonance: Bool {
    resonance.landing != .none || resonance.isPresented || (home == nil && (savedServers.isEmpty || resonance.isFirstRun))
  }

  /// What the pairing flow is doing, as the onboarding mirrors it; nil while it isn't showing.
  nonisolated struct ResonanceFlow: Equatable, Sendable {
    var isInProgress: Bool
    var isFailed: Bool
    var hasHome: Bool
    var homeLoadCount: Int
  }

  var resonanceFlow: ResonanceFlow? {
    guard resonance.isShowing else { return nil }
    let inProgress = switch connection {
    case .pairing, .connecting, .loadingHome: true
    default: false
    }
    return ResonanceFlow(
      isInProgress: inProgress,
      isFailed: errorMessage != nil,
      hasHome: home != nil,
      homeLoadCount: homeLoadCount
    )
  }

  /// What the onboarding shows, from the real flow.
  var resonanceScreen: ResonanceScreen {
    var screen = ResonanceScreen()
    screen.canDismiss = resonance.isPresented && !savedServers.isEmpty
    screen.mode = resonance.mode
    screen.camera = resonance.camera
    screen.isLocked = resonance.lockedCode != nil
    screen.isManualOpen = resonance.isManualOpen
    screen.linkPasted = resonance.linkPasted
    screen.manualProblem = resonance.manualProblem
    screen.scanProblem = pasteError
    let typed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
    // Always tappable, as in the design: an empty or wrong link says why in the hint.
    screen.isConnectEnabled = connectionProgressLabel == nil
    if let link = OpenCodePairingLink.decode(typed) {
      screen.namePrompt = link.name ?? link.server.friendlyName
    } else {
      screen.namePrompt = typed.isEmpty ? "Name" : credentialNamePrompt
    }
    if let pending = pendingPairing {
      screen.deepLink = .init(id: pending.id, title: pending.title, message: pending.message)
    }
    switch resonance.landing {
    case .connected:
      screen.page = .connected
      screen.computerName = home?.server.friendlyName
      screen.host = home?.server.host
      return screen
    case .pairing(_, homeReady: true):
      screen.page = .pairing(.loadingSessions)
      screen.host = home?.server.host
      return screen
    default:
      break
    }
    switch connection {
    case .pairing:
      screen.page = .pairing(.redeeming)
      screen.host = connectionAttempt?.server.host
    case .connecting:
      screen.page = .pairing(.connecting)
      screen.host = connectionAttempt?.server.host
    case let .loadingHome(server):
      screen.page = .pairing(.loadingSessions)
      screen.host = server.host
    case let .failed(message, _, _):
      screen.page = .failure
      screen.failureMessage = message
      screen.canCopyErrorReport = true
      screen.failureTitle = failureTitle(defaultPhase: .pair)
    default:
      if let pairingError {
        screen.page = .failure
        screen.failureTitle = "Couldn’t Pair"
        screen.failureMessage = pairingError
      } else if isScanningPairingCode {
        screen.page = .scan
      }
    }
    return screen
  }

  var connectFailureTitle: String { failureTitle(defaultPhase: .connect) }

  func failureTitle(defaultPhase: AppFeature.FailureContext.Phase) -> String {
    switch errorPhase ?? defaultPhase {
    case .pair: "Couldn’t Pair"
    case .connect: "Couldn’t Connect to \(errorContext?.friendlyName ?? "Server")"
    case .loadSessions: "Couldn’t Load Sessions"
    }
  }
}
