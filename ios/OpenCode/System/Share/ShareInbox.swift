import ComposableArchitecture
import Foundation

/// The app's side of the share extension handoff (see ShareHandoff.swift).
nonisolated struct ShareInboxClient: Sendable {
  /// Removes and returns every pending share, oldest first.
  var consume: @Sendable () async -> [ReceivedShare]
  /// Publishes the sessions the share sheet offers: builds them off the
  /// main actor and writes only what changed.
  var publishTargets: @Sendable (ShareTargetsPublication) -> Void
  /// Shares the current server's credentials with the share sheet, so it
  /// can send. `keepsCallback` keeps the server's last callback when this
  /// one has none (it isn't known yet); otherwise a nil callback clears it
  /// (notifications are off).
  var publishCredentials: @Sendable (_ credentials: ShareCredentials, _ keepsCallback: Bool) -> Void
  /// Forgets published sessions and credentials for a server that is no
  /// longer saved.
  var removeTargets: @Sendable (_ serverID: String) -> Void
  /// Offers a session in the Share Sheet's suggestions (`ShareSuggestion`).
  var donateSuggestion: @Sendable (_ serverID: String, _ sessionID: String, _ title: String) -> Void = { _, _, _ in }
  /// Takes deleted sessions out of the suggestions.
  var removeSuggestions: @Sendable (_ serverID: String, _ sessionIDs: [String]) -> Void = { _, _ in }
  /// Mirrors the Share Sheet Dictation experiment into the App Group defaults.
  var syncDictation: @Sendable (_ enabled: Bool) -> Void = { _ in }
}

nonisolated private let targetsQueue = DispatchQueue(label: "ai.opencode.share-targets", qos: .utility)

nonisolated extension ShareInboxClient: DependencyKey {
  static let liveValue = Self.live(credentials: .live)

  /// Written next to `ShareTargets.fileURL` once legacy pre-groupIdentifier
  /// suggestions have been cleared, so later removals stay scoped to one server.
  static let legacySuggestionsMarkerName = "share-suggestions-v2"

  /// One serial `queue` for every write and removal, so they land in order,
  /// and keychain reads stay off the main thread.
  static func live(
    credentials store: ShareCredentialStore,
    queue: DispatchQueue? = nil,
    targetsURL: URL? = nil,
    removeAllSuggestions: @escaping @Sendable () async -> Bool = { await ShareSuggestion.removeAll() },
    removeServerSuggestions: @escaping @Sendable (_ serverKey: String, _ sessionIDs: [String]) async -> Void = { serverKey, sessionIDs in
      await ShareSuggestion.removeServer(serverKey: serverKey)
      await ShareSuggestion.remove(serverKey: serverKey, sessionIDs: sessionIDs)
    }
  ) -> Self {
    let queue = queue ?? targetsQueue
    // Only this client writes the file: leaving the app republishes
    // targets that are usually the ones already there.
    let written = LockIsolated<ShareTargets?>(nil)
    let legacyWipeInFlight = LockIsolated(false)
    return Self(
      consume: {
        ShareHandoffStore.live?.consumeAll(now: Date(), filesDirectory: ComposerFileStaging.directory) ?? []
      },
      publishTargets: { publication in
        queue.async {
          // A run's activity that moves nothing in the drawer builds the same targets.
          let targets = publication.targets()
          guard written.value != targets else { return }
          guard targets.write(to: targetsURL ?? ShareTargets.fileURL) else { return AppLog.app.error("Couldn’t write share targets") }
          written.setValue(targets)
        }
      },
      publishCredentials: { credentials, keepsCallback in
        queue.async { ShareCredentials.publish(credentials, to: store, keepsCallback: keepsCallback) }
      },
      removeTargets: { serverID in
        let serverKey = ShareConversation.serverKey(for: serverID)
        queue.async {
          if store.load()?.serverID == serverID { store.remove() }
          let url = targetsURL ?? ShareTargets.fileURL
          let legacySessionIDs: [String]
          if let existing = ShareTargets.load(from: url), existing.serverID == serverID {
            legacySessionIDs = existing.sessions.map(\.id)
            ShareTargets.remove(at: url)
            written.setValue(nil)
          } else {
            legacySessionIDs = []
          }
          let markerURL = url.deletingLastPathComponent().appending(component: Self.legacySuggestionsMarkerName)
          let shouldWipeLegacy: Bool
          if !legacyWipeInFlight.value, !FileManager.default.fileExists(atPath: markerURL.path) {
            legacyWipeInFlight.setValue(true)
            shouldWipeLegacy = true
          } else {
            shouldWipeLegacy = false
          }
          Task.detached(priority: .utility) {
            guard shouldWipeLegacy else {
              await removeServerSuggestions(serverKey, legacySessionIDs)
              return
            }
            if await removeAllSuggestions() {
              queue.async {
                Self.writeLegacySuggestionsMarker(at: markerURL)
                legacyWipeInFlight.setValue(false)
              }
            } else {
              queue.async { legacyWipeInFlight.setValue(false) }
              await removeServerSuggestions(serverKey, legacySessionIDs)
            }
          }
        }
      },
      donateSuggestion: { serverID, sessionID, title in
        Task.detached(priority: .utility) {
          await ShareSuggestion.donate(serverKey: ShareConversation.serverKey(for: serverID), sessionID: sessionID, title: title)
        }
      },
      removeSuggestions: { serverID, sessionIDs in
        Task.detached(priority: .utility) {
          await ShareSuggestion.remove(serverKey: ShareConversation.serverKey(for: serverID), sessionIDs: sessionIDs)
        }
      },
      syncDictation: { enabled in
        queue.async {
          ShareDictationSettings.sync(enabled)
#if DEBUG
          ShareDictationSettings.syncLabScriptFromEnvironment()
#endif
        }
      }
    )
  }

  private static func writeLegacySuggestionsMarker(at url: URL) {
    guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) else { return }
    do {
      try ProtectedFile.write(Data(), to: url)
    } catch {
      AppLog.app.error("Couldn’t write share suggestions marker")
    }
  }

  static let testValue = Self(
    consume: { [] },
    publishTargets: { _ in },
    publishCredentials: { _, _ in },
    removeTargets: { _ in }
  )
}

