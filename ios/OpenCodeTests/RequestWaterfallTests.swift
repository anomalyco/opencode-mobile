import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Counts the requests the common flows send: a return or reroute never sends
/// a read on the pool it's about to replace, the drawer reads each likely
/// session at most once and skips copies the live stream keeps current, a burst
/// of live events costs no background read until demand (and coalesces into one
/// immediate follow-up if a read was already on the wire), nothing speculative
/// reads while the server is away, a burst of subagents walks the family twice,
/// and attention asks its hot directories at once and only when the set changes.
@MainActor
struct RequestWaterfallTests {
  private let server = OpenCodeServer(url: "http://localhost:9", username: "", password: "")

  private func session(
    _ id: String, directory: String = "/project", updated: TimeInterval = 10, parentID: String? = nil
  ) -> OpenCodeSession {
    OpenCodeSession(
      id: id, title: id, projectID: "p", directory: directory,
      updatedAt: Date(timeIntervalSince1970: updated),
      idleMilliseconds: 1_000, viewedMilliseconds: 1_000, parentID: parentID
    )
  }

  /// A read that waits for `release`, counting starts and cancellations.
  nonisolated private final class HeldReads: @unchecked Sendable {
    let started = LockIsolated<[String]>([])
    let cancelled = LockIsolated<[String]>([])
    private let gates = LockIsolated<[AsyncStream<Void>.Continuation]>([])

    func hold(_ key: String) async {
      started.withValue { $0.append(key) }
      let stream = AsyncStream<Void> { continuation in gates.withValue { $0.append(continuation) } }
      await withTaskCancellationHandler {
        for await _ in stream { break }
      } onCancel: {
        cancelled.withValue { $0.append(key) }
      }
    }

    /// Lets the oldest held read answer.
    func releaseFirst() {
      let gate = gates.withValue { $0.isEmpty ? nil : $0.removeFirst() }
      gate?.yield()
      gate?.finish()
    }

    func count(_ key: String) -> Int { started.value.filter { $0 == key }.count }
  }

  // MARK: Starting connections over

  /// The reset happens while the action is reduced, before any effect runs:
  /// an open screen's resume reads (started in the same turn) and Home's
  /// snapshot are sent on the fresh pools, never interrupted into a retry.
  @Test(arguments: [
    (HomeConnectionFeature.Action.networkRerouted, ServerLinkReset.reroute),
    (HomeConnectionFeature.Action.retryConnectionTapped, ServerLinkReset.retry),
    (HomeConnectionFeature.Action.sceneBecameActive, ServerLinkReset.foreground),
  ])
  func connectionsStartOverBeforeAnyReadOfTheTurnRuns(_ action: HomeConnectionFeature.Action, _ reason: ServerLinkReset) {
    let calls = LockIsolated<[String]>([])
    var state = HomeConnectionFeature.State(server: server)
    state.isStreaming = true
    state.isInBackground = action == .sceneBecameActive
    withDependencies {
      $0.serverLink.resetConnections = { received in calls.withValue { $0.append("reset \(received.rawValue)") } }
      $0.serverLink.invalidate = { _, failing in calls.withValue { $0.append("forget \(failing ?? "any")") } }
      $0.openCodeClient.events = { _ in
        Issue.record("The stream's effect never runs here")
        return AsyncThrowingStream { $0.finish() }
      }
    } operation: {
      // The effect is dropped unrun: only what reducing did counts.
      _ = HomeConnectionFeature().reduce(into: &state, action: action)
    }
    #expect(calls.value == ["reset \(reason.rawValue)", "forget any"])
  }

  // MARK: The drawer's reads

