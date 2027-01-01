import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

extension SessionLiveActivityTests {
  /// Run B starting on the followed session supersedes run A's held terminal
  /// read: A's late answer never settles B, and B's own end reads its preview.
  @Test
  func aNewRunOnTheFollowedSessionSupersedesThePriorTerminalRead() async {
    let bReply = reply("B finished.")
    let script = ScriptedTranscript(hold: { $0 == 1 }) { call in
      switch call {
      case 1: .success(failedReply)
      case 2: .success(partialReply)
      default: .success(bReply)
      }
    }
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = partialReply
    state.transcriptCache[other.id] = [.userText(id: "o1", text: "Other")]
    state.transcriptSlots[open.id] = SyncSlot()
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.transcript = { _, id, _ throws(OpenCodeClientError) in
        #expect(id == open.id)
        return try await script.read()
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [open, other], activeSessionIDs: [])
      }
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(await eventually { script.calls.value == 1 })

    await store.send(.serverEvent(.executionStarted(sessionID: open.id)))
    #expect(store.state.activeSessionIDs.contains(open.id))
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    #expect(store.state.sessionActivity?.settledItems == nil)
    #expect(store.state.sessionActivity?.content.phase == .working)

    script.releaseNext()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    #expect(store.state.sessionActivity?.settledItems == nil)
    #expect(store.state.sessionActivity?.content.phase == .working)
    #expect(!pushes.value.contains { $0?.phase == .failed || $0?.phase == .done })

    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(await eventually { script.calls.value == 3 })
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.content.phase == .done)
    #expect(store.state.sessionActivity?.content.preview == "B finished.")
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    await store.skipInFlightEffects()
  }

  /// A snapshot showing the followed session running again supersedes the
  /// prior run's terminal wait, and its late answer can't settle the new run.
  /// This is the very first snapshot after the end: the end event must not
  /// record an override that erases the new run's active bit.
  @Test
  func anIdleToActiveSnapshotSupersedesTheTerminalWait() async {
    let script = ScriptedTranscript(hold: { $0 == 1 }) { call in
      call == 1 ? .success(failedReply) : .success(partialReply)
    }
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = partialReply
    state.transcriptCache[other.id] = [.userText(id: "o1", text: "Other")]
    state.transcriptSlots[open.id] = SyncSlot()
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.transcript = { _, id, _ throws(OpenCodeClientError) in
        #expect(id == open.id)
        return try await script.read()
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [open, other], activeSessionIDs: [])
      }
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(await eventually { script.calls.value == 1 })

    // The very first snapshot after the end shows the session running again.
    var busyOpen = open
    busyOpen.busyMilliseconds = 5_000
    await store.send(.snapshotRefreshed(.init(
      projects: [], sessions: [busyOpen, other], activeSessionIDs: [open.id]
    )))
    #expect(store.state.activeSessionIDs.contains(open.id))
    #expect(store.state.sessionActivity?.generation == 1)
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    #expect(store.state.sessionActivity?.settledItems == nil)

    script.releaseNext()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.settledItems == nil)
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    #expect(store.state.sessionActivity?.content.phase == .working)
    #expect(!pushes.value.contains { $0?.phase == .failed || $0?.phase == .done })
    await store.skipInFlightEffects(strict: false)
  }

  /// With A's uncached terminal GET held, the very first post-end snapshot
  /// showing B active and busy keeps B's active bit: A's read is dropped and
  /// no replacement GET runs during B to pass the inactive guard and settle.
  @Test
  func anActiveRunOnTheFirstPostEndSnapshotSupersedesAnUncachedTerminalRead() async {
    let script = ScriptedTranscript(hold: { _ in true }) { call in
      .success(call == 1 ? failedReply : partialReply)
    }
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    // Three cached hot sessions ahead of open keep snapshot prefetch out of
    // this terminal-read case.
    var extras: [OpenCodeSession] = []
    for index in 0..<3 {
      let id = "ses_cached_\(index)"
      let extra = OpenCodeSession(
        id: id, title: "Cached \(index)", projectID: "p", directory: "/work",
        updatedAt: Date(timeIntervalSince1970: 3_000 + Double(index))
      )
      extras.append(extra)
      state.transcriptCache[id] = [.userText(id: "c\(index)", text: "Cached")]
      state.attentionSessionIDs.insert(id)
    }
    state.sessions.append(contentsOf: extras)
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.transcript = { _, id, _ throws(OpenCodeClientError) in
        #expect(id == open.id)
        return try await script.read()
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [open, other], activeSessionIDs: [])
      }
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(await eventually { script.calls.value == 1 })
    #expect(store.state.transcriptCache[open.id] == nil)
    #expect(store.state.backgroundTranscriptReads[open.id]?.isFetching == true)
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)

    var busyOpen = open
    busyOpen.busyMilliseconds = 5_000
    await store.send(.snapshotRefreshed(.init(
      projects: [], sessions: [busyOpen, other] + extras, activeSessionIDs: [open.id]
    )))
    #expect(store.state.activeSessionIDs.contains(open.id))
    #expect(store.state.sessionActivity?.generation == 1)
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    #expect(store.state.sessionActivity?.settledItems == nil)
    #expect(await eventually { script.cancelled.value == 1 })
    #expect(store.state.backgroundTranscriptReads[open.id] == nil)
    #expect(store.state.transcriptSlots[open.id] == nil)
    for _ in 0..<20 { await Task.yield() }
    #expect(script.calls.value == 1, "No replacement terminal GET runs during B")
    #expect(store.state.sessionActivity?.content.phase == .working)
    #expect(!pushes.value.contains { $0?.phase == .done || $0?.phase == .failed })
    await store.skipInFlightEffects(strict: false)
  }

  /// A snapshot-end terminal read for an uncached session survives a late
  /// invalidation dirty and non-adoptable, so its stale answer earns the one
  /// bounded follow-up and settles without any later external trigger.
  @Test
  func anUncachedSnapshotEndReadSurvivesAnInvalidationAndFollowsUpOnce() async {
    let script = ScriptedTranscript(hold: { $0 == 1 || $0 == 2 }) { call in
      call == 2 ? .success(failedReply) : .success(partialReply)
    }
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[other.id] = [.userText(id: "o1", text: "Other")]
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.transcript = { _, id, _ throws(OpenCodeClientError) in
        #expect(id == open.id)
        return try await script.read()
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [open, other], activeSessionIDs: [])
      }
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, other], activeSessionIDs: [])))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(await eventually { script.calls.value == 1 })
    #expect(store.state.transcriptCache[open.id] == nil)
    #expect(store.state.backgroundTranscriptReads[open.id]?.isFetching == true)
    let startedVersion = store.state.transcriptSlots[open.id]?.version

    await store.send(.serverEvent(.messageInvalidated(sessionID: open.id)))
    #expect(store.state.backgroundTranscriptReads[open.id]?.isFetching == true)
    #expect(script.cancelled.value == 0)
    #expect(store.state.transcriptSlots[open.id]?.version == (startedVersion ?? 0) + 1)
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)

    script.releaseNext()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)
    #expect(await eventually { script.calls.value == 2 })
    #expect(store.state.backgroundTranscriptReads[open.id]?.isFollowUp == true)

    script.releaseNext()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.content.phase == .failed)
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    #expect(script.calls.value == 2)
    #expect(!pushes.value.contains { $0?.phase == .done })
    await store.skipInFlightEffects(strict: false)
  }

  /// A terminal answer arriving while the followed session is active never
  /// settles the active run Done, even if its demand still waits.
  @Test
  func aTerminalAnswerCannotSettleAnActiveFollowedSession() async {
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = partialReply
    var slot = SyncSlot()
    _ = slot.begin(epoch: state.streamEpoch)
    state.transcriptSlots[open.id] = slot
    state.backgroundTranscriptReads[open.id] = .fetching()
    state.sessionActivity?.awaitsFinalReply = true
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.cachedTranscriptRefreshed(sessionID: open.id, items: failedReply))
    #expect(store.state.sessionActivity?.settledItems == nil)
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)
    #expect(!pushes.value.contains { $0?.phase == .failed || $0?.phase == .done })
    await store.skipInFlightEffects()
  }

  /// A background idle-wait read that finishes after a new run started on
  /// the followed session is stale: it can never restore the prior run's
  /// settled preview over the active run.
  @Test
  func aBackgroundWaitResultFromAPriorRunCannotSettleANewRun() async {
    let aItems = reply("A done")
    let waitGate = LockIsolated<AsyncStream<Void>.Continuation?>(nil)
    let store = TestStore(initialState: following(sawServerRun: true, active: true)) { HomeFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.waitForIdle = OpenCodeClient.idleNow
      $0.openCodeClient.transcript = { _, id, limit in
        #expect(id == open.id)
        #expect(limit == SessionLiveActivity.settledReadLimit)
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        waitGate.setValue(continuation)
        await withTaskCancellationHandler {
          for await _ in stream { break }
        } onCancel: {
          continuation.finish()
        }
        return aItems
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [open, other], activeSessionIDs: [])
      }
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.sceneEnteredBackground) {
      $0.connection.isInBackground = true
      $0.appLeft(at: Date(timeIntervalSince1970: 0))
    }
    #expect(await eventually { waitGate.value != nil })
    #expect(store.state.sessionActivity?.generation == 0)

    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    await store.send(.serverEvent(.executionStarted(sessionID: open.id)))
    #expect(store.state.activeSessionIDs.contains(open.id))
    #expect(store.state.sessionActivity?.generation == 1)
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    #expect(store.state.sessionActivity?.settledItems == nil)

    waitGate.withValue { $0?.finish() }
    await store.receive(.sessionActivitySettled(sessionID: open.id, generation: 0, items: aItems))
    #expect(store.state.sessionActivity?.settledItems == nil)
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    #expect(store.state.sessionActivity?.content.phase == .working)
    #expect(store.state.sessionActivity?.generation == 1)
    await store.skipInFlightEffects(strict: false)
  }

  /// Finishing another session's read while the followed session's terminal
  /// GET is in flight must not trim that read's slot and turn its answer into
  /// `.ignored`; once the uncached read finishes and is evicted, its idle slot
  /// is cleaned up.
  @Test
  func anotherSessionsPublishDoesNotEvictAnInFlightTerminalReadSlot() async {
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.sessionSnapshotOrder = []
    var extras: [OpenCodeSession] = []
    for index in 0..<8 {
      let id = "ses_cached_\(index)"
      let extra = OpenCodeSession(
        id: id, title: "Cached \(index)", projectID: "p", directory: "/work",
        updatedAt: Date(timeIntervalSince1970: 2_100 + Double(index))
      )
      extras.append(extra)
      state.transcriptCache[id] = [.userText(id: "c\(index)", text: "Cached")]
      state.transcriptSlots[id] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
      state.attentionSessionIDs.insert(id)
    }
    state.sessions.append(contentsOf: extras)
    let gate = LockIsolated<AsyncStream<Void>.Continuation?>(nil)
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.transcript = { _, id, _ throws(OpenCodeClientError) in
        if id == open.id {
          let (stream, continuation) = AsyncStream<Void>.makeStream()
          gate.setValue(continuation)
          await withTaskCancellationHandler {
            for await _ in stream { break }
          } onCancel: {
            continuation.finish()
          }
          return failedReply
        }
        #expect(id == other.id)
        return [.userText(id: "o1", text: "Other")]
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [open, other], activeSessionIDs: [])
      }
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(await eventually { gate.value != nil })
    #expect(store.state.transcriptSlots[open.id]?.isInFlight == true)
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)

    await store.send(.drawerRowPressed(other.id))
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.transcriptSlots[other.id] == nil, "The published read was evicted and its idle slot removed")
    #expect(store.state.transcriptSlots[open.id]?.isInFlight == true, "The in-flight terminal read keeps its slot")

    gate.withValue { $0?.finish() }
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.content.phase == .failed)
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    #expect(store.state.sessionActivity?.settledItems?.last?.id == failedReply.last?.id)
    #expect(store.state.transcriptCache[open.id] == nil, "Higher-priority caches evicted the uncached session")
    #expect(store.state.transcriptSlots[open.id] == nil, "Its finished, uncached slot is cleaned up")
    await store.skipInFlightEffects()
  }

}
