import ComposableArchitecture
import Foundation

extension AppFeature {
  func renameServer(_ server: OpenCodeServer, name: String, state: inout State) {
    var renamed = state.knownServers.first { $0.persistenceID == server.persistenceID } ?? server
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    renamed.name = trimmed.isEmpty ? nil : trimmed
    if state.home?.server.persistenceID == renamed.persistenceID {
      state.home?.server.name = renamed.name
    }
    renamed.rememberName()
  }

  /// The form opens over Home; Home stays until the edit connects.
  func editServer(_ server: OpenCodeServer, _ state: inout State) -> Effect<Action> {
    let saved = state.knownServers.first { $0.persistenceID == server.persistenceID } ?? server
    state.editingSavedServer = saved
    state.manualEntryDraft = nil
    state.load(saved)
    state.isEditingServer = true
    return .none
  }

  /// The server in use isn't offered for removal; switch away first.
  func confirmRemoval(of server: OpenCodeServer, _ state: State) -> Effect<Action> {
    guard state.home?.server.persistenceID != server.persistenceID else { return .none }
    return .send(.serverDeleted(server))
  }

  /// Pairing's own screen: scan a code, or paste the link `opencode link` prints.
  func beginScanningPairingCode(_ state: inout State) -> Effect<Action> {
    state.editingSavedServer = nil
    state.isScanningPairingCode = true
    return .none
  }

  /// Opens the form for a new server: the last failed entry, or a blank one.
  func beginNewServer(_ state: inout State) {
    state.isEditingServer = true
    state.editingSavedServer = nil
    state.directHTTPCode = ""
    if let draft = state.manualEntryDraft {
      state.load(draft)
      state.advancedMethod = (draft.directHTTP || draft.password.isEmpty) ? .directHTTP : .password
    } else {
      state.serverURL = ""
      state.username = "opencode"
      state.password = ""
      state.alternateURLs = []
      state.serverName = ""
      state.reportedHostname = nil
      state.headers = []
      state.p2pServerPub = nil
      state.p2pRelays = []
      state.p2pDeviceID = nil
      state.directHTTP = false
      state.advancedMethod = .directHTTP
    }
  }

  /// Submits the manual / Advanced server form.
  func submitConnectButton(_ state: inout State) -> Effect<Action> {
    // A link code or URL pasted as a new server's address pairs directly.
    let typed = state.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
    if state.editingSavedServer == nil,
       OpenCodePairingLink.decode(typed) != nil || OpenCodePairingLink.isPairingEndpoint(typed) {
      let name = state.manualPairingName
      state.serverURL = ""
      return pair(withCode: typed, tap: true, naming: name, &state)
    }
    // Advanced Direct HTTP mode (new server): optional one-time code over HTTP,
    // or a passwordless HTTP server saved with `directHTTP = true`.
    if state.isEditingServer,
       state.editingSavedServer == nil,
       state.advancedMethod == .directHTTP,
       state.password.isEmpty {
      let code = state.directHTTPCode.trimmingCharacters(in: .whitespacesAndNewlines)
      let address = state.typedServerAddress
      if !code.isEmpty {
        let link = OpenCodePairingLink(
          origin: address,
          code: code,
          name: state.manualPairingName,
          directHTTP: true
        )
        guard !link.isLoopback else {
          haptics.play(.error)
          return cancelConnection(&state, connection: .failed(message: loopbackPairingMessage, phase: .pair))
        }
        state.directHTTPCode = ""
        state.isEditingServer = false
        if state.resonance.isPresented, let current = state.home?.server {
          state.returnServer = current
        } else {
          leaveHome(&state)
        }
        haptics.play(.tap)
        return redeem(link, &state)
      }
      state.directHTTP = true
    } else if state.editingSavedServer == nil, state.advancedMethod == .password {
      state.directHTTP = false
    }
    // Opened over Home from the drawer: a failure offers the way back.
    if let current = state.home?.server { state.returnServer = current }
    state.serverURL = state.typedServerAddress
    if let original = state.editingSavedServer, state.serverURL != original.url {
      // A changed address replaces the old one; stale pairing alternates
      // and reported hostname must not stick to a different server.
      state.alternateURLs = []
      state.reportedHostname = nil
      state.p2pServerPub = nil
      state.p2pRelays = []
      state.p2pDeviceID = nil
    }
    state.manualEntryDraft = state.server
    // A server added from the drawer is switched to like a saved one; an
    // edit of the server in use reconnects it, which ends its Home first.
    let target = state.server
    if state.resonance.isPresented, state.home != nil {
      return connect(&state, keepingHome: true)
    }
    let keepsHome = state.keepsHome(switchingTo: target)
    return connect(&state, keepingHome: keepsHome)
  }

  /// Leaving Home to pair.
  func leaveHome(_ state: inout State) {
    if let current = state.home?.server { state.returnServer = current }
    state.home = nil
  }

  /// An empty or wrong clipboard is an ordinary mistake: say so beside Paste, not in an error report.
  func pastePairingCode(_ state: inout State) -> Effect<Action> {
    guard let text = pasteboard.string(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      haptics.play(.error)
      state.pasteError = emptyClipboardMessage
      return state.resonance.isPresented && state.home != nil ? cancelResonanceAttempt(&state) : cancelConnection(&state)
    }
    if case let .failure(error) = validatePairing(text) {
      haptics.play(.error)
      state.pasteError = pairingProblem(for: error.message)
      return state.resonance.isPresented && state.home != nil ? cancelResonanceAttempt(&state) : cancelConnection(&state)
    }
    return .send(.pairingCodeScanned(text))
  }

  /// Drops cached responses fetched during a failed or cancelled tentative
  /// connection unless they belong to the saved server being kept or returned to.
  func discardTentativeResponseCache(_ state: State) {
    if let saved = state.home?.server ?? state.editingSavedServer ?? state.savedServer {
      RotatingPools.discardResponseCache(unlessAuthorizedLike: saved)
    } else {
      RotatingPools.clearResponseCache()
    }
  }

  func cancelConnection(_ state: inout State, connection: State.Connection = .picking) -> Effect<Action> {
    if state.connectionAttempt != nil {
      discardTentativeResponseCache(state)
    }
    state.connection = connection
    state.connectionAttempt = nil
    state.diagnosis = nil
    state.isDiagnosingConnection = false
    state.pendingNotification = nil
    state.pendingSystemAction = nil
    return .merge(
      .cancel(id: CancelID.health), .cancel(id: CancelID.home), .cancel(id: CancelID.notification),
      .cancel(id: CancelID.systemSession), .cancel(id: CancelID.switchTimeout), .cancel(id: CancelID.diagnosis)
    )
  }

  /// A typed address without a scheme means plain HTTP on a LAN or tailnet.
  /// Explicit schemes are left to validation.
  static func withDefaultScheme(_ address: String) -> String {
    guard !address.isEmpty, !address.contains("://") else { return address }
    return "http://" + address
  }
}

extension AppFeature.State {
  /// The form's address as it connects and saves: trimmed, with a scheme, and
  /// in the spelling an edited or saved server already has.
  var typedServerAddress: String {
    let typed = AppFeature.withDefaultScheme(serverURL.trimmingCharacters(in: .whitespacesAndNewlines))
    let known = [editingSavedServer].compactMap { $0 } + knownServers
    return OpenCodeServer.address(typed, keeping: known.map(\.url))
  }
}

let emptyClipboardMessage = "Your clipboard is empty"
let notAPairingLinkMessage = "That isn’t a pairing link"
