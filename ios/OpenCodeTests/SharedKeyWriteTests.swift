import ComposableArchitecture
import Foundation
import Observation
import Sharing
import Synchronization
import Testing
@testable import OpenCode

/// The phone-local keys a tap, a stream settlement or One Picker writes are
/// encoded and saved off the main thread, and an unchanged value writes
/// nothing: every `withLock` notifies each reader and saves, equal or not.
@MainActor
struct SharedKeyWriteTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  private func session(_ id: String) -> OpenCodeSession {
    OpenCodeSession(id: id, title: id, projectID: "p", directory: "/project", updatedAt: Date(timeIntervalSince1970: 10))
  }

  // MARK: Off the main thread

  @Test func hotKeysWriteOffTheMainThread() async {
    let writes = BackgroundFileWrites.liveValue
    let mainBefore = writes.counts().onMain
    var watermarks = SessionSeenWatermarks()
    watermarks.set(SessionSeenWatermark(itemID: "m1"), for: "s|a")
    await expectBackgroundWrite(.sessionSeenWatermarks, "session-seen-watermarks.json", watermarks)
    await expectBackgroundWrite(.lastViewedSessionIDs, "last-viewed-sessions.json", ["s": "a"])
    await expectBackgroundWrite(.modelVariants, "model-variants.json", ["m": "high"])
    await expectBackgroundWrite(.recentModelIDs, "recent-models.json", ["m", "n"])
    await expectBackgroundWrite(.pinnedSessionKeys, "followed-sessions.json", ["s|a"])
    await expectBackgroundWrite(.mutedSessionKeys, "muted-sessions.json", ["s|a"])
    await expectBackgroundWrite(.hiddenSessionKeys, "hidden-sessions.json", ["s|b"])
    let names = ModelDisplayNames(models: [OpenCodeModel(modelID: "m", providerID: "p", name: "Model M")])
    await expectBackgroundWrite(.modelDisplayNamesByServer, "model-display-names.json", ["s": names])
    #expect(writes.counts().onMain == mainBefore, "No write ran on the main thread")
  }

  /// The same file and JSON as before: nothing on disk mid-change, a fresh
  /// load reads the value waiting, and a flush (leaving the foreground)
  /// writes it.
  private func expectBackgroundWrite<K: SharedKey>(
    _ makeKey: @autoclosure () -> K.Default,
    _ file: String,
    _ newValue: K.Value,
    sourceLocation: SourceLocation = #_sourceLocation
  ) async where K.Value: Codable & Equatable & Sendable {
    let url = URL.documentsDirectory.appending(component: file)
    await withDependencies {
      $0.defaultFileStorage = .inMemory
    } operation: {
      // Made here, so it saves to this storage.
      let key = makeKey()
      @Shared(key) var value
      $value.withLock { $0 = newValue }
      #expect(Self.stored(url, K.Value.self) == nil, "\(file): nothing written mid-change", sourceLocation: sourceLocation)
      #expect(Self.loaded(key) == newValue, "\(file): a fresh load reads the value waiting", sourceLocation: sourceLocation)
      await BackgroundFileWrites.liveValue.flush()
      #expect(Self.stored(url, K.Value.self) == newValue, "\(file): on disk after a flush", sourceLocation: sourceLocation)
    }
  }

  private static func stored<Value: Codable & Sendable>(_ url: URL, _: Value.Type) -> Value? {
    let key: FileStorageKey<Value> = .fileStorage(url)
    return loaded(key)
  }

  private static func loaded<Key: SharedReaderKey>(_ key: Key) -> Key.Value? {
    let value = Mutex<Key.Value?>(nil)
    key.load(context: .userInitiated, continuation: LoadContinuation("SharedKeyWriteTests") { result in
      if case let .success(.some(loaded)) = result { value.withLock { $0 = loaded } }
    })
    return value.withLock { $0 }
  }

  // MARK: Unchanged values write nothing

  /// Tapping the open session's row again leaves the remembered session
  /// alone; tapping another one saves it once.
  @Test func retappingTheOpenSessionSavesNothing() async {
    let open = session("open")
    let other = session("other")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [open, other], activeSessionIDs: []))
    state.sessionDetail = SessionFeature.State(server: server, session: open, cachedItems: [])
    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = open.id }
    // The reducer alone: its effects (transcript reads) never run.
    let home = HomeFeature()

    let retapped = await notifies({ _ = state.lastViewedSessionIDs }) {
      _ = home.reduce(into: &state, action: .sessionTapped(open.id))
    }
    #expect(!retapped)
    let switched = await notifies({ _ = state.lastViewedSessionIDs }) {
      _ = home.reduce(into: &state, action: .sessionTapped(other.id))
    }
    #expect(switched)
    #expect(state.lastViewedSessionIDs[server.persistenceID] == other.id)
  }

  /// Launching into a draft with nothing remembered writes nothing before
  /// the first frame; a remembered session that's gone is forgotten.
  @Test func restoringADraftForgetsOnlyWhatWasRemembered() async {
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [], activeSessionIDs: []))
    let quiet = await notifies({ _ = state.lastViewedSessionIDs }) { state.restoreInitialSession() }
    #expect(!quiet)
    #expect(state.sessionDetail?.isDraft == true)

    state.$lastViewedSessionIDs.withLock { $0[server.persistenceID] = "gone" }
    let forgot = await notifies({ _ = state.lastViewedSessionIDs }) { state.restoreInitialSession() }
    #expect(forgot)
    #expect(state.lastViewedSessionIDs[server.persistenceID] == nil)
  }

  /// A deleted session that was never pinned, muted or hidden leaves those
  /// lists unwritten; one that was is taken off each.
  @Test func purgingASessionOnlyWritesTheListsItWasOn() async {
    let plain = session("plain")
    let kept = session("kept")
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [plain, kept], activeSessionIDs: []))
    let keptKey = state.sessionKey(kept.id)
    let lists = { [state] in
      _ = state.pinnedSessionKeys
      _ = state.mutedSessionKeys
      _ = state.hiddenSessionKeys
    }
    let untouched = await notifies(lists) { state.purgeSession(plain.id) }
    #expect(!untouched)

    state.$pinnedSessionKeys.withLock { $0 = [keptKey] }
    state.$mutedSessionKeys.withLock { $0 = [keptKey] }
    state.$hiddenSessionKeys.withLock { $0 = [keptKey] }
    let cleared = await notifies(lists) { state.purgeSession(kept.id) }
    #expect(cleared)
    #expect(state.pinnedSessionKeys.isEmpty && state.mutedSessionKeys.isEmpty && state.hiddenSessionKeys.isEmpty)
  }

  // MARK: CachedTranscriptSnapshots

  @Test func cachedTranscriptTouchClearsEmptyPriorityAndIgnoresEqualMetadata() {
    let t0 = Date(timeIntervalSince1970: 1_000)
    let pinned = CachedTranscriptSnapshots.Priority(isPinned: true)
    let entry = CachedTranscriptSnapshots.Entry(
      serverID: "srv",
      sessionID: "s1",
      updatedAt: t0,
      items: [],
      lastAccessedAt: t0,
      priority: pinned
    )
    var cache = CachedTranscriptSnapshots()
    cache.upsertEntries(for: "srv", with: [entry], now: t0)

    let didTouchSamePriority = cache.touch(serverID: "srv", sessionID: "s1", priority: pinned, at: t0)
    #expect(!didTouchSamePriority)
    #expect(cache.entries.first?.priority == pinned)

    let didTouchNilWhilePinned = cache.touch(serverID: "srv", sessionID: "s1", priority: nil, at: t0)
    #expect(!didTouchNilWhilePinned)
    #expect(cache.entries.first?.priority == pinned)

    let didClearPriority = cache.touch(serverID: "srv", sessionID: "s1", priority: CachedTranscriptSnapshots.Priority(), at: t0)
    #expect(didClearPriority)
    #expect(cache.entries.first?.priority == nil)
    #expect(cache.entries.first?.lastAccessedAt == t0)

    let didTouchEmptyAgain = cache.touch(serverID: "srv", sessionID: "s1", priority: CachedTranscriptSnapshots.Priority(), at: t0)
    #expect(!didTouchEmptyAgain)
    let didTouchNilWhenCleared = cache.touch(serverID: "srv", sessionID: "s1", priority: nil, at: t0)
    #expect(!didTouchNilWhenCleared)
    #expect(cache.entries.first?.priority == nil)
  }

  @Test func cachedTranscriptUpsertAndReplaceResetOnVersionMismatch() {
    let t0 = Date(timeIntervalSince1970: 1_000)
    let mismatchVersion = CachedTranscriptSnapshots.currentVersion + 1
    let staleSame = CachedTranscriptSnapshots.Entry(serverID: "srv-a", sessionID: "stale-a", updatedAt: t0, items: [])
    let staleOther = CachedTranscriptSnapshots.Entry(serverID: "srv-b", sessionID: "stale-b", updatedAt: t0, items: [])
    let fresh = CachedTranscriptSnapshots.Entry(serverID: "srv-a", sessionID: "fresh-a", updatedAt: t0, items: [])

    var upserted = CachedTranscriptSnapshots(version: mismatchVersion, entries: [staleSame, staleOther])
    let didUpsert = upserted.upsertEntries(for: "srv-a", with: [fresh], now: t0)
    #expect(didUpsert)
    #expect(upserted.version == CachedTranscriptSnapshots.currentVersion)
    #expect(upserted.entries == [fresh])

    var upsertedEmpty = CachedTranscriptSnapshots(version: mismatchVersion, entries: [staleSame])
    let didResetEmpty = upsertedEmpty.upsertEntries(for: "srv-a", with: [], now: t0)
    #expect(didResetEmpty)
    #expect(upsertedEmpty.version == CachedTranscriptSnapshots.currentVersion)
    #expect(upsertedEmpty.entries.isEmpty)

    var replaced = CachedTranscriptSnapshots(version: mismatchVersion, entries: [staleSame, staleOther])
    replaced.replaceEntries(for: "srv-a", with: [fresh], now: t0)
    #expect(replaced.version == CachedTranscriptSnapshots.currentVersion)
    #expect(replaced.entries == [fresh])
  }

  /// Whether anything `read` touches changed while `body` ran.
  private func notifies(_ read: @escaping () -> Void, during body: () async -> Void) async -> Bool {
    let changed = Mutex(false)
    withObservationTracking(read) { changed.withLock { $0 = true } }
    await body()
    return changed.withLock { $0 }
  }
}
