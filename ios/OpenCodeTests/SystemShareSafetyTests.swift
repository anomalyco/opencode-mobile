import ComposableArchitecture
import Foundation
import Intents
import Testing
@testable import OpenCode

nonisolated private let testServer = OpenCodeServer(
  url: "http://studio.tail1234.ts.net:4096",
  username: "opencode",
  password: "secret"
)

nonisolated private let otherTestServer = OpenCodeServer(
  url: "http://mini.tail1234.ts.net:4096",
  username: "opencode",
  password: "other"
)

nonisolated private struct ServerSuggestionRemoval: Equatable, Sendable {
  var serverKey: String
  var sessionIDs: [String]
}

struct SystemShareSafetyTests {
  private func makeTempDirectory(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appending(component: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func isExcludedFromBackup(_ url: URL) throws -> Bool? {
    var target = url
    target.removeAllCachedResourceValues()
    return try target.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while !condition(), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  @Test func shareTargetsWriteExcludesOutputFileFromBackupWithoutExcludingExistingParent() throws {
    let parent = try makeTempDirectory("share-targets-backup")
    defer { try? FileManager.default.removeItem(at: parent) }
    let fileURL = parent.appending(component: "share-targets.json")
    let targets = ShareTargets(
      serverID: testServer.persistenceID,
      serverName: "Studio",
      lastViewedSessionID: "ses_1",
      newSessionProject: nil,
      pinned: [],
      recents: []
    )

    #expect(targets.write(to: fileURL))
    #expect(try isExcludedFromBackup(fileURL) == true)
    #expect(try isExcludedFromBackup(parent) != true)
    #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == ["share-targets.json"])
  }

  @Test func protectedFileWriteDoesNotPublishWhenBackupExclusionFails() throws {
    let dir = try makeTempDirectory("protected-file-atomic")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fileURL = dir.appending(component: "share-targets.json")

    #expect(throws: CocoaError.self) {
      try ProtectedFile.write(Data("secret".utf8), to: fileURL) { _ in
        throw CocoaError(.fileWriteUnknown)
      }
    }
    #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)

    try Data("old".utf8).write(to: fileURL)
    #expect(throws: CocoaError.self) {
      try ProtectedFile.write(Data("new".utf8), to: fileURL) { _ in
        throw CocoaError(.fileWriteUnknown)
      }
    }
    #expect(try Data(contentsOf: fileURL) == Data("old".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["share-targets.json"])

    try ProtectedFile.write(Data("new".utf8), to: fileURL)
    #expect(try Data(contentsOf: fileURL) == Data("new".utf8))
    #expect(try isExcludedFromBackup(fileURL) == true)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["share-targets.json"])
  }

  @Test func shareHandoffSaveExcludesRootAndShareDirectoryFromBackup() throws {
    let container = try makeTempDirectory("share-handoff-backup")
    defer { try? FileManager.default.removeItem(at: container) }
    let root = container.appending(component: "Shares", directoryHint: .isDirectory)
    let store = ShareHandoffStore(root: root)
    let handoff = ShareHandoff(
      id: UUID(),
      createdAt: Date(timeIntervalSince1970: 1_800_000_000),
      serverID: testServer.persistenceID,
      target: .newSession(projectID: nil),
      text: "Hello"
    )

    try store.save(handoff, images: [])

    let shareDir = root.appending(component: handoff.id.uuidString, directoryHint: .isDirectory)
    #expect(try isExcludedFromBackup(root) == true)
    #expect(try isExcludedFromBackup(shareDir) == true)
    #expect(try isExcludedFromBackup(container) != true)
  }

  @Test func sessionDirectoryWriteReturnsStatusAndExcludesFromBackup() throws {
    let container = try makeTempDirectory("session-dir-backup")
    defer { try? FileManager.default.removeItem(at: container) }
    var directory = SessionDirectory()
    directory.publish(.init(
      key: SessionDirectory.serverKey(for: testServer.persistenceID),
      name: "Studio",
      lastViewedSessionID: "ses_1",
      pinnedIDs: [],
      sessions: [.init(id: "ses_1", title: "One", projectID: "prj_1", projectName: "app")],
      projects: []
    ))

    let existingParentFile = container.appending(component: "system-sessions.json")
    #expect(directory.write(to: existingParentFile))
    #expect(SessionDirectory.load(from: existingParentFile) == directory)
    #expect(try isExcludedFromBackup(existingParentFile) == true)
    #expect(try isExcludedFromBackup(container) != true)
    #expect(try FileManager.default.contentsOfDirectory(atPath: container.path) == ["system-sessions.json"])

    let createdParent = container.appending(component: "Nested", directoryHint: .isDirectory)
    let nestedFile = createdParent.appending(component: "system-sessions.json")
    #expect(directory.write(to: nestedFile))
    #expect(try isExcludedFromBackup(createdParent) == true)
    #expect(try isExcludedFromBackup(nestedFile) == true)

    let blockingFile = container.appending(component: "not-a-directory")
    try Data("x".utf8).write(to: blockingFile)
    let unwritable = blockingFile.appending(component: "system-sessions.json")
    #expect(!directory.write(to: unwritable))
  }

  @Test func expiredAndMismatchedSharesDoNotOrphanStagedFiles() throws {
    let base = try makeTempDirectory("share-orphan")
    defer { try? FileManager.default.removeItem(at: base) }
    let root = base.appending(component: "Shares", directoryHint: .isDirectory)
    let filesDirectory = base.appending(component: "ComposerFiles", directoryHint: .isDirectory)
    let source = base.appending(component: "report.pdf")
    try Data("%PDF-1.4".utf8).write(to: source)
    let store = ShareHandoffStore(root: root)
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    let expired = ShareHandoff(
      id: UUID(),
      createdAt: now.addingTimeInterval(-ShareHandoffStore.maximumAge - 1),
      serverID: testServer.persistenceID,
      target: .newSession(projectID: nil),
      text: "Old",
      images: [.init(id: UUID(), fileName: "img.jpg", mime: "image/jpeg")],
      files: [.init(id: UUID(), fileName: "file-0.pdf", name: "report.pdf", mime: "application/pdf")]
    )
    try store.save(expired, images: [Data([1, 2])], files: [source])

    let mismatchedID = UUID()
    let mismatched = ShareHandoff(
      id: mismatchedID,
      createdAt: now,
      serverID: testServer.persistenceID,
      target: .newSession(projectID: nil),
      text: "Wrong folder",
      images: [.init(id: UUID(), fileName: "img.jpg", mime: "image/jpeg")],
      files: [.init(id: UUID(), fileName: "file-0.pdf", name: "report.pdf", mime: "application/pdf")]
    )
    try store.save(mismatched, images: [Data([3, 4])], files: [source])
    try FileManager.default.moveItem(
      at: root.appending(component: mismatchedID.uuidString, directoryHint: .isDirectory),
      to: root.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    )

    #expect(store.consumeAll(now: now, filesDirectory: filesDirectory).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: filesDirectory.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  @Test func copiedShareFileMatchesCompleteFileProtection() throws {
    let base = try makeTempDirectory("share-protection")
    defer { try? FileManager.default.removeItem(at: base) }
    let root = base.appending(component: "Shares", directoryHint: .isDirectory)
    let sourceDir = base.appending(component: "Source", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
    let source = sourceDir.appending(component: "notes.pdf")
    try Data("secret-pdf".utf8).write(to: source)
    let store = ShareHandoffStore(root: root)
    let handoff = ShareHandoff(
      id: UUID(),
      createdAt: Date(timeIntervalSince1970: 1_800_000_000),
      serverID: testServer.persistenceID,
      target: .newSession(projectID: nil),
      text: "",
      files: [.init(id: UUID(), fileName: "file-0.pdf", name: "notes.pdf", mime: "application/pdf")]
    )

    try store.save(handoff, images: [], files: [source])

    let shareDir = root.appending(component: handoff.id.uuidString, directoryHint: .isDirectory)
    let copied = shareDir.appending(component: "file-0.pdf")
    let manifest = shareDir.appending(component: "share.json")
    let fileManager = FileManager.default
    let manifestProtection = try fileManager.attributesOfItem(atPath: manifest.path)[.protectionKey] as? FileProtectionType
    let copiedProtection = try fileManager.attributesOfItem(atPath: copied.path)[.protectionKey] as? FileProtectionType
    let dirProtection = try fileManager.attributesOfItem(atPath: shareDir.path)[.protectionKey] as? FileProtectionType
    #expect(copiedProtection == manifestProtection)
    #expect(dirProtection == manifestProtection)
    #if !targetEnvironment(simulator)
    #expect(copiedProtection == .complete)
    #expect(dirProtection == .complete)
    #endif
  }

  @Test func shareSuggestionInteractionUsesConversationIDAndServerGroup() throws {
    let serverKey = ShareConversation.serverKey(for: testServer.persistenceID)
    let conversationID = ShareConversation.identifier(serverKey: serverKey, sessionID: "ses_1234")

    let interaction = ShareSuggestion.makeInteraction(
      serverKey: serverKey,
      sessionID: "ses_1234",
      title: "Fix share suggestions"
    )

    #expect(interaction.identifier == conversationID)
    #expect(interaction.groupIdentifier == serverKey)
    #expect(interaction.direction == .outgoing)
    let intent = try #require(interaction.intent as? INSendMessageIntent)
    #expect(intent.conversationIdentifier == conversationID)
  }

  @Test func shareInboxWipesLegacySuggestionsOnceThenTargetsSingleServer() async throws {
    let dir = try makeTempDirectory("share-suggestions-v2")
    defer { try? FileManager.default.removeItem(at: dir) }
    let targetsURL = dir.appending(component: "share-targets.json")
    let markerURL = dir.appending(component: ShareInboxClient.legacySuggestionsMarkerName)
    let targets = ShareTargets(
      serverID: testServer.persistenceID,
      serverName: "Studio",
      lastViewedSessionID: "ses_1",
      newSessionProject: nil,
      pinned: [],
      recents: [.init(id: "ses_1", title: "One", projectID: "prj_1", projectName: "app")]
    )
    #expect(targets.write(to: targetsURL))

    let shouldSucceed = LockIsolated(false)
    let wipeAttempts = LockIsolated(0)
    let removals = LockIsolated<[ServerSuggestionRemoval]>([])
    let queue = DispatchQueue(label: "share-suggestions-test")
    let makeInbox: () -> ShareInboxClient = {
      ShareInboxClient.live(
        credentials: .inMemory(),
        queue: queue,
        targetsURL: targetsURL,
        removeAllSuggestions: {
          wipeAttempts.withValue { $0 += 1 }
          return shouldSucceed.value
        },
        removeServerSuggestions: { serverKey, sessionIDs in
          removals.withValue { $0.append(.init(serverKey: serverKey, sessionIDs: sessionIDs)) }
        }
      )
    }

    let activeKey = ShareConversation.serverKey(for: testServer.persistenceID)
    let inactiveKey = ShareConversation.serverKey(for: otherTestServer.persistenceID)
    let inbox = makeInbox()

    // Failed deleteAll leaves no marker and falls back to scoped removal.
    inbox.removeTargets(otherTestServer.persistenceID)
    try await waitUntil { removals.value.count == 1 }
    queue.sync {}
    #expect(wipeAttempts.value == 1)
    #expect(removals.value == [.init(serverKey: inactiveKey, sessionIDs: [])])
    #expect(!FileManager.default.fileExists(atPath: markerURL.path))
    #expect(ShareTargets.load(from: targetsURL)?.serverID == testServer.persistenceID)

    // Succeeding deleteAll writes an excluded marker once (even for an inactive server).
    shouldSucceed.setValue(true)
    inbox.removeTargets(otherTestServer.persistenceID)
    try await waitUntil { FileManager.default.fileExists(atPath: markerURL.path) }
    queue.sync {}
    #expect(wipeAttempts.value == 2)
    #expect(removals.value.count == 1)
    #expect(try isExcludedFromBackup(markerURL) == true)
    #expect(try isExcludedFromBackup(dir) != true)

    // Later removals stay scoped to the deleted server and its known sessions.
    inbox.removeTargets(testServer.persistenceID)
    try await waitUntil { removals.value.count == 2 }
    queue.sync {}
    #expect(wipeAttempts.value == 2)
    #expect(removals.value.last == .init(serverKey: activeKey, sessionIDs: ["ses_1"]))
    #expect(ShareTargets.load(from: targetsURL) == nil)

    // A fresh client honors the persisted marker across launches.
    let reloaded = makeInbox()
    reloaded.removeTargets(otherTestServer.persistenceID)
    try await waitUntil { removals.value.count == 3 }
    queue.sync {}
    #expect(wipeAttempts.value == 2)
    #expect(removals.value.last == .init(serverKey: inactiveKey, sessionIDs: []))
  }

  @Test func shareCredentialsMigrationStaysReadOnlyOnLoadAndPersistsOnPublish() throws {
    let raw = KeychainStorage.inMemory()
    let store = ShareCredentialStore.backed(by: raw)
    var legacy = ShareCredentials(server: testServer)
    legacy.version = 1
    var legacyJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
    legacyJSON["callbackURL"] = "https://relay.example/v1/notify/sealed"
    let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
    raw.set(legacyData, for: "server")

    let loaded = try #require(store.load())
    #expect(loaded.version == ShareCredentials.currentVersion)
    #expect(loaded.server == testServer)
    #expect(raw.data(for: "server") == legacyData)

    store.remove()
    #expect(raw.data(for: "server") == nil)
    #expect(store.load() == nil)

    // Publishing identical v2 credentials (no callback) persists the scrubbed v2 record once.
    raw.set(legacyData, for: "server")
    let writes = LockIsolated(0)
    var countingStore = store
    let baseSave = store.save
    countingStore.save = {
      writes.withValue { $0 += 1 }
      baseSave($0)
    }
    ShareCredentials.publish(ShareCredentials(server: testServer), to: countingStore)
    #expect(writes.value == 1)
    let publishedData = try #require(raw.data(for: "server"))
    let published = try JSONDecoder().decode(ShareCredentials.self, from: publishedData)
    #expect(published.version == 2)
    let publishedJSON = try #require(JSONSerialization.jsonObject(with: publishedData) as? [String: Any])
    #expect(publishedJSON["callbackURL"] == nil)
    #expect(published.server == testServer)

    ShareCredentials.publish(ShareCredentials(server: testServer), to: countingStore)
    #expect(writes.value == 1)

    // Calling remove() between load() and save() does not resurrect a v1 record.
    let rawRace = KeychainStorage.inMemory()
    rawRace.set(legacyData, for: "server")
    let raceBase = ShareCredentialStore.backed(by: rawRace)
    var raceStore = raceBase
    let raceWrites = LockIsolated(0)
    raceStore.load = {
      let value = raceBase.load()
      raceBase.remove()
      return value
    }
    raceStore.save = {
      raceWrites.withValue { $0 += 1 }
      raceBase.save($0)
    }
    ShareCredentials.publish(ShareCredentials(server: testServer), to: raceStore)
    #expect(raceWrites.value == 0)
    #expect(rawRace.data(for: "server") == nil)
  }

  @Test func notificationDestinationValidatesSessionIDViaNotificationCrypto() {
    let key = "https://studio.tail1234.ts.net:4096"
    #expect(NotificationDestination(serverKey: key, sessionID: "ses_1234").isValid)
    #expect(NotificationDestination(serverKey: key, sessionID: "ses_").isValid)
    #expect(NotificationDestination(serverKey: key, sessionID: "ses_" + String(repeating: "a", count: 196)).isValid)
    #expect(NotificationDestination(serverKey: String(repeating: "k", count: 512), sessionID: "ses_1234").isValid)

    #expect(!NotificationDestination(serverKey: key, sessionID: "ses").isValid)
    #expect(!NotificationDestination(serverKey: key, sessionID: "").isValid)
    #expect(!NotificationDestination(serverKey: key, sessionID: "abc_1234").isValid)
    #expect(!NotificationDestination(serverKey: key, sessionID: "ses-1234").isValid)
    #expect(!NotificationDestination(serverKey: key, sessionID: "ses/1234").isValid)
    #expect(!NotificationDestination(serverKey: key, sessionID: "ses 1234").isValid)
    #expect(!NotificationDestination(serverKey: key, sessionID: "ses_" + String(repeating: "a", count: 197)).isValid)
    #expect(!NotificationDestination(serverKey: "", sessionID: "ses_1234").isValid)
    #expect(!NotificationDestination(serverKey: String(repeating: "k", count: 513), sessionID: "ses_1234").isValid)
  }
}
