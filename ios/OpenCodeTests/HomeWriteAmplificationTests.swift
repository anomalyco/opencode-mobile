import Combine
import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Home's caches are written when something in them changes, not on every
/// read that finds nothing new: the transcript cache (up to 4 MB, every
/// server) on the open session's routine refreshes, and the Home snapshot
/// (projects' icons included) on an idle list's refreshes and scene changes.
@MainActor
struct HomeWriteAmplificationTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "")
  private let start = Date(timeIntervalSince1970: 1_800_000_000)

  private func session(_ id: String) -> OpenCodeSession {
    OpenCodeSession(id: id, title: id, projectID: "p", directory: "/project", updatedAt: start)
  }

  /// The open session's watchdog reads it every 20–36 s. Ten reads that
  /// find the same rows schedule no write; one that finds a new row
  /// schedules one and stamps the entry's access time.
  @Test func unchangedReadsOfTheOpenSessionScheduleNoTranscriptCacheWrite() async throws {
    let open = session("open")
    let items: [OpenCodeTranscriptItem] = [.userText(id: "cached", text: "Saved")]
    let base = TranscriptCachePersistence.make(storage: .inMemory())
    let schedules = LockIsolated(0)
    var counted = base
    counted.schedule = { snapshot in
      schedules.withValue { $0 += 1 }
      base.schedule(snapshot)
    }
    // A real clock moving on, unlike the test default (the epoch, which
    // stamps nothing).
    let time = LockIsolated(start)
    try await withDependencies {
      $0.transcriptCachePersistence = counted
      $0.homeSnapshotDate = DateGenerator { time.withValue { $0 = $0.addingTimeInterval(30); return $0 } }
    } operation: {
      @Shared(.cachedTranscriptSnapshots) var cache
      $cache.withLock {
        $0 = CachedTranscriptSnapshots(entries: [
          .init(serverID: server.persistenceID, sessionID: open.id, updatedAt: start, items: items, lastAccessedAt: start),
        ])
      }
      @Shared(.lastViewedSessionIDs) var remembered
      let previous = remembered
      defer { $remembered.withLock { $0 = previous } }
      $remembered.withLock { $0[server.persistenceID] = open.id }

      var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [open], activeSessionIDs: []))
      state.connectionStatus = .connected
      let opened = try #require(state.cachedTranscriptSnapshots.entries.first?.lastAccessedAt)
      #expect(opened > start, "Opening the session stamps its entry")

      let store = TestStore(initialState: state) { HomeFeature() }
      store.exhaustivity = .off(showSkippedAssertions: false)
      let before = schedules.value
      for _ in 0..<10 {
        await store.send(.sessionDetail(.presented(.acceptedTranscriptUpdated(sessionID: open.id, items: items))))
      }
      #expect(schedules.value == before, "Ten unchanged reads schedule no write")
      #expect(store.state.cachedTranscriptSnapshots.entries.first?.lastAccessedAt == opened, "They keep the stamp opening it set")

      let fresh = items + [.userText(id: "fresh", text: "New")]
      await store.send(.sessionDetail(.presented(.acceptedTranscriptUpdated(sessionID: open.id, items: fresh))))
      #expect(schedules.value == before + 1, "A read with a new row writes once")
      let entry = try #require(store.state.cachedTranscriptSnapshots.entries.first)
      #expect(entry.items == fresh)
      #expect(try #require(entry.lastAccessedAt) > opened)
      await store.skipInFlightEffects()
    }
  }

  /// An unchanged list re-stamps at most every `snapshotStampInterval` when
  /// idle or `activeSnapshotStampInterval` when active; any change stamps at once.
  @Test func unchangedIdleSnapshotRestampsOnlyNowAndThen() {
    withDependencies {
      $0.defaultFileStorage = .inMemory
    } operation: {
      let listed = session("s")
      var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [listed], activeSessionIDs: []))
      state.connectionStatus = .connected
      let writes = LockIsolated(0)
      let counting = state.$cachedHomeSnapshots.publisher.dropFirst().sink { _ in writes.withValue { $0 += 1 } }
      defer { counting.cancel() }

      state.persistSnapshot(at: start)
      #expect(writes.value == 1)
      #expect(state.cachedHomeSnapshot?.capturedAt == start)

      // Leaving the app, coming back, Control Center, routine refreshes.
      for second in stride(from: 5.0, to: HomeFeature.snapshotStampInterval, by: 5) {
        state.persistSnapshot(at: start.addingTimeInterval(second))
      }
      #expect(writes.value == 1, "Unchanged and idle within the interval: nothing written")
      #expect(state.cachedHomeSnapshot?.capturedAt == start)

      let later = start.addingTimeInterval(HomeFeature.snapshotStampInterval)
      state.persistSnapshot(at: later)
      #expect(writes.value == 2, "Past the interval, the stamp is renewed")
      #expect(state.cachedHomeSnapshot?.capturedAt == later)

      // A change to active sessions writes immediately; unchanged active calls
      // throttle to `activeSnapshotStampInterval` (well inside the 120 s lifetime).
      state.activeSessionIDs = [listed.id]
      let activeStart = later.addingTimeInterval(1)
      state.persistSnapshot(at: activeStart)
      state.persistSnapshot(at: activeStart.addingTimeInterval(1))
      state.persistSnapshot(at: activeStart.addingTimeInterval(HomeFeature.activeSnapshotStampInterval - 1))
      #expect(writes.value == 3)
      #expect(state.cachedHomeSnapshot?.capturedAt == activeStart)
      let activeRenewed = activeStart.addingTimeInterval(HomeFeature.activeSnapshotStampInterval)
      state.persistSnapshot(at: activeRenewed)
      #expect(writes.value == 4)
      #expect(state.cachedHomeSnapshot?.capturedAt == activeRenewed)

      // Offline, the last live stamp stays.
      state.activeSessionIDs = []
      state.connectionStatus = .reconnecting
      state.persistSnapshot(at: later.addingTimeInterval(100))
      #expect(writes.value == 5)
      #expect(state.cachedHomeSnapshot?.capturedAt == activeRenewed)
    }
  }

  /// Every run's end reads the projects again. Unchanged, Home keeps the
  /// array it has, so later comparisons stop at its identity; a real change
  /// (a new icon) still lands.
  @Test func anUnchangedProjectListKeepsItsArray() async {
    func buffer(_ projects: [OpenCodeProject]) -> UnsafeRawPointer? {
      projects.withUnsafeBufferPointer { $0.baseAddress.map(UnsafeRawPointer.init) }
    }
    let icon = "data:image/png;base64," + String(repeating: "A", count: 32_000)
    func projects() -> [OpenCodeProject] {
      (0..<10).map { .init(id: "p\($0)", name: "Project \($0)", directory: "/p\($0)", icon: .init(url: icon)) }
    }
    let listed = session("s")
    let state = withDependencies {
      $0.defaultFileStorage = .inMemory
    } operation: {
      HomeFeature.State(server: server, snapshot: .init(projects: projects(), sessions: [listed], activeSessionIDs: []))
    }
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    let kept = buffer(store.state.projects)

    let refetched = projects()
    #expect(buffer(refetched) != kept)
    await store.send(.snapshotRefreshed(.init(projects: refetched, sessions: [listed], activeSessionIDs: [])))
    #expect(buffer(store.state.projects) == kept, "The same projects keep Home's array")
    #expect(store.state.cachedHomeSnapshot.map { buffer($0.snapshot.projects) } == kept, "And the saved snapshot's")

    var changed = projects()
    changed[3].icon = .init(url: "data:image/png;base64,Bw==")
    await store.send(.snapshotRefreshed(.init(projects: changed, sessions: [listed], activeSessionIDs: [])))
    #expect(store.state.projects == changed, "A new icon still lands")
    await store.skipInFlightEffects()
  }

  /// An in-flight snapshot refresh is not cancelled by subsequent SSE events;
  /// it finishes first and is followed by one coalesced trailing refresh.
  @Test func refreshSnapshotCoalescesWithoutCancellingInFlight() async {
    let clock = TestClock()
    let calls = LockIsolated(0)
    let cancelled = LockIsolated(0)
    let firstStarted = AsyncStream<Void>.makeStream()
    let releaseFirst = AsyncStream<Void>.makeStream()
    let listed = session("s")
    var initial = withDependencies {
      $0.defaultFileStorage = .inMemory
    } operation: {
      HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [listed], activeSessionIDs: [listed.id]))
    }
    initial.connectionStatus = .disconnected
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        let n = calls.withValue { $0 += 1; return $0 }
        if n == 1 {
          firstStarted.continuation.yield()
          await withTaskCancellationHandler {
            var it = releaseFirst.stream.makeAsyncIterator()
            _ = await it.next()
          } onCancel: {
            cancelled.withValue { $0 += 1 }
            releaseFirst.continuation.finish()
          }
          if Task.isCancelled { throw OpenCodeClientError(message: "Cancelled") }
        }
        return .init(projects: [], sessions: [listed], activeSessionIDs: [])
      }
      $0.openCodeClient.events = { _ in AsyncThrowingStream { _ in } }
      $0.openCodeClient.defaultDirectory = { _ in nil }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Cold unconnected task starts immediately without waiting 250 ms.
    let task = await store.send(.task)
    let started = await RetryBudget.bounded(.seconds(5)) {
      var startedIt = firstStarted.stream.makeAsyncIterator()
      return await startedIt.next() != nil
    } ?? false
    #expect(started)
    #expect(calls.value == 1)

    // Multiple events arriving mid-flight must not cancel the active read.
    await store.send(.serverEvent(.executionEnded(sessionID: listed.id)))
    await store.send(.serverEvent(.connected))
    await store.send(.serverEvent(.executionEnded(sessionID: listed.id)))
    #expect(cancelled.value == 0)
    #expect(calls.value == 1)

    // Release the first read: it delivers, then exactly one trailing read runs after 250 ms.
    releaseFirst.continuation.yield()
    releaseFirst.continuation.finish()
    await store.receive(\.snapshotRefreshed)
    #expect(calls.value == 1)
    await clock.advance(by: .milliseconds(250))
    await store.receive(\.snapshotRefreshed)
    #expect(calls.value == 2)
    #expect(cancelled.value == 0)
    await task.cancel()
    await store.finish()
  }

  /// Archiving a pinned session supersedes an in-flight snapshot started earlier
  /// so the stale response cannot temporarily carry the archived row forward.
  @Test func sessionArchiveChangedCancelsInFlightSnapshot() async {
    let clock = TestClock()
    let calls = LockIsolated(0)
    let cancelled = LockIsolated(0)
    let firstStarted = AsyncStream<Void>.makeStream()
    let releaseFirst = AsyncStream<Void>.makeStream()
    let pinned = session("pinned")
    var initial = withDependencies {
      $0.defaultFileStorage = .inMemory
    } operation: {
      HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [pinned], activeSessionIDs: []))
    }
    initial.connectionStatus = .disconnected
    initial.$pinnedSessionKeys.withLock { $0 = [initial.sessionKey(pinned.id)] }
    defer { initial.$pinnedSessionKeys.withLock { $0 = [] } }
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.date = .constant(start)
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        let n = calls.withValue { $0 += 1; return $0 }
        if n == 1 {
          firstStarted.continuation.yield()
          await withTaskCancellationHandler {
            var it = releaseFirst.stream.makeAsyncIterator()
            _ = await it.next()
          } onCancel: {
            cancelled.withValue { $0 += 1 }
            releaseFirst.continuation.finish()
          }
          throw OpenCodeClientError(message: "Cancelled")
        }
        return .init(projects: [], sessions: [], activeSessionIDs: [])
      }
      $0.openCodeClient.events = { _ in AsyncThrowingStream { _ in } }
      $0.openCodeClient.defaultDirectory = { _ in nil }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    let task = await store.send(.task)
    let started = await RetryBudget.bounded(.seconds(5)) {
      var it = firstStarted.stream.makeAsyncIterator()
      return await it.next() != nil
    } ?? false
    #expect(started)
    await store.send(.serverEvent(.sessionArchiveChanged(sessionID: pinned.id, isArchived: true)))
    await clock.advance(by: .milliseconds(250))
    await store.receive(\.snapshotRefreshed)
    #expect(cancelled.value == 1)
    #expect(calls.value == 2)
    #expect(store.state.sessions.allSatisfy { $0.isArchived })
    await task.cancel()
    await store.finish()
  }

  /// An immediate refresh queued while a fetch is failing (e.g. foreground
  /// activation) still runs once after the failure instead of being dropped.
  @Test func immediatePendingRefreshRunsAfterFailure() async {
    let clock = TestClock()
    let calls = LockIsolated(0)
    let firstStarted = AsyncStream<Void>.makeStream()
    let failFirst = AsyncStream<Void>.makeStream()
    let listed = session("s")
    var initial = withDependencies {
      $0.defaultFileStorage = .inMemory
    } operation: {
      HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [listed], activeSessionIDs: []))
    }
    initial.connectionStatus = .disconnected
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        let n = calls.withValue { $0 += 1; return $0 }
        if n == 1 {
          firstStarted.continuation.yield()
          var it = failFirst.stream.makeAsyncIterator()
          _ = await it.next()
          throw OpenCodeClientError(message: "Couldn’t load projects and sessions")
        }
        return .init(projects: [], sessions: [listed], activeSessionIDs: [])
      }
      $0.openCodeClient.events = { _ in AsyncThrowingStream { _ in } }
      $0.openCodeClient.defaultDirectory = { _ in nil }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    let task = await store.send(.task)
    let started = await RetryBudget.bounded(.seconds(5)) {
      var it = firstStarted.stream.makeAsyncIterator()
      return await it.next() != nil
    } ?? false
    #expect(started)
    _ = store.state.snapshotRefreshGate.schedule(server: server, immediate: true, cancelsInFlight: false)
    failFirst.continuation.yield()
    failFirst.continuation.finish()
    await store.receive(\.snapshotFailed)
    await store.receive(\.snapshotRefreshed)
    #expect(calls.value == 2)
    await task.cancel()
    await store.finish()
  }

  @Test func snapshotRefreshGateCancelsInFlightOnlyWhenRequested() {
    let gate = HomeFeature.SnapshotRefreshGate()
    guard case let .start(gen1, delay1) = gate.schedule(server: server, immediate: true, cancelsInFlight: false) else {
      Issue.record("expected immediate start")
      return
    }
    #expect(delay1 == .zero)
    guard case .coalesced = gate.schedule(server: server, immediate: false, cancelsInFlight: false) else {
      Issue.record("expected coalesced while in flight")
      return
    }
    guard case let .start(gen2, delay2) = gate.schedule(server: server, immediate: false, cancelsInFlight: true) else {
      Issue.record("expected restart on cancelsInFlight")
      return
    }
    #expect(gen2 != gen1)
    #expect(delay2 == .milliseconds(250))
    gate.finish(generation: gen1) // stale finish must not clear gen2
    #expect(gate.beginFetch(generation: gen2))
    gate.reset()
  }
}