  private func drawerState(cached: Bool = true) -> HomeFeature.State {
    let open = session("open", updated: 30), other = session("other", updated: 20)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [open, other], activeSessionIDs: []))
    state.connectionStatus = .connected
    state.sessionDetail = state.makeDetail(for: open, cachedItems: [.userText(id: "m1", text: "Open")])
    if cached { state.transcriptCache["other"] = [.userText(id: "o1", text: "Other")] }
    return state
  }

  /// The drawer opening reads `other`; a finger on its row ~100 ms later joins
  /// that read instead of cancelling it and sending the same GET again.
  @Test func pressingARowJoinsTheReadTheDrawerStarted() async {
    let reads = HeldReads()
    var state = drawerState()
    state.isEventStreamLive = true
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, id, _ in
        await reads.hold(id)
        return [.userText(id: "o1", text: "Other"), .userText(id: "o2", text: "New")]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDrawerArrived(isOpen: true))
    #expect(await eventually { reads.count("other") == 1 })
    await store.send(.drawerRowPressed("other"))
    await store.send(.drawerRowPressed("other"))
    for _ in 0..<20 { await Task.yield() }
    #expect(reads.count("other") == 1)
    #expect(reads.cancelled.value.isEmpty)

    reads.releaseFirst()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.transcriptCache["other"]?.map(\.id) == ["o1", "o2"])
    #expect(store.state.cachedTranscriptIsCurrent("other"))
    #expect(reads.started.value == ["other"])
    await store.skipInFlightEffects()
  }

  /// A six-event burst on an off-screen cached session marks its slot dirty
  /// with zero requests and zero timers; the next row press does exactly one.
  /// On dev the same six events (2 s apart) started and cancelled six reads and
  /// the row press made seven (six cancelled); now it's 0 during the burst and
  /// 1 on the row press after.
  @Test func aBurstOfBackgroundEventsCostsNothingUntilRowPress() async {
    let reads = HeldReads()
    let clock = TestClock()
    var state = drawerState()
    state.isEventStreamLive = true
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = clock
      $0.openCodeClient.transcript = { _, id, _ in
        await reads.hold(id)
        return [.userText(id: "o2", text: "New")]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    for _ in 0..<6 {
      await store.send(.serverEvent(.contentBatch(sessionID: "other", events: [.textDelta(messageID: "m", ordinal: 0, delta: "A")])))
      await clock.advance(by: .seconds(2))
      for _ in 0..<10 { await Task.yield() }
    }
    #expect(reads.count("other") == 0)
    #expect(reads.cancelled.value.isEmpty)
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    #expect(store.state.transcriptSlots["other"]?.version == 6)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))

    await store.send(.drawerRowPressed("other"))
    #expect(await eventually { reads.count("other") == 1 })
    #expect(store.state.backgroundTranscriptReads == ["other": .fetching()])
    reads.releaseFirst()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    #expect(store.state.cachedTranscriptIsCurrent("other"))
    #expect(reads.started.value == ["other"], "1 request after (7 before)")
    #expect(reads.cancelled.value.isEmpty, "0 cancelled after (6 before)")
    await store.skipInFlightEffects()
  }

  /// Events arriving while a cached read is already on the wire don't cancel
  /// or re-send it; they mark the slot dirty so its answer stays stale and one
  /// immediate follow-up fetches the latest version.
  @Test func aBurstOfBackgroundEventsDuringAReadCoalescesIntoOneFollowUp() async {
    let reads = HeldReads()
    var state = drawerState()
    state.isEventStreamLive = true
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, id, _ in
        await reads.hold(id)
        return [.userText(id: "o2", text: "New")]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDrawerArrived(isOpen: true))
    #expect(await eventually { reads.count("other") == 1 })
    // A row press joins the read already on the wire instead of restarting it.
    await store.send(.drawerRowPressed("other"))
    for _ in 0..<20 { await Task.yield() }
    #expect(reads.count("other") == 1)
    #expect(reads.cancelled.value.isEmpty)

    for _ in 0..<5 {
      await store.send(.serverEvent(.contentBatch(sessionID: "other", events: [.textDelta(messageID: "m", ordinal: 0, delta: "B")])))
      for _ in 0..<10 { await Task.yield() }
    }
    #expect(reads.count("other") == 1, "The in-flight read is kept, not cancelled and re-sent")
    #expect(reads.cancelled.value.isEmpty)
    #expect(store.state.backgroundTranscriptReads == ["other": .fetching()])
    #expect(!store.state.cachedTranscriptIsCurrent("other"))

    reads.releaseFirst()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.backgroundTranscriptReads == ["other": .fetching(nil, followUp: true)], "One immediate follow-up starts")
    #expect(!store.state.cachedTranscriptIsCurrent("other"), "The stale answer isn't trusted")
    #expect(await eventually { reads.count("other") == 2 })
    reads.releaseFirst()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    #expect(store.state.cachedTranscriptIsCurrent("other"))
    #expect(reads.cancelled.value.isEmpty)
    #expect(reads.started.value == ["other", "other"])
    await store.skipInFlightEffects()
  }

  /// A second stale follow-up stops after one retry and stays dirty until a
  /// fresh demand, instead of looping at network speed while events stream.
  @Test func aSecondStaleFollowUpWaitsForNewDemand() async {
    let reads = HeldReads()
    var state = drawerState()
    state.isEventStreamLive = true
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, id, _ in
        await reads.hold(id)
        return [.userText(id: "o2", text: "Fresh")]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.drawerRowPressed("other"))
    #expect(await eventually { reads.count("other") == 1 })
    await store.send(.serverEvent(.contentBatch(sessionID: "other", events: [.textDelta(messageID: "m", ordinal: 0, delta: "A")])))
    reads.releaseFirst()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(await eventually { reads.count("other") == 2 })

    await store.send(.serverEvent(.contentBatch(sessionID: "other", events: [.textDelta(messageID: "m", ordinal: 0, delta: "B")])))
    reads.releaseFirst()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(reads.count("other") == 2, "A second stale answer waits for fresh demand")
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    #expect(store.state.transcriptSlots["other"]?.version == 2)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))

    await store.send(.drawerRowPressed("other"))
    #expect(await eventually { reads.count("other") == 3 })
    reads.releaseFirst()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.cachedTranscriptIsCurrent("other"))
    #expect(reads.started.value == ["other", "other", "other"])
    await store.skipInFlightEffects()
  }

  /// A dirty mark landing while a cached read is on the wire isn't erased by
  /// that read's response: one follow-up refetches and the copy stays
  /// untrusted until it answers.
  @Test func aDirtyMarkDuringAnInFlightCachedReadForcesAFollowUp() async {
    let reads = HeldReads()
    var state = drawerState()
    state.isEventStreamLive = true
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, id, _ in
        await reads.hold(id)
        return [.userText(id: "o2", text: "Fresh")]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.drawerRowPressed("other"))
    #expect(await eventually { reads.count("other") == 1 })
    await store.send(.serverEvent(.messageInvalidated(sessionID: "other")))
    #expect(store.state.backgroundTranscriptReads == ["other": .fetching()])
    #expect(store.state.transcriptSlots["other"]?.version == 1)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))

    reads.releaseFirst()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.backgroundTranscriptReads == ["other": .fetching(nil, followUp: true)])
    #expect(store.state.transcriptSlots["other"]?.version == 1, "The dirty version survives the stale answer")
    #expect(!store.state.cachedTranscriptIsCurrent("other"))
    #expect(await eventually { reads.count("other") == 2 })
    reads.releaseFirst()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    #expect(store.state.cachedTranscriptIsCurrent("other"))
    #expect(reads.cancelled.value.isEmpty)
    await store.skipInFlightEffects()
  }

  /// A reconnect may have missed invalidations, so a cached copy from before
  /// the stream dropped isn't trusted current even when the snapshot's
  /// updatedAt didn't change: the stream epoch bump staled every stamp.
  @Test func reconnectDropsTrustedCachedCopiesEvenWhenUpdatedAtIsUnchanged() async {
    let reads = LockIsolated<[String]>([])
    let other = session("other", updated: 20)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [other], activeSessionIDs: []))
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache["other"] = [.userText(id: "o1", text: "Other")]
    state.transcriptSlots["other"] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
    let snapshot = OpenCodeHomeSnapshot(projects: [], sessions: state.sessions, activeSessionIDs: [])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, id, _ in
        reads.withValue { $0.append(id) }
        return []
      }
      $0.openCodeClient.homeSnapshot = { _ in snapshot }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.connected))
    #expect(store.state.streamEpoch == 1)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))
    #expect(store.state.transcriptSlots["other"]?.isCurrent(epoch: store.state.streamEpoch) == false)
    await store.send(.snapshotRefreshed(snapshot))
    await store.send(.drawerRowPressed("other"))
    #expect(await eventually { reads.value == ["other"] })
    await store.skipInFlightEffects()
  }

  /// Opening a cached session clears its prior background trust, so a failed
  /// or cancelled foreground refresh can't leave its copy trusted on return.
  @Test func openingACachedSessionClearsItsBackgroundTrust() async {
    let reads = LockIsolated<[String]>([])
    var state = drawerState()
    state.isEventStreamLive = true
    state.transcriptCache["open"] = [.userText(id: "m1", text: "Open")]
    state.transcriptSlots["other"] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, id, _ in
        reads.withValue { $0.append(id) }
        return [.userText(id: "o2", text: "Fresh")]
      }
      $0.openCodeClient.viewSession = { _, _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionTapped("other"))
    #expect(store.state.sessionDetail?.session?.id == "other")
    #expect(store.state.transcriptSlots["other"]?.synced == nil)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))

    await store.send(.sessionTapped("open"))
    await store.send(.drawerRowPressed("other"))
    #expect(await eventually { reads.value == ["other"] })
    await store.skipInFlightEffects()
  }

  /// Removing a session from the snapshot drops its cached transcript slot too.
  @Test func snapshotEvictionClearsTranscriptTrust() async {
    let other = session("other", updated: 20)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [other], activeSessionIDs: []))
    state.connectionStatus = .connected
    state.transcriptCache["other"] = [.userText(id: "o1", text: "Other")]
    state.transcriptSlots["other"] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [], activeSessionIDs: [])))
    #expect(store.state.transcriptCache["other"] == nil)
    #expect(store.state.transcriptSlots["other"] == nil)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))
    await store.skipInFlightEffects()
  }

  /// A snapshot updatedAt change marks a cached copy dirty without fetching;
  /// the next demand read refreshes it, and no old dirty mark is erased.
  @Test func snapshotUpdatedAtChangeMarksCopyDirtyWithoutFetching() async {
    let reads = HeldReads()
    var updated = session("other", updated: 25)
    var state = drawerState()
    state.isEventStreamLive = true
    state.sessionDetail?.streamIsHealthy = true
    state.transcriptSlots["other"] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, id, _ in
        await reads.hold(id)
        return [.userText(id: "o2", text: "Fresh")]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [session("open", updated: 30), updated], activeSessionIDs: [])))
    for _ in 0..<20 { await Task.yield() }
    #expect(reads.count("other") == 0, "A snapshot timestamp change only marks dirty")
    #expect(store.state.transcriptSlots["other"]?.version == 1)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))

    await store.send(.drawerRowPressed("other"))
    #expect(await eventually { reads.count("other") == 1 })
    reads.releaseFirst()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.cachedTranscriptIsCurrent("other"))
    await store.skipInFlightEffects()
  }

  /// A drawer open or row press skips a cached copy the live stream has kept
  /// current; a live change clears that confidence so the next press reads at
  /// once, and no background fetch starts in between.
  @Test func drawerAndRowPressSkipCurrentCachedCopyOnLiveStream() async {
    let reads = HeldReads()
    var state = drawerState()
    state.isEventStreamLive = true
    state.transcriptSlots["other"] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, id, _ in
        await reads.hold(id)
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDrawerArrived(isOpen: true))
    await store.send(.drawerRowPressed("other"))
    for _ in 0..<20 { await Task.yield() }
    #expect(reads.count("other") == 0)
    #expect(store.state.backgroundTranscriptReads.isEmpty)

    await store.send(.serverEvent(.contentBatch(sessionID: "other", events: [.textDelta(messageID: "m", ordinal: 0, delta: "A")])))
    #expect(!store.state.cachedTranscriptIsCurrent("other"))
    #expect(store.state.transcriptSlots["other"]?.version == 1)
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    await store.send(.drawerRowPressed("other"))
    #expect(store.state.backgroundTranscriptReads == ["other": .fetching()])
    #expect(await eventually { reads.count("other") == 1 })
    reads.releaseFirst()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.cachedTranscriptIsCurrent("other"))
    await store.skipInFlightEffects()
  }

  /// A copy read before the stream dropped isn't trusted current while the
  /// stream isn't live, even when its slot stamp matches the current epoch.
  @Test func drawerReadsWhenTheStreamIsNotLive() async {
    let reads = LockIsolated<[String]>([])
    var state = drawerState()
    state.transcriptSlots["other"] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, id, _ in
        reads.withValue { $0.append(id) }
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDrawerArrived(isOpen: true))
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(reads.value == ["other"])
    #expect(!store.state.cachedTranscriptIsCurrent("other"))
    await store.skipInFlightEffects()
  }

  /// A message invalidated off screen marks a cached copy dirty, so it's
  /// read again before it's trusted.
  @Test func anInvalidatedCopyIsMarkedDirty() async {
    let store = TestStore(initialState: drawerState()) { HomeFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.serverEvent(.messageInvalidated(sessionID: "other")))
    #expect(store.state.transcriptSlots["other"]?.version == 1)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))
  }

  /// Offline, demand reads mark what they would read and send none of it,
  /// for the next demand once connected.
  @Test func speculativeReadsWaitForTheServer() async {
    let reads = LockIsolated<[String]>([])
    var state = drawerState()
    state.connectionStatus = .reconnecting
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, id, _ in
        reads.withValue { $0.append(id) }
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sessionDrawerArrived(isOpen: true))
    await store.send(.drawerRowPressed("other"))
    for _ in 0..<20 { await Task.yield() }
    #expect(reads.value.isEmpty)
    #expect(store.state.transcriptSlots["other"]?.version == 2)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))
    await store.skipInFlightEffects()
  }

  /// Losing the connection cancels a speculative read in flight rather than
  /// leaving it to retry against a server that's gone, and marks it dirty.
  @Test func losingTheConnectionCancelsSpeculativeReads() async {
    let reads = HeldReads()
    let store = TestStore(initialState: drawerState()) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      // The reconnect's timers wait; only the read matters here.
      $0.continuousClock = TestClock()
      $0.openCodeClient.transcript = { _, id, _ in
        await reads.hold(id)
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.drawerRowPressed("other"))
    #expect(await eventually { reads.count("other") == 1 })
    await store.send(.connectionLost)
    #expect(await eventually { reads.cancelled.value == ["other"] })
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    #expect(store.state.streamEpoch == 1)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))
    await store.skipInFlightEffects()
  }

  /// A terminal execution edge dirtied the cached copy's slot even with the
  /// Live Activity off (the default) and no content event, so a pre-failure
  /// copy isn't trusted current and the next row press reads the error row.
  @Test func executionEndedMarksCachedSlotDirtyWithoutLiveActivity() async {
    let reads = LockIsolated<[String]>([])
    var state = drawerState()
    state.isEventStreamLive = true
    state.transcriptSlots["other"] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [], activeSessionIDs: [])
      }
      $0.openCodeClient.transcript = { _, id, _ in
        reads.withValue { $0.append(id) }
        return [
          .userText(id: "o2", text: "New"),
          .info(id: "o2-error", text: "Run failed: ProviderError — overloaded"),
        ]
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.executionEnded(sessionID: "other")))
    #expect(store.state.sessionActivity == nil)
    #expect(store.state.transcriptSlots["other"]?.version == 1)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))
    #expect(reads.value.isEmpty, "No activity demands a read at the terminal edge")

    await store.send(.drawerRowPressed("other"))
    #expect(store.state.backgroundTranscriptReads == ["other": .fetching()])
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(reads.value == ["other"])
    #expect(store.state.cachedTranscriptIsCurrent("other"))
    #expect(store.state.transcriptCache["other"]?.last?.id == "o2-error")
    await store.skipInFlightEffects()
  }

  /// A snapshot that only changes a cached session's run status (active→idle)
  /// marks its slot dirty without fetching, so the next demand revalidates.
  @Test func snapshotActiveToIdleMarksCachedSlotDirtyWithoutFetch() async {
    let reads = LockIsolated<[String]>([])
    let other = session("other", updated: 20)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [other], activeSessionIDs: ["other"]))
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache["other"] = [.userText(id: "o1", text: "Other")]
    state.transcriptSlots["other"] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, id, _ in
        reads.withValue { $0.append(id) }
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [other], activeSessionIDs: [])))
    #expect(store.state.transcriptSlots["other"]?.version == 1)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))
    for _ in 0..<20 { await Task.yield() }
    #expect(reads.value.isEmpty, "A snapshot status transition only marks dirty")
    await store.skipInFlightEffects()
  }

  /// A snapshot whose only change is the session outcome also marks its
  /// cached slot dirty without fetching.
  @Test func snapshotOutcomeChangeMarksCachedSlotDirtyWithoutFetch() async {
    let reads = LockIsolated<[String]>([])
    let other = session("other", updated: 20)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [other], activeSessionIDs: []))
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache["other"] = [.userText(id: "o1", text: "Other")]
    state.transcriptSlots["other"] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, id, _ in
        reads.withValue { $0.append(id) }
        return []
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    var failed = other
    failed.outcome = "failed"
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [failed], activeSessionIDs: [])))
    #expect(store.state.transcriptSlots["other"]?.version == 1)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))
    for _ in 0..<20 { await Task.yield() }
    #expect(reads.value.isEmpty)
    await store.skipInFlightEffects()
  }

  /// A queued prompt delivered into an off-screen cached session marks its
  /// copy stale so the next demand reads the new turn.
  @Test func deliveredQueuedInputMarksCachedSlotDirty() async {
    var state = drawerState()
    state.isEventStreamLive = true
    state.transcriptSlots["other"] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.promptOutbox = PromptOutbox()
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.inputQueueChanged(sessionID: "other", inputID: "msg_delivered")))
    #expect(store.state.transcriptSlots["other"]?.version == 1)
    #expect(!store.state.cachedTranscriptIsCurrent("other"))
    await store.skipInFlightEffects()
  }

  /// A snapshot whose only change is a session's busy time or run outcome
  /// cancels an uncached in-flight preflight read just like a timestamp change.
  @Test func snapshotBusyOrOutcomeChangeCancelsUncachedInFlightRead() async {
    var s1 = session("s1"), s2 = session("s2"), s3 = session("s3")
    s1.updatedAt = Date(timeIntervalSince1970: 90)
    s2.updatedAt = Date(timeIntervalSince1970: 80)
    s3.updatedAt = Date(timeIntervalSince1970: 70)
    let target = session("uncached", updated: 10)
    let beginCount = LockIsolated(0)
    let cancelledCount = LockIsolated(0)
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [s1, s2, s3, target], activeSessionIDs: [])
    )
    state.connectionStatus = .connected
    state.transcriptCache[s1.id] = [.userText(id: "s1", text: "S1")]
    state.transcriptCache[s2.id] = [.userText(id: "s2", text: "S2")]
    state.transcriptCache[s3.id] = [.userText(id: "s3", text: "S3")]
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.beginTranscript = { _, sessionID, _, _ in
        #expect(sessionID == target.id)
        let attempt = beginCount.withValue {
          $0 += 1
          return $0
        }
        return OpenCodeClient.PreflightTranscript {
          let (stream, continuation) = AsyncStream<Void>.makeStream()
          await withTaskCancellationHandler {
            for await _ in stream { break }
          } onCancel: {
            cancelledCount.withValue { $0 += 1 }
            continuation.finish()
          }
          return .init(
            result: .success([.userText(id: "stale-\(attempt)", text: "Stale")]),
            context: .inconclusive,
            pageCursor: nil,
            observedSession: nil
          )
        }
      }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.drawerRowPressed(target.id))
    #expect(store.state.backgroundTranscriptReads[target.id]?.isFetching == true)
    var busy = target
    busy.busyMilliseconds = 5_000
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [s1, s2, s3, busy], activeSessionIDs: [])))
    #expect(store.state.backgroundTranscriptReads[target.id] == nil)
    #expect(await eventually { cancelledCount.value == 1 })

    await store.send(.drawerRowPressed(target.id))
    #expect(store.state.backgroundTranscriptReads[target.id]?.isFetching == true)
    var failed = busy
    failed.outcome = "failed"
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [s1, s2, s3, failed], activeSessionIDs: [])))
    #expect(store.state.backgroundTranscriptReads[target.id] == nil)
    #expect(await eventually { cancelledCount.value == 2 })
    await store.skipInFlightEffects(strict: false)
  }

  /// An idle-to-idle snapshot retrying a held terminal demand reserves that
  /// read before prefetch chooses targets, so it never sends a second GET.
  @Test func idleToIdleTerminalRetryIsNotPrefetchedTwice() async {
    let reads = HeldReads()
    let open = session("open", updated: 30)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [open], activeSessionIDs: []))
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.sessionActivity = SessionLiveActivity.Tracked(
      attributes: SessionActivityAttributes(
        serverKey: SessionDirectory.serverKey(for: server.persistenceID),
        sessionID: open.id
      ),
      content: .init(title: open.title, phase: .working, startedAt: Date(timeIntervalSince1970: 100)),
      sawServerRun: true,
      awaitsFinalReply: true
    )
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, id, _ in
        await reads.hold(id)
        return [.info(id: "open-error", text: "Run failed: x")]
      }
      $0.sessionLiveActivity.update = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open], activeSessionIDs: [])))
    #expect(await eventually { reads.count("open") == 1 })
    for _ in 0..<50 { await Task.yield() }
    #expect(reads.count("open") == 1)
    await store.skipInFlightEffects()
  }

  /// An idle snapshot opening the followed session's terminal read reserves it
  /// before prefetch chooses targets, so it never sends a duplicate GET.
  @Test func idleSnapshotTerminalReadIsNotPrefetchedTwice() async {
    let reads = HeldReads()
    let open = session("open", updated: 30)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [open], activeSessionIDs: [open.id]))
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.sessionActivity = SessionLiveActivity.Tracked(
      attributes: SessionActivityAttributes(
        serverKey: SessionDirectory.serverKey(for: server.persistenceID),
        sessionID: open.id
      ),
      content: .init(title: open.title, phase: .working, startedAt: Date(timeIntervalSince1970: 100)),
      sawServerRun: true
    )
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = ImmediateClock()
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, id, _ in
        await reads.hold(id)
        return [.info(id: "open-error", text: "Run failed: x")]
      }
      $0.sessionLiveActivity.update = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open], activeSessionIDs: [])))
    #expect(await eventually { reads.count("open") == 1 })
    for _ in 0..<50 { await Task.yield() }
    #expect(reads.count("open") == 1)
    await store.skipInFlightEffects()
  }

  // MARK: Attention

  /// Two hot directories trading recency order ask nothing new; a new hot
  /// directory does.
  @Test func attentionReadsOnlyWhenItsDirectoriesChange() async {
    let a = session("a", directory: "/a", updated: 20), b = session("b", directory: "/b", updated: 10)
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [a, b], activeSessionIDs: ["a", "b"]))
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.noticeReadiness = .settled
    let asked = LockIsolated<[[String]]>([])
    let clock = TestClock()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = clock
      $0.openCodeClient.homeAttention = { _, _, directories in
        asked.withValue { $0.append(directories) }
        return []
      }
      $0.openCodeClient.transcript = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    var reordered = a, newer = b
    reordered.updatedAt = Date(timeIntervalSince1970: 10)
    newer.updatedAt = Date(timeIntervalSince1970: 20)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [newer, reordered], activeSessionIDs: ["a", "b"])))
    #expect(HomeFeature.attentionDirectories(store.state) == ["/b", "/a"])
    await clock.advance(by: .seconds(1))
    #expect(asked.value.isEmpty)

    let c = session("c", directory: "/c", updated: 30)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [c, newer, reordered], activeSessionIDs: ["a", "b", "c"])))
    await clock.advance(by: .seconds(1))
    #expect(await eventually { asked.value.count == 1 })
    #expect(Set(asked.value.first ?? []) == ["/a", "/b", "/c"])
    await store.skipInFlightEffects()
  }

  /// Hot directories are asked at once, four at a time, so one booting its
  /// service graph doesn't hold up the rest.
  @Test func attentionAsksItsDirectoriesAtOnceFourAtATime() async throws {
    let fixture = WireFixture { _ in .silent }
    defer { fixture.close() }
    let directories = (1...6).map { "/dir\($0)" }
    let read = Task { try await OpenCodeClient.requestHomeAttention(fixture.server, roots: [], directories: directories) }
    defer { read.cancel() }

    // Serially, the second directory waited for the first's answer, which never comes.
    #expect(await eventually(wallClock: true) { fixture.requests.count == 8 })
    for _ in 0..<50 { await Task.yield() }
    #expect(fixture.requests.count == 8, "Two requests for each of four directories, no more")
    let asked = Set(fixture.requests.compactMap { $0.queryValue("location[directory]") })
    #expect(asked.count == OpenCodeClient.concurrentAttentionDirectories)
    #expect(Set(fixture.requests.map(\.path)) == ["/api/permission/request", "/api/form"])
  }

  /// Every directory's answer counts, whichever order they arrive in.
  @Test func attentionUnionsEveryDirectorysRequests() async throws {
    let fixture = WireFixture { request in
      let directory = request.queryValue("location[directory]") ?? ""
      let owner = "ses_\(directory.dropFirst())"
      if request.path == "/api/permission/request" {
        return .json(status: 200, body: #"{"data":[{"id":"per_\#(owner)","sessionID":"\#(owner)","action":"shell","resources":["ls"]}]}"#)
      }
      return .json(status: 200, body: #"{"data":[]}"#)
    }
    defer { fixture.close() }
    let roots = (1...6).map { session("ses_d\($0)", directory: "/d\($0)") }
    let attention = try await OpenCodeClient.requestHomeAttention(fixture.server, roots: roots, directories: roots.map(\.directory))
    #expect(attention == Set(roots.map(\.id)))
  }

  // MARK: Family discovery

  /// Subagents starting in a burst each ask for the family: the walk in
  /// flight finishes and one more follows it, and nobody lists shells.
  @Test func aBurstOfSubagentsWalksTheFamilyTwice() async {
    let root = session("root")
    var state = SessionFeature.State(server: server, session: root)
    state.familyRootID = root.id
    state.familySessions = [root]
    let reads = HeldReads()
    let shells = LockIsolated(0)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in
        await reads.hold("family")
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.runningShells = { _, _ in shells.withValue { $0 += 1 }; return [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    for _ in 0..<10 { await store.send(.familyRefreshRequested) }
    #expect(await eventually { reads.count("family") == 1 })
    #expect(store.state.familyRead.isQueued)

    reads.releaseFirst()
    await store.receive(\.familyResponse, timeout: .seconds(1))
    #expect(await eventually { reads.count("family") == 2 })
    reads.releaseFirst()
    await store.receive(\.familyResponse, timeout: .seconds(1))
    for _ in 0..<20 { await Task.yield() }
    #expect(reads.count("family") == 2)
    #expect(reads.cancelled.value.isEmpty)
    #expect(!store.state.familyRead.isInFlight)
    #expect(shells.value == 0)
    await store.skipInFlightEffects()
  }

  /// An answer with a read queued behind it doesn't make the family fresh:
  /// only the last one does, so coming back within the freshness window
  /// still reads the family rather than trusting a walk that missed members.
  @Test func onlyTheLastQueuedFamilyAnswerMakesItFresh() async {
    let root = session("root")
    var state = SessionFeature.State(server: server, session: root)
    state.familyRootID = root.id
    state.familySessions = [root]
    let reads = HeldReads()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in
        await reads.hold("family")
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.familyRefreshRequested)
    await store.send(.familyRefreshRequested)
    #expect(await eventually { reads.count("family") == 1 })
    reads.releaseFirst()
    await store.receive(\.familyResponse, timeout: .seconds(1))
    #expect(store.state.familyReadAt == nil)
    #expect(await eventually { reads.count("family") == 2 })
    reads.releaseFirst()
    await store.receive(\.familyResponse, timeout: .seconds(1))
    #expect(store.state.familyReadAt == Date(timeIntervalSince1970: 100))
    await store.skipInFlightEffects()
  }

  /// Leaving the screen cancels the walk and what was queued behind it, so
  /// the next ask starts a read rather than waiting on one that's gone.
  @Test func leavingTheScreenForgetsTheFamilyWalk() async {
    let root = session("root")
    var state = SessionFeature.State(server: server, session: root)
    state.familyRootID = root.id
    state.familySessions = [root]
    state.isVisible = true
    let reads = HeldReads()
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.sessionFamily = { _, root throws(OpenCodeClientError) in
        await reads.hold("family")
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.runningShells = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.familyRefreshRequested)
    await store.send(.familyRefreshRequested)
    #expect(await eventually { reads.count("family") == 1 })
    await store.send(.visibilityChanged(false))
    #expect(await eventually { reads.cancelled.value == ["family"] })
    #expect(!store.state.familyRead.isInFlight && !store.state.familyRead.isQueued)
    await store.send(.familyRefreshRequested)
    #expect(await eventually { reads.count("family") == 2 })
    await store.skipInFlightEffects()
  }

  /// A new stream relists shells itself (an exit may have been missed), now
  /// that family reads don't.
  @Test func aNewStreamRelistsShells() async {
    let root = session("root")
    var state = SessionFeature.State(server: server, session: root)
    state.refresh = .init(id: 1, reason: .open)
    let shells = LockIsolated(0)
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.continuousClock = TestClock()
      $0.openCodeClient.runningShells = { _, _ in shells.withValue { $0 += 1 }; return [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.eventStreamConnected(server))
    await store.receive(\.shellsResponse, timeout: .seconds(1))
    #expect(shells.value == 1)
  }

  @Test func uncachedTapRejectsAPreflightFromAnEarlierStreamEpoch() async {
    let root = session("root")
    let target = session("rerouted")
    let staleItems: [OpenCodeTranscriptItem] = [.userText(id: "stale", text: "Stale")]
    let freshItems: [OpenCodeTranscriptItem] = [.userText(id: "fresh", text: "Fresh")]
    let beginCount = LockIsolated(0)
    let cancelledCount = LockIsolated(0)

    var initial = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [root, target], activeSessionIDs: [])
    )
    initial.connectionStatus = .connected
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.beginTranscript = { _, sessionID, _, _ in
        guard sessionID == target.id else { return nil }
        let attempt = beginCount.withValue {
          $0 += 1
          return $0
        }
        if attempt == 1 {
          return OpenCodeClient.PreflightTranscript {
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            await withTaskCancellationHandler {
              for await _ in stream { break }
            } onCancel: {
              cancelledCount.withValue { $0 += 1 }
              continuation.finish()
            }
            return .init(result: .success(staleItems), context: .inconclusive, pageCursor: nil, observedSession: nil)
          }
        }
        return OpenCodeClient.PreflightTranscript {
          .init(result: .success(freshItems), context: .inconclusive, pageCursor: nil, observedSession: nil)
        }
      }
      $0.openCodeClient.transcript = { _, _, _ in freshItems }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [root, target], activeSessionIDs: [])
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.drawerRowPressed(target.id))
    #expect(beginCount.value == 1)
    #expect(store.state.backgroundTranscriptReads[target.id]?.preflight != nil)

    await store.send(.serverEvent(.connected))
    #expect(store.state.streamEpoch == 1)

    // The pre-reroute preflight predates the new stream; the tap cancels it
    // and starts a fresh foreground read instead of adopting its answer.
    await store.send(.sessionTapped(target.id))
    #expect(beginCount.value == 2)
    #expect(await eventually { cancelledCount.value >= 1 })
    await store.receive(\.selectedTranscriptResponse, timeout: .seconds(1))
    await store.receive(\.sessionDetail.transcriptResponse, timeout: .seconds(1))
    await store.receive(\.sessionDetail.acceptedTranscriptUpdated, timeout: .seconds(1))
    #expect(store.state.sessionDetail?.items == freshItems)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func backgroundRerouteAndForegroundResyncRejectAnUncachedPreflight() async {
    let root = session("root")
    let target = session("rerouted")
    let staleItems: [OpenCodeTranscriptItem] = [.userText(id: "stale", text: "Stale")]
    let freshItems: [OpenCodeTranscriptItem] = [.userText(id: "fresh", text: "Fresh")]
    let beginCount = LockIsolated(0)
    let cancelledCount = LockIsolated(0)

    var initial = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [root, target], activeSessionIDs: [])
    )
    initial.connectionStatus = .connected
    initial.isStreaming = true
    initial.isEventStreamLive = true
    initial.connection.isInBackground = true
    let store = TestStore(initialState: initial) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.serverLink.streamSilence = { _ in nil }
      $0.openCodeClient.events = { _ in AsyncThrowingStream { _ in } }
      $0.openCodeClient.beginTranscript = { _, sessionID, _, _ in
        guard sessionID == target.id else { return nil }
        let attempt = beginCount.withValue {
          $0 += 1
          return $0
        }
        if attempt == 1 {
          return OpenCodeClient.PreflightTranscript {
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            await withTaskCancellationHandler {
              for await _ in stream { break }
            } onCancel: {
              cancelledCount.withValue { $0 += 1 }
              continuation.finish()
            }
            return .init(result: .success(staleItems), context: .inconclusive, pageCursor: nil, observedSession: nil)
          }
        }
        return OpenCodeClient.PreflightTranscript {
          .init(result: .success(freshItems), context: .inconclusive, pageCursor: nil, observedSession: nil)
        }
      }
      $0.openCodeClient.transcript = { _, _, _ in freshItems }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [root, target], activeSessionIDs: [])
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.drawerRowPressed(target.id))
    #expect(beginCount.value == 1)

    // Backgrounding doesn't hide a reroute: the old stream is abandoned.
    await store.send(.networkRerouted)
    #expect(store.state.streamEpoch == 1)

    // Returning resyncs the stream: its epoch moves on before any tap.
    await store.send(.sceneBecameActive)
    #expect(store.state.streamEpoch == 2)

    await store.send(.sessionTapped(target.id))
    #expect(beginCount.value == 2)
    #expect(await eventually { cancelledCount.value >= 1 })
    await store.receive(\.selectedTranscriptResponse, timeout: .seconds(1))
    await store.receive(\.sessionDetail.transcriptResponse, timeout: .seconds(1))
    await store.receive(\.sessionDetail.acceptedTranscriptUpdated, timeout: .seconds(1))
    #expect(store.state.sessionDetail?.items == freshItems)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func retryConnectionResyncAdvancesTheStreamEpoch() async {
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [], activeSessionIDs: [])
    )
    state.connectionStatus = .reconnecting
    state.isStreaming = true
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = Date(timeIntervalSince1970: 100)
      $0.openCodeClient.events = { _ in AsyncThrowingStream { _ in } }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [], activeSessionIDs: [])
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.retryConnectionTapped)
    #expect(store.state.streamEpoch == 1)
    await store.skipInFlightEffects(strict: false)
  }
}

