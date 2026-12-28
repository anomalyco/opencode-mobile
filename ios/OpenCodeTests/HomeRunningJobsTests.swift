import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Server-wide background jobs (`GET /api/experimental/job?status=running` and
/// `experimental.job.updated`) keeping sessions Working in the drawer, Catch Up,
/// notices, and the app icon badge without altering execution-only state.
@MainActor
struct HomeRunningJobsTests {
  private let server = OpenCodeServer(url: "https://jobs.example", username: "", password: "")

  private func session(
    _ id: String,
    parent: String? = nil,
    directory: String = "/app",
    idle: Int64? = 1_000,
    viewed: Int64? = 1_000
  ) -> OpenCodeSession {
    OpenCodeSession(
      id: id,
      title: id,
      projectID: directory,
      directory: directory,
      updatedAt: Date(timeIntervalSince1970: 10),
      idleMilliseconds: idle,
      viewedMilliseconds: viewed,
      parentID: parent
    )
  }

  private func job(
    _ id: String,
    _ kind: OpenCodeJob.Kind?,
    session: String = "ses_root",
    child: String? = nil,
    running: Bool = true,
    persistent: Bool = false
  ) -> OpenCodeJob {
    OpenCodeJob(
      id: id,
      kind: kind,
      sessionID: session,
      childSessionID: child,
      isRunning: running,
      isPersistent: persistent,
      startedAt: Date(timeIntervalSince1970: 1)
    )
  }

  @Test func decodesPersistentFlagAndMatchesWorkingBackgroundContract() throws {
    func decode(_ info: String) throws -> OpenCodeJob {
      let frame = #"{"type":"experimental.job.updated","data":{"info":"# + info + #"}}"#
      let event = try OpenCodeClient.decodeStreamFrame(Data(frame.utf8), decoder: JSONDecoder())
      guard case let .jobUpdated(decoded) = event else {
        Issue.record("Expected jobUpdated event")
        throw OpenCodeClientError(message: "Unexpected event")
      }
      return decoded
    }

    let omitted = try decode(#"{"kind":"shell","id":"j1","sessionID":"ses_root","status":"running","time":{"started":1000}}"#)
    #expect(!omitted.isPersistent)
    #expect(omitted.isWorkingBackground)

    let nonPersistent = try decode(#"{"kind":"shell","id":"j2","sessionID":"ses_root","status":"running","persistent":false,"time":{"started":1000}}"#)
    #expect(!nonPersistent.isPersistent)
    #expect(nonPersistent.isWorkingBackground)

    let persistent = try decode(#"{"kind":"shell","id":"j3","sessionID":"ses_root","status":"running","persistent":true,"time":{"started":1000}}"#)
    #expect(persistent.isPersistent)
    #expect(!persistent.isWorkingBackground)

    #expect(job("cm", .codemode).isWorkingBackground)
    #expect(!job("cm_done", .codemode, running: false).isWorkingBackground)
    #expect(!job("sh_done", .shell, running: false).isWorkingBackground)
    #expect(!job("img", .image).isWorkingBackground)
    #expect(!job("vid", .video).isWorkingBackground)
    #expect(!job("sub", .subagent, child: "ses_child").isWorkingBackground)
    #expect(!job("unk", nil).isWorkingBackground)
  }

  @Test func allRunningJobsOmitsSessionIDAndFiltersCompleted() async throws {
    let fixture = WireFixture { _ in
      .json(
        status: 200,
        body: #"{"data":[{"kind":"codemode","id":"cm_1","sessionID":"ses_a","status":"running","time":{"started":1000}},{"kind":"shell","id":"sh_1","sessionID":"ses_b","status":"running","persistent":true,"time":{"started":1000}},{"kind":"codemode","id":"cm_2","sessionID":"ses_c","status":"completed","time":{"started":1000}}]}"#
      )
    }
    defer { fixture.close() }

    let jobs = try await OpenCodeClient.liveValue.allRunningJobs(fixture.server)
    #expect(jobs == [
      job("cm_1", .codemode, session: "ses_a"),
      job("sh_1", .shell, session: "ses_b", persistent: true),
    ])
    #expect(fixture.requests.map(\.route) == ["GET /api/experimental/job"])
    #expect(fixture.requests.first?.queryItems == [URLQueryItem(name: "status", value: "running")])
  }

  @Test func codemodeAndNonPersistentShellShowRunningWhileKeepingExecutionSeparate() async {
    let open = session("ses_open")
    let unread = session("ses_unread", directory: "/api", idle: 2_000, viewed: 1_000)
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [open, unread], activeSessionIDs: [])
    )
    state.sessionDetail = state.makeDetail(for: open, cachedItems: [])
    state.hasConnected = true
    state.noticeReadiness = .settled

    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.inAppNoticeSettings.mode = { .all }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Unopened unread session running a Code Mode script shows running, stays out
    // of Catch Up / drawer badge / notices / app badge, and stays out of activeSessionIDs.
    await store.send(.serverEvent(.jobUpdated(job("cm_1", .codemode, session: unread.id))))
    #expect(store.state.activeSessionIDs.isEmpty)
    #expect(store.state.indicator(for: unread) == .running)
    #expect(!store.state.statusSnapshot().needsCatchUp(unread))
    #expect(store.state.drawerBadge(excluding: open.id) == nil)
    #expect(store.state.appBadgePublication.ledger?.sessionIDs == [])
    let noticeWhileRunning = withDependencies {
      $0.inAppNoticeSettings.mode = { .all }
    } operation: {
      HomeFeature().noticeInput(store.state).signal
    }
    #expect(noticeWhileRunning.sessions[unread.id]?.unread == false)

    // Open session running a non-persistent shell shows running in Recents,
    // while its SessionFeature.State.isRunning stays false (composer Stop stays off).
    await store.send(.serverEvent(.jobUpdated(job("sh_1", .shell, session: open.id, persistent: false))))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.indicator(for: open) == .running)
    #expect(store.state.sessionDetail?.isRunning == false)

    // Attention still outranks running.
    await store.send(.attentionRefreshed([unread.id]))
    #expect(store.state.indicator(for: unread) == .attention)
    await store.send(.attentionRefreshed([]))

    // Completing the script flips the unread session back to unread and into Catch Up.
    await store.send(.serverEvent(.jobUpdated(job("cm_1", .codemode, session: unread.id, running: false))))
    #expect(store.state.indicator(for: unread) == .unread)
    #expect(store.state.statusSnapshot().needsCatchUp(unread))
    #expect(store.state.drawerBadge(excluding: open.id) == .unread)
    #expect(store.state.appBadgePublication.ledger?.sessionIDs == [unread.id])
    let noticeAfterDone = withDependencies {
      $0.inAppNoticeSettings.mode = { .all }
    } operation: {
      HomeFeature().noticeInput(store.state).signal
    }
    #expect(noticeAfterDone.sessions[unread.id]?.unread == true)

    // Completing the shell flips the viewed session back to none.
    await store.send(.serverEvent(.jobUpdated(job("sh_1", .shell, session: open.id, running: false))))
    #expect(store.state.indicator(for: open) == .none)

    // Persistent shells, image, and video jobs never mark a row running.
    await store.send(.serverEvent(.jobUpdated(job("dev", .shell, session: open.id, persistent: true))))
    await store.send(.serverEvent(.jobUpdated(job("img", .image, session: open.id))))
    await store.send(.serverEvent(.jobUpdated(job("vid", .video, session: open.id))))
    #expect(store.state.runningJobs.isEmpty)
    #expect(store.state.indicator(for: open) == .none)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func childSessionJobResolvesAncestryAndRollsUpToRoot() async {
    let root = session("ses_root")
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [root], activeSessionIDs: [])
    )
    state.sessionDetail = nil
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.activeSessionParents = { _, ids, _ in
        ids.contains("ses_child") ? ["ses_child": root.id] : [:]
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.jobUpdated(job("cm_child", .codemode, session: "ses_child"))))
    await store.receive(\.activeAncestryResolved)
    #expect(store.state.indicator(for: root) == .running)
    #expect(store.state.activeSessionIDs.isEmpty)

    await store.send(.serverEvent(.jobUpdated(job("cm_child", .codemode, session: "ses_child", running: false))))
    #expect(store.state.indicator(for: root) == .none)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func jobUpdatedRacingInFlightRefreshWins() async {
    let root = session("ses_root")
    let other = session("ses_other", directory: "/api")
    let stale = job("cm_stale", .codemode, session: root.id)
    let fresh = job("cm_fresh", .codemode, session: other.id)
    let listed = AsyncStream<[OpenCodeJob]>.makeStream()

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [root, other], activeSessionIDs: [])
    )
    state.sessionDetail = nil
    state.runningJobs = [stale.id: stale]

    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.events = { _ in AsyncThrowingStream { _ in } }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.allRunningJobs = { _ throws(OpenCodeClientError) in
        for await jobs in listed.stream { return jobs }
        throw OpenCodeClientError(message: "Closed")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.task)
    // While the read is in flight, the old job finishes and a new one starts.
    await store.send(.serverEvent(.jobUpdated(job("cm_stale", .codemode, session: root.id, running: false))))
    await store.send(.serverEvent(.jobUpdated(fresh)))

    // The stale HTTP response still lists cm_stale and omits cm_fresh.
    listed.continuation.yield([stale])
    listed.continuation.finish()
    await store.receive(\.runningJobsRefreshed)

    #expect(store.state.runningJobs == [fresh.id: fresh])
    #expect(store.state.indicator(for: root) == .none)
    #expect(store.state.indicator(for: other) == .running)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func unsupportedServerAndTransientFailureAreBestEffort() async {
    let root = session("ses_root")
    let existing = job("cm_1", .codemode, session: root.id)
    let status = LockIsolated(500)

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [root], activeSessionIDs: [])
    )
    state.sessionDetail = nil
    state.runningJobs = [existing.id: existing]

    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.allRunningJobs = { _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Error", statusCode: status.value)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Transient 500 keeps live state and does not break Home refresh.
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [root], activeSessionIDs: [])))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.isConnected)
    #expect(store.state.runningJobs == [existing.id: existing])

    // 404 from an older server clears stale tracked jobs without failing Home.
    status.setValue(404)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [root], activeSessionIDs: [])))
    await store.receive(\.runningJobsRefreshed)
    #expect(store.state.isConnected)
    #expect(store.state.runningJobs.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func clearsJobsOnPurgeServerSwitchAndExpiredActivity() async {
    let root = session("ses_root")
    let other = session("ses_other", directory: "/api")
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(
        projects: [],
        sessions: [root, other],
        activeSessionIDs: [],
        activeSessionParents: ["ses_child": root.id]
      )
    )
    state.sessionDetail = nil
    state.runningJobs = [
      "cm_root": job("cm_root", .codemode, session: root.id),
      "cm_child": job("cm_child", .codemode, session: "ses_child"),
      "cm_other": job("cm_other", .codemode, session: other.id),
    ]

    // Deleting a root removes its own and its known child's jobs.
    state.purgeSession(root.id)
    #expect(Set(state.runningJobs.keys) == ["cm_other"])

    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeSnapshot = { _ in .init(projects: [], sessions: [other], activeSessionIDs: []) }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Expiring last-known activity after disconnect clears remaining jobs.
    await store.send(.lastKnownActivityExpired)
    #expect(store.state.runningJobs.isEmpty)

    // Connecting to a different server clears jobs and ignores stale server responses.
    await store.send(.serverEvent(.jobUpdated(job("cm_other", .codemode, session: other.id))))
    #expect(!store.state.runningJobs.isEmpty)
    let secondServer = OpenCodeServer(url: "https://other.example", username: "", password: "")
    await store.send(.serverConnected(secondServer))
    #expect(store.state.runningJobs.isEmpty)
    await store.send(.runningJobsRefreshed(serverID: server.persistenceID, [job("cm_other", .codemode, session: other.id)]))
    #expect(store.state.runningJobs.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func doneNoticeFiresWhenBackgroundJobEndsUnlessReadOrReconnected() async {
    let open = session("ses_open")
    let bg = session("ses_bg", directory: "/api", idle: 1_000, viewed: 1_000)
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [open, bg], activeSessionIDs: [])
    )
    state.sessionDetail = state.makeDraft(reason: "test")
    state.hasConnected = true
    state.isEventStreamLive = true
    state.noticeReadiness = .settled
    state.isDrawerOpen = false
    state.sessionDetail?.isVisible = true
    let initialJob = job("cm_1", .codemode, session: bg.id)
    state.runningJobs = [initialJob.id: initialJob]

    let clock = TestClock()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.inAppNoticeSettings.mode = { .all }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.allRunningJobs = { _ in [initialJob] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Execution finishes (idle advances 1000 -> 2000) while cm_1 still runs:
    // no Done notice yet, watermark is deferred.
    let finished = session("ses_bg", directory: "/api", idle: 2_000, viewed: 1_000)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, finished], activeSessionIDs: [])))
    await store.receive(\.runningJobsRefreshed)
    #expect(store.state.inAppNotice == nil)
    #expect(store.state.pendingDoneNoticeIdle[bg.id] == 2_000)

    // When the last job finishes and the session is still unread, Done fires.
    await store.send(.serverEvent(.jobUpdated(job("cm_1", .codemode, session: bg.id, running: false))))
    #expect(store.state.inAppNotice?.events == [.init(sessionID: bg.id, title: bg.title, kind: .done)])
    #expect(store.state.pendingDoneNoticeIdle.isEmpty)

    // Read elsewhere while a second job runs drops the deferred watermark.
    await store.send(.serverEvent(.jobUpdated(job("cm_2", .codemode, session: bg.id))))
    let finished2 = session("ses_bg", directory: "/api", idle: 3_000, viewed: 1_000)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, finished2], activeSessionIDs: [])))
    #expect(store.state.pendingDoneNoticeIdle[bg.id] == 3_000)
    await store.send(.serverEvent(.sessionViewChanged(sessionID: bg.id, idle: 3_000)))
    #expect(store.state.pendingDoneNoticeIdle.isEmpty)
    await store.send(.serverEvent(.jobUpdated(job("cm_2", .codemode, session: bg.id, running: false))))
    #expect(store.state.inAppNotice == nil)

    // Reconnect (unsettling notices) drops a deferred watermark so it isn't stale news.
    await store.send(.serverEvent(.jobUpdated(job("cm_3", .codemode, session: bg.id))))
    let finished3 = session("ses_bg", directory: "/api", idle: 4_000, viewed: 3_000)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, finished3], activeSessionIDs: [])))
    #expect(store.state.pendingDoneNoticeIdle[bg.id] == 4_000)
    await store.send(.connectionLost)
    #expect(store.state.pendingDoneNoticeIdle.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func voiceSessionBoardRepublishesOnJobStartAndFinish() async throws {
    let open = session("ses_open")
    let other = session("ses_other", directory: "/api")
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [open, other], activeSessionIDs: [])
    )
    state.sessionDetail = state.makeDetail(for: open, cachedItems: [])
    var voice = VoiceFeature.State(server: server, session: open)
    voice.phase = .live
    state.sessionDetail?.voice = voice

    let boardClient = VoiceSessionBoardClient.inMemory()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.voiceSessionBoard = boardClient
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.jobUpdated(job("cm_1", .codemode, session: other.id))))
    let afterStart = try #require(boardClient.current(server.persistenceID))
    #expect(afterStart.busyIDs == [other.id])
    #expect(store.state.sessionDetail?.voice?.replyWatch.activeSessionIDs.isEmpty == true)

    await store.send(.serverEvent(.jobUpdated(job("cm_1", .codemode, session: other.id, running: false))))
    let afterEnd = try #require(boardClient.current(server.persistenceID))
    #expect(afterEnd.busyIDs.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func failedOptimisticDeleteReflectsJobStartsAndFinishesWhileHidden() async {
    let target = session("ses_target")
    let initial = job("cm_old", .codemode, session: target.id)
    let started = job("cm_new", .codemode, session: target.id)
    let deleteGate = AsyncStream<Void>.makeStream()

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [target], activeSessionIDs: [])
    )
    state.sessionDetail = nil
    state.runningJobs = [initial.id: initial]

    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.deleteSession = { _, _ throws(OpenCodeClientError) in
        for await _ in deleteGate.stream { break }
        throw OpenCodeClientError(message: "Server busy", statusCode: 500)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.deleteSessionTapped(target.id))
    await store.send(.deleteSessionConfirmed)
    #expect(store.state.sessions.isEmpty)
    #expect(store.state.unattributedActiveSessionIDs.isEmpty)

    // While hidden, cm_old finishes (and a refresh clears tombstones) and cm_new starts.
    await store.send(.serverEvent(.jobUpdated(job("cm_old", .codemode, session: target.id, running: false))))
    await store.send(.runningJobsRefreshed(serverID: server.persistenceID, []))
    await store.send(.serverEvent(.jobUpdated(started)))

    deleteGate.continuation.yield(())
    deleteGate.continuation.finish()
    await store.receive(\.deleteSessionResponse)

    #expect(store.state.sessions.map(\.id) == [target.id])
    #expect(store.state.runningJobs == [started.id: started])
    #expect(store.state.indicator(for: target) == .running)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func deletingChildDuringInFlightJobsReadDropsPreviouslyUnknownJob() async {
    let root = session("ses_root")
    let listed = AsyncStream<[OpenCodeJob]>.makeStream()

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(
        projects: [],
        sessions: [root],
        activeSessionIDs: [],
        activeSessionParents: ["ses_child": root.id, "ses_grand": "ses_child"]
      )
    )
    state.sessionDetail = nil

    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.events = { _ in AsyncThrowingStream { _ in } }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.allRunningJobs = { _ throws(OpenCodeClientError) in
        for await jobs in listed.stream { return jobs }
        throw OpenCodeClientError(message: "Closed")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.task)
    await store.send(.serverEvent(.sessionDeleted(sessionID: "ses_child")))

    // Pre-deletion response lists previously unknown jobs for the deleted child and grandchild.
    listed.continuation.yield([
      job("cm_child", .codemode, session: "ses_child"),
      job("cm_grand", .codemode, session: "ses_grand"),
    ])
    listed.continuation.finish()
    await store.receive(\.runningJobsRefreshed)

    #expect(store.state.runningJobs.isEmpty)
    #expect(store.state.indicator(for: root) == .none)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func transientJobsFailureRetriesAfterNoticesSettleWithoutDuplicateFetches() async {
    let root = session("ses_root")
    let stale = job("cm_stale", .codemode, session: root.id)
    let calls = LockIsolated(0)
    let secondRead = AsyncStream<[OpenCodeJob]>.makeStream()

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [root], activeSessionIDs: [])
    )
    state.sessionDetail = nil
    state.hasConnected = true
    state.isEventStreamLive = true
    state.noticeReadiness = .unsettled
    state.runningJobs = [stale.id: stale]

    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.allRunningJobs = { _ throws(OpenCodeClientError) in
        let attempt = calls.withValue { $0 += 1; return $0 }
        if attempt == 1 {
          throw OpenCodeClientError(message: "Unavailable", statusCode: 503)
        }
        for await jobs in secondRead.stream { return jobs }
        throw OpenCodeClientError(message: "Closed")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // First refresh settles notices on a live stream, while allRunningJobs fails transiently.
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [root], activeSessionIDs: [])))
    await store.receive(\.attentionRefreshed)
    await store.finish()
    #expect(store.state.noticeReadiness == .settled)
    #expect(store.state.runningJobs == [stale.id: stale])
    #expect(store.state.jobsRefreshGate.baseline == .needed)
    #expect(calls.value == 1)

    // Next snapshotRefreshed retries even though notices are already settled on a live stream.
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [root], activeSessionIDs: [])))
    #expect(store.state.jobsRefreshGate.baseline == .syncing)
    // A concurrent snapshotRefreshed while syncing does not start a duplicate fetch.
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [root], activeSessionIDs: [])))
    #expect(calls.value == 2)

    secondRead.continuation.yield([])
    secondRead.continuation.finish()
    await store.receive(\.runningJobsRefreshed)
    #expect(store.state.runningJobs.isEmpty)
    #expect(store.state.jobsRefreshGate.baseline == .synced)

    // Once synced on a live stream, subsequent snapshots do not re-fetch jobs.
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [root], activeSessionIDs: [])))
    await store.skipInFlightEffects(strict: false)
    #expect(calls.value == 2)
  }

  @Test func unsupportedJobsEndpointDoesNotRetryUntilReconnect() async {
    for code in [404, 405, 501] {
      let root = session("ses_root")
      let stale = job("cm_stale", .codemode, session: root.id)
      let calls = LockIsolated(0)

      var state = HomeFeature.State(
        server: server,
        snapshot: .init(projects: [], sessions: [root], activeSessionIDs: [])
      )
      state.sessionDetail = nil
      state.hasConnected = true
      state.isEventStreamLive = false
      state.runningJobs = [stale.id: stale]

      let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
        $0.continuousClock = ImmediateClock()
        $0.openCodeClient.homeSnapshot = { _ in .init(projects: [], sessions: [root], activeSessionIDs: []) }
        $0.openCodeClient.transcript = { _, _, _ in [] }
        $0.openCodeClient.homeAttention = { _, _, _ in [] }
        $0.openCodeClient.allRunningJobs = { _ throws(OpenCodeClientError) in
          calls.withValue { $0 += 1 }
          throw OpenCodeClientError(message: "Unsupported", statusCode: code)
        }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)

      await store.send(.snapshotRefreshed(.init(projects: [], sessions: [root], activeSessionIDs: [])))
      await store.receive(\.runningJobsRefreshed)
      #expect(store.state.runningJobs.isEmpty)
      #expect(store.state.jobsRefreshGate.baseline == .unsupported)
      #expect(calls.value == 1)

      // Later snapshots do not spam retries, even while the event stream is not live.
      await store.send(.snapshotRefreshed(.init(projects: [], sessions: [root], activeSessionIDs: [])))
      await store.send(.snapshotRefreshed(.init(projects: [], sessions: [root], activeSessionIDs: [])))
      await store.finish()
      #expect(calls.value == 1)

      // Reconnecting resets the baseline so the next snapshot probes once more.
      await store.send(.serverEvent(.connected))
      #expect(store.state.jobsRefreshGate.baseline == .needed)
      await store.receive(\.snapshotRefreshed)
      await store.finish()
      #expect(calls.value == 2)
      #expect(store.state.jobsRefreshGate.baseline == .unsupported)
    }
  }

  @Test(arguments: [
    "running", "empty", "failed",
    "child-root", "child-unrelated", "child-empty", "child-failed", "child-disconnected",
  ])
  func doneNoticeDefersWhileJobsBaselineIsSyncing(_ outcome: String) async {
    let open = session("ses_open")
    let bg = session("ses_bg", directory: "/api", idle: 1_000, viewed: 1_000)
    let runningJob = job("cm_1", .codemode, session: bg.id)
    let childJob = job("cm_child", .codemode, session: "ses_child")
    let gate = AsyncStream<Result<[OpenCodeJob], OpenCodeClientError>>.makeStream()
    let ancestryGate = AsyncStream<Result<[String: String], OpenCodeClientError>>.makeStream()
    let announcements = LockIsolated<[String]>([])

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [open, bg], activeSessionIDs: [])
    )
    state.sessionDetail = state.makeDraft(reason: "test")
    state.sessionDetail?.isVisible = true
    state.hasConnected = true
    state.isEventStreamLive = true
    state.noticeReadiness = .unsettled
    state.isDrawerOpen = false

    let clock = TestClock()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.inAppNoticeSettings.mode = { .all }
      $0.accessibilityAnnouncer = .init { text, _ in
        announcements.withValue { $0.append(text) }
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.allRunningJobs = { _ throws(OpenCodeClientError) in
        for await result in gate.stream { return try result.get() }
        throw OpenCodeClientError(message: "Closed")
      }
      $0.openCodeClient.activeSessionParents = { _, _, _ throws(OpenCodeClientError) in
        for await result in ancestryGate.stream { return try result.get() }
        throw OpenCodeClientError(message: "Closed", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    // Reconnect snapshot starts the jobs read; attention settles first while jobs stay suspended.
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, bg], activeSessionIDs: [])))
    await clock.advance(by: .milliseconds(200))
    await store.receive(\.attentionRefreshed)
    #expect(store.state.noticeReadiness == .settled)
    #expect(store.state.jobsRefreshGate.baseline == .syncing)

    // A later snapshot advances bg's idle watermark while jobs are still syncing: Done waits.
    let finished = session("ses_bg", directory: "/api", idle: 2_000, viewed: 1_000)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, finished], activeSessionIDs: [])))
    #expect(store.state.inAppNotice == nil)
    #expect(announcements.value.isEmpty)
    #expect(store.state.noticedEvents.isEmpty)
    #expect(store.state.pendingDoneNoticeIdle[bg.id] == 2_000)

    switch outcome {
    case "running":
      gate.continuation.yield(.success([runningJob]))
      gate.continuation.finish()
      await store.receive(\.runningJobsRefreshed)
      #expect(!store.state.jobsRefreshGate.isAwaitingAncestry)
      #expect(store.state.inAppNotice == nil)
      #expect(announcements.value.isEmpty)
      #expect(store.state.noticedEvents.isEmpty)
      #expect(store.state.pendingDoneNoticeIdle[bg.id] == 2_000)

      // Once the job finishes on the synced live stream, Done fires and no delta is retained.
      await store.send(.serverEvent(.jobUpdated(job("cm_1", .codemode, session: bg.id, running: false))))
      #expect(store.state.inAppNotice?.events == [.init(sessionID: bg.id, title: bg.title, kind: .done)])
      #expect(announcements.value == ["ses_bg, Done"])
      #expect(store.state.pendingDoneNoticeIdle.isEmpty)
      #expect(store.state.jobChangesDuringRefresh.isEmpty)

    case "child-root", "child-unrelated", "child-empty", "child-failed", "child-disconnected":
      // An unknown child session owns the running job: Done stays held while ancestry resolves.
      gate.continuation.yield(.success([childJob]))
      gate.continuation.finish()
      await store.receive(\.runningJobsRefreshed)
      #expect(store.state.jobsRefreshGate.baseline == .synced)
      #expect(store.state.jobsRefreshGate.isAwaitingAncestry)
      #expect(store.state.inAppNotice == nil)
      #expect(announcements.value.isEmpty)
      #expect(store.state.noticedEvents.isEmpty)
      #expect(store.state.pendingDoneNoticeIdle[bg.id] == 2_000)

      switch outcome {
      case "child-root":
        ancestryGate.continuation.yield(.success(["ses_child": bg.id]))
        ancestryGate.continuation.finish()
        await store.receive(\.activeAncestryResolved)
        #expect(!store.state.jobsRefreshGate.isAwaitingAncestry)
        #expect(store.state.inAppNotice == nil)
        #expect(announcements.value.isEmpty)
        #expect(store.state.noticedEvents.isEmpty)
        #expect(store.state.pendingDoneNoticeIdle[bg.id] == 2_000)

        await store.send(.serverEvent(.jobUpdated(job("cm_child", .codemode, session: "ses_child", running: false))))
        #expect(store.state.inAppNotice?.events == [.init(sessionID: bg.id, title: bg.title, kind: .done)])
        #expect(announcements.value == ["ses_bg, Done"])
        #expect(store.state.pendingDoneNoticeIdle.isEmpty)

      case "child-unrelated":
        ancestryGate.continuation.yield(.success(["ses_child": open.id]))
        ancestryGate.continuation.finish()
        await store.receive(\.activeAncestryResolved)
        #expect(!store.state.jobsRefreshGate.isAwaitingAncestry)
        #expect(store.state.inAppNotice?.events == [.init(sessionID: bg.id, title: bg.title, kind: .done)])
        #expect(announcements.value == ["ses_bg, Done"])
        #expect(store.state.pendingDoneNoticeIdle.isEmpty)

      case "child-empty":
        ancestryGate.continuation.yield(.success([:]))
        ancestryGate.continuation.finish()
        await store.receive(\.activeAncestryResolved)
        #expect(!store.state.jobsRefreshGate.isAwaitingAncestry)
        #expect(store.state.inAppNotice?.events == [.init(sessionID: bg.id, title: bg.title, kind: .done)])
        #expect(announcements.value == ["ses_bg, Done"])
        #expect(store.state.pendingDoneNoticeIdle.isEmpty)

      case "child-failed":
        ancestryGate.continuation.yield(.failure(OpenCodeClientError(message: "Not found", statusCode: 404)))
        ancestryGate.continuation.finish()
        await store.receive(\.activeAncestryResolved)
        #expect(!store.state.jobsRefreshGate.isAwaitingAncestry)
        #expect(store.state.inAppNotice?.events == [.init(sessionID: bg.id, title: bg.title, kind: .done)])
        #expect(announcements.value == ["ses_bg, Done"])
        #expect(store.state.pendingDoneNoticeIdle.isEmpty)

      default:
        await store.send(.connectionLost)
        #expect(!store.state.jobsRefreshGate.isAwaitingAncestry)
        #expect(store.state.inAppNotice == nil)
        #expect(announcements.value.isEmpty)
        ancestryGate.continuation.finish()
      }

    case "empty":
      gate.continuation.yield(.success([]))
      gate.continuation.finish()
      await store.receive(\.runningJobsRefreshed)
      #expect(store.state.jobsRefreshGate.baseline == .synced)
      #expect(store.state.inAppNotice?.events == [.init(sessionID: bg.id, title: bg.title, kind: .done)])
      #expect(announcements.value == ["ses_bg, Done"])
      #expect(store.state.pendingDoneNoticeIdle.isEmpty)

    default:
      gate.continuation.yield(.failure(OpenCodeClientError(message: "Unavailable", statusCode: 503)))
      gate.continuation.finish()
      await store.receive(\.runningJobsRefreshed)
      #expect(store.state.jobsRefreshGate.baseline == .needed)
      #expect(store.state.inAppNotice?.events == [.init(sessionID: bg.id, title: bg.title, kind: .done)])
      #expect(announcements.value == ["ses_bg, Done"])
      #expect(store.state.pendingDoneNoticeIdle.isEmpty)
    }
    await store.skipInFlightEffects(strict: false)
  }

  @Test(arguments: ["interrupt-lookup", "arrive-during-load"])
  func doneNoticeStaysHeldAcrossForegroundTranscriptLoad(_ ordering: String) async {
    let open = session("ses_open")
    let bg = session("ses_bg", directory: "/api", idle: 1_000, viewed: 1_000)
    let childJob = job("cm_child", .codemode, session: "ses_child")
    let jobsGate = AsyncStream<[OpenCodeJob]>.makeStream()
    let openTranscriptGate = AsyncStream<[OpenCodeTranscriptItem]>.makeStream()
    let holdOpenTranscript = LockIsolated(false)
    let ancestryContinuations = LockIsolated<[AsyncStream<[String: String]>.Continuation]>([])
    let announcements = LockIsolated<[String]>([])

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [open, bg], activeSessionIDs: [])
    )
    state.sessionDetail = state.makeDraft(reason: "test")
    state.sessionDetail?.isVisible = true
    state.hasConnected = true
    state.isEventStreamLive = true
    state.noticeReadiness = .unsettled
    state.isDrawerOpen = false

    let clock = TestClock()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.inAppNoticeSettings.mode = { .all }
      $0.accessibilityAnnouncer = .init { text, _ in
        announcements.withValue { $0.append(text) }
      }
      $0.date = .constant(Date(timeIntervalSince1970: 1_000))
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.getSession = { _, _ in open }
      $0.openCodeClient.sessionFamily = { _, root in
        let (never, _) = AsyncStream<Void>.makeStream()
        for await _ in never {}
        return .init(sessions: [root], activeSessionIDs: [])
      }
      $0.openCodeClient.runningShells = { _, _ in
        let (never, _) = AsyncStream<Void>.makeStream()
        for await _ in never {}
        return []
      }
      $0.openCodeClient.runningJobs = { _, _ in
        let (never, _) = AsyncStream<Void>.makeStream()
        for await _ in never {}
        return []
      }
      $0.openCodeClient.transcript = { _, sessionID, _ throws(OpenCodeClientError) in
        if sessionID == open.id, holdOpenTranscript.value {
          for await items in openTranscriptGate.stream { return items }
        } else {
          let (never, _) = AsyncStream<Void>.makeStream()
          for await _ in never {}
        }
        throw OpenCodeClientError(message: "Closed")
      }
      $0.openCodeClient.allRunningJobs = { _ throws(OpenCodeClientError) in
        for await jobs in jobsGate.stream { return jobs }
        throw OpenCodeClientError(message: "Closed")
      }
      $0.openCodeClient.activeSessionParents = { _, _, _ throws(OpenCodeClientError) in
        let stream = AsyncStream<[String: String]>.makeStream()
        ancestryContinuations.withValue { $0.append(stream.continuation) }
        for await parents in stream.stream { return parents }
        throw OpenCodeClientError(message: "Closed", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, bg], activeSessionIDs: [])))
    await clock.advance(by: .milliseconds(200))
    await store.receive(\.attentionRefreshed)

    let finished = session("ses_bg", directory: "/api", idle: 2_000, viewed: 1_000)
    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, finished], activeSessionIDs: [])))
    #expect(store.state.pendingDoneNoticeIdle[bg.id] == 2_000)

    if ordering == "interrupt-lookup" {
      jobsGate.continuation.yield([childJob])
      jobsGate.continuation.finish()
      await store.receive(\.runningJobsRefreshed)
      #expect(store.state.jobsRefreshGate.isAwaitingAncestry)
      #expect(!store.state.jobsRefreshGate.isAncestryPaused)

      // Opening an uncached session cancels activeAncestry; the hold pauses instead of flushing.
      holdOpenTranscript.setValue(true)
      await store.send(.sessionTapped(open.id))
      await store.send(.sessionDetail(.presented(.visibilityChanged(true))))
    } else {
      // Start the foreground transcript load before runningJobsRefreshed returns the unknown child.
      holdOpenTranscript.setValue(true)
      await store.send(.sessionTapped(open.id))
      await store.send(.sessionDetail(.presented(.visibilityChanged(true))))
      #expect(store.state.isInitialTranscriptInFlight)

      jobsGate.continuation.yield([childJob])
      jobsGate.continuation.finish()
      await store.receive(\.runningJobsRefreshed)
      #expect(ancestryContinuations.value.isEmpty)
    }

    #expect(store.state.isInitialTranscriptInFlight)
    #expect(store.state.jobsRefreshGate.isAncestryPaused)
    #expect(store.state.inAppNotice == nil)
    #expect(announcements.value.isEmpty)
    #expect(store.state.noticedEvents.isEmpty)
    #expect(store.state.pendingDoneNoticeIdle[bg.id] == 2_000)

    // Completing the foreground load resumes ancestry while keeping Done deferred.
    let callsBeforeSettle = ancestryContinuations.value.count
    openTranscriptGate.continuation.yield([.userText(id: "u1", text: "Loaded")])
    openTranscriptGate.continuation.finish()
    await store.receive(\.selectedTranscriptResponse)
    #expect(!store.state.isInitialTranscriptInFlight)
    #expect(store.state.jobsRefreshGate.isAwaitingAncestry)
    #expect(!store.state.jobsRefreshGate.isAncestryPaused)
    #expect(store.state.inAppNotice == nil)
    #expect(store.state.noticedEvents.isEmpty)

    let started = await eventually { ancestryContinuations.value.count > callsBeforeSettle }
    #expect(started)
    let resumed = ancestryContinuations.value.last
    resumed?.yield(["ses_child": bg.id])
    resumed?.finish()
    await store.receive(\.activeAncestryResolved)
    #expect(!store.state.jobsRefreshGate.isAwaitingAncestry)
    #expect(store.state.inAppNotice == nil)
    #expect(store.state.noticedEvents.isEmpty)
    #expect(store.state.pendingDoneNoticeIdle[bg.id] == 2_000)

    await store.send(.serverEvent(.jobUpdated(job("cm_child", .codemode, session: "ses_child", running: false))))
    #expect(store.state.inAppNotice?.events == [.init(sessionID: bg.id, title: bg.title, kind: .done)])
    #expect(announcements.value == ["ses_bg, Done"])
    #expect(store.state.pendingDoneNoticeIdle.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(arguments: [
    "idle-after-resolved",
    "idle-before-resolved",
    "idle-before-empty",
    "idle-before-failed",
  ])
  func doneNoticeDefersAfterRacingLiveChildJobAndMatchingJobsResponse(_ scenario: String) async {
    let open = session("ses_open")
    let bg = session("ses_bg", directory: "/api", idle: 1_000, viewed: 1_000)
    let childJob = job("cm_child", .codemode, session: "ses_child")
    let jobsGate = AsyncStream<[OpenCodeJob]>.makeStream()
    let ancestryContinuations = LockIsolated<[AsyncStream<Result<[String: String], OpenCodeClientError>>.Continuation]>([])
    let announcements = LockIsolated<[String]>([])

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [open, bg], activeSessionIDs: [])
    )
    state.sessionDetail = state.makeDraft(reason: "test")
    state.sessionDetail?.isVisible = true
    state.hasConnected = true
    state.isEventStreamLive = true
    state.noticeReadiness = .unsettled
    state.isDrawerOpen = false

    let clock = TestClock()
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.inAppNoticeSettings.mode = { .all }
      $0.accessibilityAnnouncer = .init { text, _ in
        announcements.withValue { $0.append(text) }
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.allRunningJobs = { _ throws(OpenCodeClientError) in
        for await jobs in jobsGate.stream { return jobs }
        throw OpenCodeClientError(message: "Closed")
      }
      $0.openCodeClient.activeSessionParents = { _, _, _ throws(OpenCodeClientError) in
        let stream = AsyncStream<Result<[String: String], OpenCodeClientError>>.makeStream()
        ancestryContinuations.withValue { $0.append(stream.continuation) }
        for await result in stream.stream { return try result.get() }
        throw OpenCodeClientError(message: "Closed", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, bg], activeSessionIDs: [])))
    await clock.advance(by: .milliseconds(200))
    await store.receive(\.attentionRefreshed)

    // Live start installs the unknown child while hydration is in flight and no Done is pending.
    await store.send(.serverEvent(.jobUpdated(childJob)))
    #expect(store.state.jobsRefreshGate.isAwaitingAncestry)
    #expect(store.state.pendingDoneNoticeIdle.isEmpty)
    let initialStarted = await eventually { !ancestryContinuations.value.isEmpty }
    #expect(initialStarted)

    let finished = session("ses_bg", directory: "/api", idle: 2_000, viewed: 1_000)
    let callsBeforeSnapshot: Int
    if scenario == "idle-after-resolved" {
      // Hydration returns the identical job list; the ancestry hold stays active.
      jobsGate.continuation.yield([childJob])
      jobsGate.continuation.finish()
      await store.receive(\.runningJobsRefreshed)
      #expect(store.state.jobsRefreshGate.isAwaitingAncestry)

      // A later snapshot advances bg's idle watermark while ancestry is still suspended.
      callsBeforeSnapshot = ancestryContinuations.value.count
      await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, finished], activeSessionIDs: [])))
    } else {
      // Snapshot advances bg's idle watermark while both hydration and ancestry are in flight.
      callsBeforeSnapshot = ancestryContinuations.value.count
      await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, finished], activeSessionIDs: [])))
      #expect(store.state.inAppNotice == nil)
      #expect(announcements.value.isEmpty)
      #expect(store.state.noticedEvents.isEmpty)
      #expect(store.state.pendingDoneNoticeIdle[bg.id] == 2_000)

      // Hydration returns the identical job list; Done stays deferred on the existing ancestry hold.
      jobsGate.continuation.yield([childJob])
      jobsGate.continuation.finish()
      await store.receive(\.runningJobsRefreshed)
      #expect(store.state.jobsRefreshGate.isAwaitingAncestry)
    }
    #expect(store.state.inAppNotice == nil)
    #expect(announcements.value.isEmpty)
    #expect(store.state.noticedEvents.isEmpty)
    #expect(store.state.pendingDoneNoticeIdle[bg.id] == 2_000)

    let started = await eventually { ancestryContinuations.value.count > callsBeforeSnapshot }
    #expect(started)
    let latest = ancestryContinuations.value.last
    switch scenario {
    case "idle-before-empty":
      latest?.yield(.success([:]))
      latest?.finish()
      await store.receive(\.activeAncestryResolved)
      #expect(!store.state.jobsRefreshGate.isAwaitingAncestry)
    case "idle-before-failed":
      latest?.yield(.failure(OpenCodeClientError(message: "Not found", statusCode: 404)))
      latest?.finish()
      await store.receive(\.activeAncestryResolved)
      #expect(!store.state.jobsRefreshGate.isAwaitingAncestry)
    default:
      latest?.yield(.success(["ses_child": bg.id]))
      latest?.finish()
      await store.receive(\.activeAncestryResolved)
      #expect(!store.state.jobsRefreshGate.isAwaitingAncestry)
      #expect(store.state.inAppNotice == nil)
      #expect(store.state.noticedEvents.isEmpty)
      #expect(store.state.pendingDoneNoticeIdle[bg.id] == 2_000)

      await store.send(.serverEvent(.jobUpdated(job("cm_child", .codemode, session: "ses_child", running: false))))
    }
    #expect(store.state.inAppNotice?.events == [.init(sessionID: bg.id, title: bg.title, kind: .done)])
    #expect(announcements.value == ["ses_bg, Done"])
    #expect(store.state.pendingDoneNoticeIdle.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  @Test func jobOnlyDirectoriesDoNotDisplacePrimaryRootsAndClearingRefreshesAttention() async {
    let jobRoots = (1...(HomeFeature.attentionDirectoryLimit + 1)).map { index in
      OpenCodeSession(
        id: "ses_job_\(index)",
        title: "Job \(index)",
        projectID: "/job-\(index)",
        directory: "/job-\(index)",
        updatedAt: Date(timeIntervalSince1970: TimeInterval(100 + index))
      )
    }
    let activeRoot = OpenCodeSession(
      id: "ses_active", title: "Active", projectID: "/active", directory: "/active",
      updatedAt: Date(timeIntervalSince1970: 10)
    )
    let subActiveRoot = OpenCodeSession(
      id: "ses_sub_active", title: "Sub Active", projectID: "/sub-active", directory: "/sub-active",
      updatedAt: Date(timeIntervalSince1970: 8)
    )
    let waitingRoot = OpenCodeSession(
      id: "ses_waiting", title: "Waiting", projectID: "/waiting", directory: "/waiting",
      updatedAt: Date(timeIntervalSince1970: 5)
    )
    let openRoot = OpenCodeSession(
      id: "ses_open", title: "Open", projectID: "/open", directory: "/open",
      updatedAt: Date(timeIntervalSince1970: 3)
    )
    let all = jobRoots + [activeRoot, subActiveRoot, waitingRoot, openRoot]
    let activeIDs: Set<String> = [activeRoot.id, "ses_sub_child"]
    let parents = ["ses_sub_child": subActiveRoot.id]
    let queried = LockIsolated<[[String]]>([])
    let listed = AsyncStream<[OpenCodeJob]>.makeStream()

    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: all, activeSessionIDs: activeIDs, activeSessionParents: parents)
    )
    state.attentionSessionIDs = [waitingRoot.id]
    state.sessionDetail = state.makeDetail(for: openRoot, cachedItems: [])
    state.runningJobs = Dictionary(
      uniqueKeysWithValues: jobRoots.map { ("cm_\($0.id)", job("cm_\($0.id)", .codemode, session: $0.id)) }
    )

    // Primary roots (active, executing-subagent, waiting, open) stay ahead of newer job-only roots.
    #expect(HomeFeature.attentionDirectories(state) == [
      "/active", "/sub-active", "/waiting", "/open",
      "/job-9", "/job-8", "/job-7", "/job-6",
    ])

    // Drive the refresh flow with no open detail so only Home's attention and jobs reads run.
    state.sessionDetail = nil
    let expectedInitial = [
      "/active", "/sub-active", "/waiting",
      "/job-9", "/job-8", "/job-7", "/job-6", "/job-5",
    ]
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.homeAttention = { _, _, directories in
        queried.withValue { $0.append(directories) }
        return directories.contains("/waiting") ? [waitingRoot.id] : []
      }
      $0.openCodeClient.allRunningJobs = { _ throws(OpenCodeClientError) in
        for await jobs in listed.stream { return jobs }
        throw OpenCodeClientError(message: "Closed")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: all, activeSessionIDs: activeIDs, activeSessionParents: parents)))
    await store.receive(\.attentionRefreshed)
    #expect(queried.value.last == expectedInitial)
    #expect(store.state.attentionSessionIDs == [waitingRoot.id])

    // Clearing the newer stale jobs re-queries attention and surfaces the older remaining job root.
    let remaining = job("cm_ses_job_1", .codemode, session: "ses_job_1")
    listed.continuation.yield([remaining])
    listed.continuation.finish()
    await store.receive(\.runningJobsRefreshed)
    await store.receive(\.attentionRefreshed)
    #expect(queried.value.last == ["/active", "/sub-active", "/waiting", "/job-1"])
    #expect(store.state.attentionSessionIDs == [waitingRoot.id])
    await store.skipInFlightEffects(strict: false)
  }
}