nonisolated extension ShareCredentials {
  /// Writes `credentials` unless the item already holds them. With
  /// `keepsCallback` and no callback, the server's last one stays.
  static func publish(_ credentials: ShareCredentials, to store: ShareCredentialStore, keepsCallback: Bool = true) {
    let stored = store.load()
    var credentials = credentials
    if keepsCallback, credentials.callbackURL == nil, let stored, stored.serverID == credentials.serverID {
      credentials.callbackURL = stored.callbackURL
    }
    guard stored != credentials || store.needsMigration(credentials.serverID) else { return }
    store.save(credentials)
  }
}

nonisolated extension DependencyValues {
  var shareInbox: ShareInboxClient {
    get { self[ShareInboxClient.self] }
    set { self[ShareInboxClient.self] = newValue }
  }
}

/// What a share adds to one composer.
nonisolated struct SharedComposerDraft: Equatable, Sendable {
  var text = ""
  /// Whether the draft's leading text came from a Send Later share. Kept
  /// independently of `send` (its retry IDs) and of whether the composer
  /// can send automatically yet.
  var isSharedPrompt = false
  var attachments: [OpenCodeOutgoingAttachment] = []
  /// Staged non-image files; they upload once the composer absorbs them.
  var files: [ComposerStagedFile] = []
  /// Composer files parked when leaving a session in-process.
  var parkedFiles: [ComposerFileAttachment] = []
  var location: SharedLocation?
  var chips: [ComposerAutocompleteChip] = []
  var quotes: [ComposerQuote] = []
  /// Where a New Session draft should start.
  var projectID: String?
  /// Continue in OpenCode: the composer takes the keyboard when it opens.
  var focusesComposer = false
  /// Send Later: sent as soon as the composer has it (unless something was
  /// already typed there), under the share sheet's message ID when it tried.
  var send: Send?
  /// Continuation the incoming dictation joins onto its draft prefix.
  var continuing: String?

  struct Send: Equatable, Sendable {
    var messageID: String?
    /// A New Session the share sheet may already have created.
    var sessionID: String?
  }

  init(
    text: String = "",
    isSharedPrompt: Bool = false,
    attachments: [OpenCodeOutgoingAttachment] = [],
    files: [ComposerStagedFile] = [],
    parkedFiles: [ComposerFileAttachment] = [],
    location: SharedLocation? = nil,
    chips: [ComposerAutocompleteChip] = [],
    quotes: [ComposerQuote] = [],
    projectID: String? = nil,
    continuing: String? = nil
  ) {
    self.text = text
    self.isSharedPrompt = isSharedPrompt && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    self.attachments = attachments
    self.files = files
    self.parkedFiles = parkedFiles
    self.location = location
    self.chips = chips
    self.quotes = quotes
    self.projectID = projectID
    self.continuing = continuing
  }

  init(_ share: ReceivedShare, projectID: String?) {
    text = share.handoff.text.trimmingCharacters(in: .whitespacesAndNewlines)
    attachments = share.images.map { OpenCodeOutgoingAttachment(id: $0.id, data: $0.data, mime: $0.mime) }
    files = share.files
    self.projectID = projectID
    switch share.handoff.resolvedDelivery {
    case .draft: break
    case .openInComposer: focusesComposer = true
    case .send:
      send = Send(messageID: share.handoff.messageID, sessionID: share.handoff.newSessionID)
      isSharedPrompt = !text.isEmpty
    }
  }

  mutating func append(_ other: Self) {
    // Shares for one composer join into one message. Send Later shares
    // still send (without the IDs either tried: they're one message now),
    // but never with a draft that waited beside them, which stays a draft
    // with the keyboard up.
    let wasEmpty = isEmpty
    let hadLeadingText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let sending = send != nil || other.send != nil
    let allSend = (wasEmpty || send != nil) && (other.isEmpty || other.send != nil)
    if let continuing = other.continuing,
       text == continuing
         || (continuing.hasSuffix(" ") && text == String(continuing.dropLast())) {
      text = continuing + other.text
    } else {
      text = Self.joined(text, other.text)
    }
    // The draft's leading text keeps its origin: an earlier draft's words
    // win, while a share that supplies the first text supplies its origin.
    // Only text can carry an origin; an image-only share cannot.
    if !hadLeadingText {
      isSharedPrompt = other.isSharedPrompt && !other.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    attachments.append(contentsOf: other.attachments)
    files.append(contentsOf: other.files)
    parkedFiles.append(contentsOf: other.parkedFiles)
    location = other.location ?? location
    chips.appendUnique(other.chips)
    quotes.append(contentsOf: other.quotes)
    projectID = other.projectID ?? projectID
    focusesComposer = focusesComposer || other.focusesComposer
    continuing = nil
    send = !sending || !allSend ? nil : wasEmpty ? other.send : Send()
    if sending, send == nil { focusesComposer = true }
  }

  var isEmpty: Bool {
    text.isEmpty && attachments.isEmpty && files.isEmpty && parkedFiles.isEmpty && location == nil && quotes.isEmpty
  }

  static func joined(_ first: String, _ second: String) -> String {
    if first.isEmpty { return second }
    if second.isEmpty { return first }
    return first + "\n\n" + second
  }
}

nonisolated private extension [ComposerAutocompleteChip] {
  mutating func appendUnique(_ other: [ComposerAutocompleteChip]) {
    for chip in other where !contains(where: { $0.id == chip.id }) {
      append(chip)
    }
  }
}

nonisolated enum SharedDraftTarget: Hashable, Sendable {
  case session(String)
  case newSession

  init(sessionID: String?) {
    self = sessionID.map(Self.session) ?? .newSession
  }

  var sessionID: String? {
    switch self {
    case let .session(id): id
    case .newSession: nil
    }
  }
}

extension SessionFeature.State {
  /// Shared text follows whatever is already typed; images join the tray.
  /// Files join as uploads that `queuedUploadsStarted` sets going.
  mutating func absorb(_ shared: SharedComposerDraft) {
    // Send Later sends only what it brought: a composer already holding
    // words, files or a recording keeps the share as a draft beside them.
    let takesEmptyComposer = !hasPromptContent && !hasLiveDictation && parkedComposer == nil
    let newFiles = shared.parkedFiles.map { file -> ComposerFileAttachment in
      guard file.isUploading else { return file }
      var interrupted = file
      interrupted.status = .failed("Couldn’t upload")
      return interrupted
    } + shared.files.map { ComposerFileAttachment($0) }
    if var parked = parkedComposer {
      // The bar answers a request: what was shared waits with the message.
      // It still inherits a Send Later share's origin when it supplies the
      // parked draft's first text, so undocking and sending never turns the
      // shared words into a slash command; an existing draft keeps its own
      // destination (a /btw composer stays private).
      let hadLeadingText = !parked.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      parked.text = SharedComposerDraft.joined(parked.text, shared.text)
      parked.attachments.append(contentsOf: shared.attachments)
      parked.files.append(contentsOf: newFiles)
      parked.location = shared.location ?? parked.location
      parked.chips.appendUnique(shared.chips)
      parked.quotes.append(contentsOf: shared.quotes)
      if !hadLeadingText {
        parked.isSharedPrompt = shared.isSharedPrompt && !shared.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }
      parkedComposer = parked
    } else {
      let hadLeadingText = !composerWithoutDictation.text
        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      if hasLiveDictation {
        rebaseDictation(onto: SharedComposerDraft.joined(composerWithoutDictation.text, shared.text))
      } else {
        draft = SharedComposerDraft.joined(draft, shared.text)
      }
      pendingAttachments.append(contentsOf: shared.attachments)
      pendingFiles.append(contentsOf: newFiles)
      pendingLocation = shared.location ?? pendingLocation
      autocomplete.chips.appendUnique(shared.chips)
      pendingQuotes.append(contentsOf: shared.quotes)
      // Only a share that supplies the composer's first text owns its prompt
      // origin; one joining an existing draft keeps that draft's destination.
      // An image-only share supplies no text, so it cannot own an origin.
      if !hadLeadingText {
        isSharedPrompt = shared.isSharedPrompt && !shared.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }
    }
    clearEditedUndoDraft()
    unstartedUploadIDs.append(contentsOf: shared.files.map(\.id))
    if shared.focusesComposer || (shared.send != nil && !takesEmptyComposer) { composerFocusRequest += 1 }
    // Only a Send Later share that takes the empty live composer sends
    // itself. Origin (isSharedPrompt) is inherited independently above.
    if let send = shared.send, takesEmptyComposer {
      sharedSend = send
    }
  }
}

extension HomeFeature.State {
  /// A deleted session's items start a new session in the same project.
  func resolvedShareTarget(_ target: ShareHandoff.Target) -> (target: SharedDraftTarget, projectID: String?) {
    switch target {
    case let .session(id, projectID):
      sessions.contains(where: { $0.id == id }) ? (.session(id), nil) : (.newSession, projectID)
    case let .newSession(projectID):
      (.newSession, projectID)
    }
  }

  /// What the share sheet offers (`targets()`), and its cheap change-detection
  /// key: arrays compare by COW buffer identity first so routine actions
  /// short-circuit in O(1), and ignore `viewedMilliseconds` /
  /// `idleMilliseconds` mutations during Catch Up.
  var shareTargetsPublication: ShareTargetsPublication {
    ShareTargetsPublication(
      hasConnected: hasConnected,
      server: server,
      sessions: sessions,
      projects: projects,
      pinnedSessionKeys: pinnedSessionKeys,
      lastViewedSessionID: catchUp == nil ? sessionDetail?.session?.id : (catchUp?.returnSessionID ?? lastViewedSessionIDs[server.persistenceID]),
      draftProject: catchUp == nil && sessionDetail?.isDraft == true ? sessionDetail?.draftProject : nil
    )
  }
}

nonisolated struct ShareTargetsPublication: Equatable, Sendable {
  var hasConnected: Bool
  /// The server itself, not its derived ID and name: both are built from
  /// its addresses, which costs more than comparing it.
  var server: OpenCodeServer
  var sessions: [OpenCodeSession]
  var projects: [OpenCodeProject]
  var pinnedSessionKeys: [String]
  var lastViewedSessionID: String?
  var draftProject: OpenCodeProject?

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.hasConnected == rhs.hasConnected
      && (lhs.server == rhs.server
        || (lhs.server.persistenceID == rhs.server.persistenceID && lhs.server.displayName == rhs.server.displayName))
      && lhs.lastViewedSessionID == rhs.lastViewedSessionID
      && lhs.draftProject == rhs.draftProject
      && lhs.pinnedSessionKeys == rhs.pinnedSessionKeys
      && lhs.projects == rhs.projects
      && lhs.sessions.hasSameDirectoryMetadata(as: rhs.sessions)
  }

  /// Pinned and recent sessions in drawer order, without the drawer's search.
  func targets() -> ShareTargets {
    let projectsByID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    func target(_ session: OpenCodeSession) -> ShareTargets.Session {
      .init(
        id: session.id,
        title: session.title,
        projectID: session.projectID,
        projectName: projectsByID[session.projectID]?.name ?? URL(filePath: session.directory).lastPathComponent,
        directory: session.directory
      )
    }
    let serverID = server.persistenceID
    func sessionKey(_ id: String) -> String { "\(serverID)|\(id)" }
    let sessions = sessions.filter { !$0.isArchived }
    let keys = pinnedSessionKeys
    let pinnedSet = keys.isEmpty ? Set<String>() : Set(keys)
    let indexed = pinnedSet.isEmpty ? [:] : Dictionary(sessions.map { (sessionKey($0.id), $0) }, uniquingKeysWith: { first, _ in first })
    let pinned = keys.compactMap { indexed[$0] }
    let recents = (pinnedSet.isEmpty ? sessions : sessions.filter { !pinnedSet.contains(sessionKey($0.id)) })
      .sorted { $0.updatedAt > $1.updatedAt }
      .prefix(ShareTargets.maximumRecents)
    let sortedProjects = projects.byRecency(of: sessions)
    var offered: [ShareTargets.Project] = []
    for project in [draftProject].compactMap({ $0 }) + sortedProjects
    where !offered.contains(where: { $0.id == project.id }) && offered.count < ShareTargets.maximumProjects {
      offered.append(.init(id: project.id, name: project.name, directory: project.directory))
    }
    return ShareTargets(
      serverID: serverID,
      serverName: server.displayName,
      lastViewedSessionID: lastViewedSessionID,
      newSessionProject: offered.first,
      pinned: pinned.map(target),
      recents: recents.map(target),
      projects: offered
    )
  }
}
