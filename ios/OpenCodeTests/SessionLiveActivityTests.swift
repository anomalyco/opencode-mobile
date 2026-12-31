import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

nonisolated let partialReply: [OpenCodeTranscriptItem] = [
  .userText(id: "msg_u1", text: "Fix the upload test"),
  .assistantMarkdown(id: "msg_a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Partial"), inProgress: true),
]

nonisolated let failedReply: [OpenCodeTranscriptItem] = [
  .userText(id: "msg_u1", text: "Fix the upload test"),
  .assistantMarkdown(id: "msg_a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Partial"), inProgress: false),
  .info(id: "msg_a2-error", text: "Run failed: ProviderError — overloaded"),
]

struct SessionLiveActivityTests {
  typealias Content = SessionActivityAttributes.ContentState
  typealias Tracked = SessionLiveActivity.Tracked

  let server = OpenCodeServer(url: "http://127.0.0.1:9", username: "opencode", password: "pw")
  let open = OpenCodeSession(id: "ses_open", title: "Fix upload", projectID: "p", directory: "/work", updatedAt: Date(timeIntervalSince1970: 2_000))
  let other = OpenCodeSession(id: "ses_other", title: "Other", projectID: "p", directory: "/work", updatedAt: Date(timeIntervalSince1970: 1_000))
  let t0 = Date(timeIntervalSince1970: 3_000)

  private var attributes: SessionActivityAttributes {
    SessionActivityAttributes(serverKey: SessionDirectory.serverKey(for: server.persistenceID), sessionID: open.id)
  }

  private func working(step: String? = nil) -> Content {
    Content(title: open.title, phase: .working, step: step, startedAt: t0)
  }

  func reply(_ text: String) -> [OpenCodeTranscriptItem] {
    [
      .userText(id: "msg_u1", text: "Fix the upload test"),
      .tool(id: "msg_a1-tool-1", call: OpenCodeToolCall(
        callID: "t1", name: "read", status: .completed, input: .object([:]), output: [], error: nil, metadata: [:]
      )),
      .assistantMarkdown(id: "msg_a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: text)),
    ]
  }

  /// Home with the open session's run followed and the screen elsewhere.
  func following(sawServerRun: Bool = false, active: Bool = false) -> HomeFeature.State {
    var state = HomeFeature.State(
      server: server,
      snapshot: .init(projects: [], sessions: [open, other], activeSessionIDs: active ? [open.id] : [])
    )
    state.sessionActivity = Tracked(attributes: attributes, content: working(), sawServerRun: sawServerRun)
    return state
  }

  /// Counts transcript reads and optionally holds selected calls until released
  /// or cancelled, answering each by call number.
  nonisolated final class ScriptedTranscript: @unchecked Sendable {
    let calls = LockIsolated(0)
    let cancelled = LockIsolated(0)
    private let gates = LockIsolated<[AsyncStream<Void>.Continuation]>([])
    private let pendingReleases = LockIsolated(0)
    private let hold: @Sendable (Int) -> Bool
    private let answers: @Sendable (Int) -> Result<[OpenCodeTranscriptItem], OpenCodeClientError>

    init(
      hold: @escaping @Sendable (Int) -> Bool = { _ in false },
      answers: @escaping @Sendable (Int) -> Result<[OpenCodeTranscriptItem], OpenCodeClientError>
    ) {
      self.hold = hold
      self.answers = answers
    }

    func read() async throws(OpenCodeClientError) -> [OpenCodeTranscriptItem] {
      let call = calls.withValue { $0 += 1; return $0 }
      if hold(call) {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        gates.withValue { $0.append(continuation) }
        let releasedEarly = pendingReleases.withValue { pending -> Bool in
          guard pending > 0 else { return false }
          pending -= 1
          return true
        }
        if releasedEarly { continuation.finish() }
        await withTaskCancellationHandler {
          for await _ in stream { break }
        } onCancel: {
          cancelled.withValue { $0 += 1 }
          gates.withValue { list in
            list.forEach { $0.finish() }
            list.removeAll()
          }
        }
      }
      switch answers(call) {
      case let .success(items): return items
      case let .failure(error): throw error
      }
    }

    func releaseNext() {
      let continuation = gates.withValue { $0.isEmpty ? nil : $0.removeFirst() }
      if let continuation {
        continuation.finish()
      } else {
        pendingReleases.withValue { $0 += 1 }
      }
    }
  }


  // MARK: Mapping

  @Test
  func contentFollowsTheRunUntilItSettles() {
    let run = SessionLiveActivity.Run(title: "Renamed", isServerActive: true, isWorking: true, needsInput: false, step: "Shell")
    #expect(SessionLiveActivity.content(for: run, previous: working()) == Content(title: "Renamed", phase: .working, step: "Shell", startedAt: t0))

    var asking = run
    asking.needsInput = true
    #expect(SessionLiveActivity.content(for: asking, previous: working(step: "Shell"))?.phase == .needsInput)
    #expect(SessionLiveActivity.content(for: asking, previous: working(step: "Shell"))?.step == nil)

    var done = SessionLiveActivity.Run(title: open.title, isServerActive: false, isWorking: false, needsInput: false)
    done.outcome = .done
    done.preview = "All green"
    #expect(SessionLiveActivity.content(for: done, previous: working(step: "Shell"))
      == Content(title: open.title, phase: .done, preview: "All green", startedAt: t0))

    var failed = done
    failed.outcome = .failed
    #expect(SessionLiveActivity.content(for: failed, previous: working())?.phase == .failed)

    var stopped = done
    stopped.outcome = .interrupted
    #expect(SessionLiveActivity.content(for: stopped, previous: working()) == nil, "a stopped run has nothing left to follow")
    #expect(SessionLiveActivity.content(for: done, previous: nil) == nil)
    #expect(SessionLiveActivity.content(for: nil, previous: working()) == nil)

    // Settled, it stays settled; only a late preview catches up.
    let settled = Content(title: open.title, phase: .done, startedAt: t0)
    #expect(SessionLiveActivity.content(for: run, previous: settled) == Content(title: "Renamed", phase: .done, startedAt: t0))
    #expect(SessionLiveActivity.content(for: done, previous: settled)?.preview == "All green")
  }

  @Test
  func theStepNamesTheToolOrWhatTheAgentIsDoingNeverText() {
    #expect(SessionLiveActivity.step(after: [
      .textStarted(messageID: "m", ordinal: 0),
      .toolInputStarted(messageID: "m", toolID: "t", name: "bash"),
      .toolInputDelta(messageID: "m", toolID: "t", delta: "ls"),
    ]) == "Shell")
    #expect(SessionLiveActivity.step(after: [.reasoningStarted(messageID: "m", ordinal: 0)]) == "Thinking")
    #expect(SessionLiveActivity.step(after: [.textStarted(messageID: "m", ordinal: 1)]) == "Replying")
    #expect(SessionLiveActivity.step(after: [.textDelta(messageID: "m", ordinal: 0, delta: "secret")]) == nil)
  }

  @Test
  func thePreviewIsTheLastReplysOpeningLine() {
    #expect(SessionLiveActivity.preview(in: reply("The test   raced\nthe timer.\n\nMore detail.")) == "The test raced the timer.")
    let long = String(repeating: "word ", count: 40)
    let preview = SessionLiveActivity.preview(in: reply(long))
    #expect(preview?.count == SessionLiveActivity.previewLength)
    #expect(SessionLiveActivity.previewLength == 80)
    #expect(preview?.hasSuffix("…") == true)
    #expect(SessionLiveActivity.preview(in: reply("Done") + [.userText(id: "msg_u2", text: "Next")]) == nil, "a newer send has no reply yet")
    #expect(SessionLiveActivity.preview(in: reply("```\nlet x = 1\n```")) == nil)
  }

  @Test
  func theRunReadsWorkingUntilTheServerHasRunItAndStopped() {
    var state = following()
    #expect(state.sessionActivityRun == .init(title: open.title, isServerActive: false, isWorking: true, needsInput: false))

    state.activeSessionIDs = [open.id]
    #expect(state.sessionActivityRun?.isServerActive == true)
    #expect(state.sessionActivityRun?.isWorking == true)

    state.sessionActivity?.sawServerRun = true
    state.activeSessionIDs = []
    state.transcriptCache[open.id] = reply("Fixed it.")
    #expect(state.sessionActivityRun == .init(
      title: open.title, isServerActive: false, isWorking: false, needsInput: false, outcome: .done, preview: "Fixed it."
    ))

    state.activeSessionIDs = [open.id]
    state.attentionSessionIDs = [open.id]
    #expect(state.sessionActivityRun?.needsInput == true)
  }

  // MARK: Home

  private func sendStore(enabled: Bool, pushes: LockIsolated<[Content?]>) -> TestStoreOf<HomeFeature> {
    var state = HomeFeature.State(server: server, snapshot: .init(projects: [], sessions: [open, other], activeSessionIDs: []))
    state.sessionDetail = SessionFeature.State(server: server, session: open, cachedItems: [])
    state.sessionDetail?.draft = "Fix the upload test"
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.uuid = .incrementing
      $0.experimentalFeatures = enabled ? .enabling([.sessionLiveActivity]) : .enabling([])
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in }
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
      $0.openCodeClient.getSession = { [open] _, _ in open }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  /// A send starts following its run, Working; off, nothing changes.
  @Test
  func aSendStartsTheActivityOnlyWithTheExperimentOn() async {
    let pushes = LockIsolated<[Content?]>([])
    let store = sendStore(enabled: true, pushes: pushes)
    await store.send(.sessionDetail(.presented(.sendTapped)))
    for _ in 0..<100 where pushes.value.isEmpty { await Task.yield() }
    #expect(store.state.sessionActivity == Tracked(
      attributes: attributes, content: working(), awaitsStartAcknowledgement: true
    ))
    #expect(pushes.value == [working()])
    await store.skipInFlightEffects()

    let offPushes = LockIsolated<[Content?]>([])
    let off = sendStore(enabled: false, pushes: offPushes)
    await off.send(.sessionDetail(.presented(.sendTapped)))
    for _ in 0..<100 { await Task.yield() }
    #expect(off.state.sessionActivity == nil)
    #expect(offPushes.value.isEmpty)
    await off.skipInFlightEffects()
  }

  /// The run's live events name its step, wherever the screen is.
  @Test
  func theStepFollowsTheRunsLiveEvents() async {
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: following(sawServerRun: true, active: true)) { HomeFeature() } withDependencies: {
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }

    await store.send(.serverEvent(.contentBatch(sessionID: open.id, events: [
      .toolInputStarted(messageID: "m", toolID: "t", name: "read"),
    ]))) {
      $0.sessionActivity?.step = "Read"
      $0.sessionActivity?.content.step = "Read"
    }
    // Another session's events change nothing.
    await store.send(.serverEvent(.contentBatch(sessionID: other.id, events: [
      .reasoningStarted(messageID: "m", ordinal: 0),
    ])))
    await store.finish()
    #expect(pushes.value == [working(step: "Read")])
  }

  /// Leaving with the run going, the background wait reads its end and
  /// settles it Done with the reply's opening line.
  @Test
  func theBackgroundWaitSettlesTheRun() async {
    let pushes = LockIsolated<[Content?]>([])
    let items = reply("Fixed the race.")
    let store = TestStore(initialState: following(sawServerRun: true, active: true)) { HomeFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.openCodeClient.waitForIdle = OpenCodeClient.idleNow
      $0.openCodeClient.transcript = { _, _, limit in
        #expect(limit == SessionLiveActivity.settledReadLimit)
        return items
      }
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }

    await store.send(.sceneEnteredBackground) {
      $0.connection.isInBackground = true
      $0.appLeft(at: Date(timeIntervalSince1970: 0))
    }
    await store.receive(.sessionActivitySettled(sessionID: open.id, generation: 0, items: items)) {
      $0.sessionActivity?.settledItems = items
      $0.sessionActivity?.content.phase = .done
      $0.sessionActivity?.content.preview = "Fixed the race."
    }
    await store.finish()
    #expect(pushes.value == [Content(title: open.title, phase: .done, preview: "Fixed the race.", startedAt: t0)])
  }

  /// The first server acknowledgement of the very send being followed is
  /// that same run: a held background wait bound to the send's generation
  /// stays valid across the start and settles the run once it ends.
  @Test
  func firstStartAcknowledgementOfTheSendKeepsTheHeldBackgroundWaitValid() async {
    let pushes = LockIsolated<[Content?]>([])
    let waitGate = LockIsolated<AsyncStream<Void>.Continuation?>(nil)
    let reads = LockIsolated(0)
    let items = reply("Fixed the race.")
    // The state a send leaves: its run is followed from generation 0 with the
    // start acknowledgement still pending.
    var state = following()
    state.sessionActivity = Tracked(
      attributes: attributes, content: working(), awaitsStartAcknowledgement: true
    )
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.date.now = t0
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [open, other], activeSessionIDs: [])
      }
      $0.openCodeClient.waitForIdle = { _, id throws(OpenCodeClientError) in
        #expect(id == open.id)
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        waitGate.setValue(continuation)
        await withTaskCancellationHandler {
          for await _ in stream { break }
        } onCancel: {
          continuation.finish()
        }
      }
      $0.openCodeClient.transcript = { _, id, limit in
        #expect(id == open.id)
        #expect(limit == SessionLiveActivity.settledReadLimit)
        reads.withValue { $0 += 1 }
        return items
      }
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    #expect(store.state.sessionActivity?.attributes.sessionID == open.id)
    #expect(store.state.sessionActivity?.generation == 0)
    #expect(store.state.sessionActivity?.sawServerRun == false)

    await store.send(.sceneEnteredBackground)
    #expect(await eventually { waitGate.value != nil })

    // The send's first start acknowledgement arrives between backgrounding
    // and the held /wait becoming idle.
    await store.send(.serverEvent(.executionStarted(sessionID: open.id)))
    #expect(store.state.activeSessionIDs.contains(open.id))
    #expect(store.state.sessionActivity?.generation == 0)
    #expect(store.state.sessionActivity?.sawServerRun == true)
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)

    waitGate.withValue { $0?.finish() }
    await store.receive(
      .sessionActivitySettled(sessionID: open.id, generation: 0, items: items),
      timeout: .seconds(1)
    )
    #expect(reads.value == 1)
    #expect(store.state.sessionActivity?.settledItems == items)
    #expect(store.state.sessionActivity?.content.phase == .done)
    #expect(store.state.sessionActivity?.content.preview == "Fixed the race.")
    #expect(store.state.sessionActivity?.generation == 0)
    await store.skipInFlightEffects()
  }

  /// Idle before the server ran it means the send hadn't started its run
  /// yet: not an end.
  @Test
  func anIdleSessionBeforeItsRunIsNotAnEnd() async {
    let store = TestStore(initialState: following()) { HomeFeature() } withDependencies: {
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
    }
    await store.send(.sessionActivitySettled(sessionID: open.id, generation: 0, items: reply("Old reply")))
    await store.send(.sessionActivitySettled(sessionID: other.id, generation: 0, items: reply("Old reply")))
  }

  /// No run to follow: backgrounding waits on nothing.
  @Test
  func backgroundingWithoutARunWaitsOnNothing() async {
    var state = following()
    state.sessionActivity = nil
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
    }
    await store.send(.sceneEnteredBackground) {
      $0.connection.isInBackground = true
      $0.appLeft(at: Date(timeIntervalSince1970: 0))
    }
  }

  /// Switched off mid-run, the activity ends, the background wait is
  /// cancelled with its background time, and leaving again does nothing.
  @Test
  func switchingTheExperimentOffMidRunEndsTheActivityAndItsWork() async {
    let pushes = LockIsolated<[Content?]>([])
    let isOn = LockIsolated(true)
    let began = LockIsolated(0)
    let ended = LockIsolated(0)
    let store = TestStore(initialState: following(sawServerRun: true, active: true)) { HomeFeature() } withDependencies: {
      $0.continuousClock = TestClock()
      $0.experimentalFeatures = ExperimentalFeatures { feature in feature == .sessionLiveActivity && isOn.value }
      $0.backgroundTask.begin = { _ in
        began.withValue { $0 += 1 }
        return { ended.withValue { $0 += 1 } }
      }
      $0.openCodeClient.waitForIdle = OpenCodeClient.neverIdle
      $0.openCodeClient.transcript = { _, _, _ in
        Issue.record("A cancelled wait must not read the transcript")
        return []
      }
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }

    await store.send(.sceneEnteredBackground) {
      $0.connection.isInBackground = true
      $0.appLeft(at: Date(timeIntervalSince1970: 0))
    }
    for _ in 0..<100 where began.value == 0 { await Task.yield() }
    #expect(began.value == 1)

    isOn.setValue(false)
    await store.send(.settings(.experimentalFeatureChanged(.sessionLiveActivity, false))) {
      $0.sessionActivity = nil
    }
    for _ in 0..<100 where ended.value == 0 || pushes.value.isEmpty { await Task.yield() }
    #expect(ended.value == 1)
    #expect(pushes.value == [nil])

    await store.send(.sceneEnteredBackground)
    await store.finish()
    #expect(began.value == 1, "off, leaving starts no background work")
    #expect(pushes.value == [nil])
  }

  /// A pending request reads Needs your input; once the server runs it and
  /// stops, it's Done with the reply's opening line.
  @Test
  func needsInputThenDoneWithItsPreview() async {
    let items = reply("Fixed it.")
    var state = following()
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = items
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.transcript = { _, _, _ in items }
      $0.openCodeClient.homeAttention = { _, _, _ in
        try? await Task.sleep(for: .seconds(3600))
        return []
      }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [], activeSessionIDs: [])
      }
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.executionStarted(sessionID: open.id)))
    #expect(store.state.sessionActivity?.sawServerRun == true)
    await store.send(.serverEvent(.attentionChanged(askedSessionID: open.id)))
    #expect(store.state.sessionActivity?.content.phase == .needsInput)

    // Answered, it works again.
    await store.send(.attentionRefreshed([]))
    #expect(store.state.sessionActivity?.content.phase == .working)
    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.content == Content(title: open.title, phase: .done, preview: "Fixed it.", startedAt: t0))
    for _ in 0..<100 where pushes.value.count < 3 { await Task.yield() }
    #expect(pushes.value == [
      Content(title: open.title, phase: .needsInput, startedAt: t0),
      working(),
      Content(title: open.title, phase: .done, preview: "Fixed it.", startedAt: t0),
    ])
    await store.skipInFlightEffects()
  }

  /// Settled, stream traffic costs the followed run nothing; a missing Done
  /// preview still catches up from its own session's items, then nothing does.
  @Test
  func aSettledRunSkipsStreamTrafficOnceItShowsAllItCan() async {
    var state = following(sawServerRun: true)
    state.sessionActivity?.content.phase = .done
    // Its reply read, not yet shown.
    state.transcriptCache[open.id] = reply("Fixed it.")
    let batch = HomeFeature.Action.serverEvent(.contentBatch(sessionID: open.id, events: [
      .textDelta(messageID: "m", ordinal: 0, delta: "x"),
    ]))
    let elsewhere = HomeFeature.Action.serverEvent(.contentBatch(sessionID: other.id, events: [
      .textDelta(messageID: "m", ordinal: 0, delta: "x"),
    ]))
    #expect(state.streamMovesSessionActivity(batch))
    #expect(!state.streamMovesSessionActivity(elsewhere), "another session's items can't bring its preview")
    var working = state
    working.sessionActivity?.content.phase = .working
    #expect(working.streamMovesSessionActivity(elsewhere))

    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    await store.send(elsewhere)
    await store.send(batch) {
      $0.markTranscriptDirty(open.id)
      $0.sessionActivity?.content.preview = "Fixed it."
    }
    #expect(!store.state.streamMovesSessionActivity(batch))
    var failed = store.state
    failed.sessionActivity?.content = Content(title: open.title, phase: .failed, startedAt: t0)
    #expect(!failed.streamMovesSessionActivity(batch))
    await store.send(batch) {
      $0.markTranscriptDirty(open.id)
    }
    for _ in 0..<100 where pushes.value.isEmpty { await Task.yield() }
    #expect(pushes.value == [Content(title: open.title, phase: .done, preview: "Fixed it.", startedAt: t0)])
    await store.skipInFlightEffects()
  }

  /// A followed run ending off screen reads its final reply once on the run
  /// end transition, not on every mid-run event.
  @Test
  func aFollowedRunEndingOffScreenReadsItsPreviewOnce() async {
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = [
      .userText(id: "msg_u1", text: "Fix the upload test"),
      .assistantMarkdown(id: "msg_a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Partial"), inProgress: true),
    ]
    let reads = LockIsolated(0)
    let items = reply("Fixed the race.")
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [], activeSessionIDs: [])
      }
      $0.openCodeClient.transcript = { _, id, _ in
        #expect(id == open.id)
        reads.withValue { $0 += 1 }
        return items
      }
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.contentBatch(sessionID: open.id, events: [.textDelta(messageID: "m", ordinal: 0, delta: "x")])))
    for _ in 0..<20 { await Task.yield() }
    #expect(reads.value == 0, "Mid-run events only mark the cached copy dirty")
    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)
    #expect(await eventually { reads.value == 1 })
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.content.phase == .done)
    #expect(store.state.sessionActivity?.content.preview == "Fixed the race.")
    #expect(store.state.transcriptCache[open.id]?.last?.id == items.last?.id)
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    await store.skipInFlightEffects()
  }

  /// A partial cached reply must not settle the activity Done before the final
  /// read resolves; a failed final run settles Failed instead of staying Done.
  @Test
  func aFollowedRunEndingOffScreenSettlesFailedFromItsFinalRead() async {
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = [
      .userText(id: "msg_u1", text: "Fix the upload test"),
      .assistantMarkdown(id: "msg_a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Partial"), inProgress: true),
    ]
    let reads = LockIsolated(0)
    let items: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_u1", text: "Fix the upload test"),
      .assistantMarkdown(id: "msg_a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Partial"), inProgress: false),
      .info(id: "msg_a2-error", text: "Run failed: ProviderError — overloaded"),
    ]
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [], activeSessionIDs: [])
      }
      $0.openCodeClient.transcript = { _, id, _ in
        #expect(id == open.id)
        reads.withValue { $0 += 1 }
        return items
      }
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.contentBatch(sessionID: open.id, events: [.textDelta(messageID: "m", ordinal: 0, delta: "x")])))
    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)
    #expect(await eventually { reads.value == 1 })
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.content.phase == .failed)
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    await store.skipInFlightEffects()
  }

  /// A run ending while another session's foreground load is in flight keeps
  /// its preview demand and reads it once that load settles.
  @Test
  func aFollowedRunEndingDuringAForegroundLoadReadsItsPreviewAfterSettlement() async {
    let items = reply("Fixed the race.")
    let partial: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_u1", text: "Fix the upload test"),
      .assistantMarkdown(id: "msg_a1-text-0", blocks: OpenCodeMarkdownBlock.blocks(from: "Partial"), inProgress: true),
    ]
    let reads = LockIsolated(0)
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = partial
    state.sessionDetail = SessionFeature.State(
      server: server, session: other, cachedItems: [.userText(id: "o1", text: "Other")]
    )
    state.sessionDetail?.streamIsHealthy = true
    state.selectedTranscriptFetch = .init(sessionID: other.id, transition: state.detailGeneration)
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [open, other], activeSessionIDs: [])
      }
      $0.openCodeClient.transcript = { _, id, _ in
        #expect(id == open.id)
        reads.withValue { $0 += 1 }
        return items
      }
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)
    #expect(reads.value == 0)

    await store.send(.selectedTranscriptResponse(
      sessionID: other.id,
      .success([.userText(id: "o1", text: "Other")]),
      pageCursor: nil
    ))
    #expect(await eventually { reads.value == 1 })
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.content.phase == .done)
    #expect(store.state.sessionActivity?.content.preview == "Fixed the race.")
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    await store.skipInFlightEffects(strict: false)
  }

  /// A drawer read that started before a followed run failed can't finish the
  /// activity Done: the end drops it and reads the final failure.
  @Test
  func aPreEndDrawerReadCannotDecideTheTerminalOutcome() async {
    let script = ScriptedTranscript(hold: { $0 == 1 }) { call in
      .success(call == 1 ? partialReply : failedReply)
    }
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = partialReply
    state.transcriptSlots[open.id] = SyncSlot()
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
      $0.sessionLiveActivity.update = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.drawerRowPressed(open.id))
    #expect(await eventually { script.calls.value == 1 })
    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(await eventually { script.cancelled.value == 1 })
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)
    #expect(await eventually { script.calls.value == 2 })
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.content.phase == .failed)
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    await store.skipInFlightEffects()
  }

  /// An idle snapshot that restores the connection records the terminal demand
  /// and drops a pre-end stamp even before the event stream reconnects.
  @Test
  func anIdleSnapshotBeforeStreamReconnectionReadsTheFinalReply() async {
    let script = ScriptedTranscript(hold: { $0 == 1 }) { _ in .success(failedReply) }
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .reconnecting
    state.isEventStreamLive = false
    state.transcriptCache[open.id] = partialReply
    state.transcriptCache[other.id] = [.userText(id: "o1", text: "Other")]
    state.transcriptSlots[open.id] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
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
      $0.sessionLiveActivity.update = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, other], activeSessionIDs: [])))
    #expect(store.state.connectionStatus == .connected)
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(await eventually { script.calls.value == 1 })
    #expect(store.state.sessionActivity?.content.phase == .working)
    script.releaseNext()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.content.phase == .failed)
    #expect(store.state.sessionActivity?.content.preview == nil)
    await store.skipInFlightEffects(strict: false)
  }

  /// Reopening the followed session during its held terminal read keeps the
  /// activity waiting until the open screen has authoritative items.
  @Test
  func reopeningTheFollowedSessionKeepsWaitingForAuthoritativeItems() async {
    let script = ScriptedTranscript(hold: { $0 == 1 }) { call in
      .success(call == 1 ? partialReply : failedReply)
    }
    let pushes = LockIsolated<[Content?]>([])
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = partialReply
    state.transcriptCache[other.id] = [.userText(id: "o1", text: "Other")]
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.transcript = { _, id, _ throws(OpenCodeClientError) in
        #expect(id == open.id)
        return try await script.read()
      }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.openCodeClient.getSession = { _, _ in open }
      $0.openCodeClient.holdBackgroundWorkReads()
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
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)

    await store.send(.sessionTapped(open.id))
    #expect(store.state.sessionDetail?.session?.id == open.id)
    #expect(await eventually { script.cancelled.value == 1 })
    #expect(store.state.sessionDetail?.initialTranscriptIsFresh == false)
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)

    await store.send(.sessionDetail(.presented(.refreshRequested(.open))))
    await store.receive(\.sessionDetail.refreshResponse, timeout: .seconds(1))
    await store.receive(\.sessionDetail.acceptedTranscriptUpdated, timeout: .seconds(1))
    #expect(store.state.sessionDetail?.initialTranscriptIsFresh == true)
    #expect(store.state.sessionActivity?.content.phase == .failed)
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    #expect(!pushes.value.contains { $0?.phase == .done }, "No partial Done preview was published")
    await store.skipInFlightEffects(strict: false)
  }

  /// A failed terminal read keeps the demand instead of settling the partial
  /// cache Done; a later snapshot trigger reads again and settles the failure.
  @Test
  func aFailedTerminalReadKeepsTheDemandForALaterTrigger() async {
    let script = ScriptedTranscript { call in
      call == 1 ? .failure(OpenCodeClientError(message: "offline")) : .success(failedReply)
    }
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = partialReply
    state.transcriptCache[other.id] = [.userText(id: "o1", text: "Other")]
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
      $0.sessionLiveActivity.update = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(await eventually { script.calls.value == 1 })
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    for _ in 0..<20 { await Task.yield() }
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)
    #expect(store.state.sessionActivity?.content.preview == nil)
    #expect(script.calls.value == 1, "A failed terminal read doesn't retry in a loop")

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, other], activeSessionIDs: [])))
    #expect(await eventually { script.calls.value == 2 })
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.content.phase == .failed)
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    await store.skipInFlightEffects()
  }

  /// A second stale answer leaves the demand waiting instead of settling the
  /// partial cache Done; a later trigger reads again.
  @Test
  func aSecondStaleTerminalAnswerWaitsForALaterTrigger() async {
    let script = ScriptedTranscript(hold: { _ in true }) { call in
      .success(call == 3 ? failedReply : partialReply)
    }
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = partialReply
    state.transcriptCache[other.id] = [.userText(id: "o1", text: "Other")]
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
      $0.sessionLiveActivity.update = { _, _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(await eventually { script.calls.value == 1 })
    await store.send(.serverEvent(.messageInvalidated(sessionID: open.id)))
    script.releaseNext()
    #expect(await eventually { script.calls.value == 2 })
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)

    await store.send(.serverEvent(.messageInvalidated(sessionID: open.id)))
    script.releaseNext()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.backgroundTranscriptReads.isEmpty)
    for _ in 0..<20 { await Task.yield() }
    #expect(script.calls.value == 2, "A second stale answer doesn't follow up in a loop")
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)
    #expect(store.state.sessionActivity?.content.preview == nil)

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [open, other], activeSessionIDs: [])))
    #expect(await eventually { script.calls.value == 3 })
    script.releaseNext()
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.content.phase == .failed)
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    await store.skipInFlightEffects()
  }

  /// A run stopped from the app reads its terminal transcript once and ends
  /// its activity at once.
  @Test
  func aStoppedRunEndsTheActivity() async {
    let items: [OpenCodeTranscriptItem] = [
      .userText(id: "msg_u1", text: "Go"),
      .info(id: "msg_a1-error", text: OpenCodeClient.stoppedRunText),
    ]
    let reads = LockIsolated(0)
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = items
    state.transcriptSlots[open.id] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.transcript = { _, id, _ in
        #expect(id == open.id)
        reads.withValue { $0 += 1 }
        return items
      }
      $0.openCodeClient.homeAttention = { _, _, _ in [] }
      $0.openCodeClient.homeSnapshot = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return .init(projects: [], sessions: [], activeSessionIDs: [])
      }
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(await eventually { reads.value == 1 })
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity == nil)
    for _ in 0..<100 where pushes.value.isEmpty { await Task.yield() }
    #expect(pushes.value == [nil])
    await store.skipInFlightEffects()
  }

  /// A cached stop left by an earlier turn (run A) is not trusted once run B
  /// starts: the terminal read runs and settles B's real outcome, even when
  /// its cached copy still ends with A's stop.
  @Test
  func aStaleInterruptedCacheFromAPriorTurnDoesNotSkipTheTerminalRead() async {
    let reads = LockIsolated(0)
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = [
      .userText(id: "msg_u0", text: "Earlier"),
      .info(id: "msg_a0-error", text: OpenCodeClient.stoppedRunText),
    ]
    state.transcriptSlots[open.id] = SyncSlot(synced: SyncStamp(epoch: state.streamEpoch, version: 0))
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.transcript = { _, id, _ in
        #expect(id == open.id)
        reads.withValue { $0 += 1 }
        return failedReply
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

    // Run B starts in the same session: A's cached stop is stale now.
    await store.send(.serverEvent(.executionStarted(sessionID: open.id)))
    #expect(store.state.transcriptSlots[open.id]?.version == 1)
    #expect(!store.state.cachedTranscriptIsCurrent(open.id))
    await store.send(.serverEvent(.executionEnded(sessionID: open.id)))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(reads.value == 1)
    #expect(store.state.sessionActivity?.content.phase == .failed)
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    await store.skipInFlightEffects()
  }

  /// A trusted terminal read settles the activity from its fetched items even
  /// when publishing them immediately evicts the followed session because
  /// eight higher-priority cached copies are retained.
  @Test
  func anEvictedCacheEntryDoesNotHideAFailedTerminalRead() async {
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
    let store = TestStore(initialState: state) { HomeFeature() } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date.now = t0
      $0.openCodeClient.transcript = { _, id, _ in
        #expect(id == open.id)
        return failedReply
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
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.transcriptCache[open.id] == nil, "Higher-priority caches evicted the followed session")
    #expect(store.state.sessionActivity?.content.phase == .failed)
    #expect(store.state.sessionActivity?.awaitsFinalReply == false)
    #expect(store.state.sessionActivity?.settledItems?.last?.id == failedReply.last?.id)
    await store.skipInFlightEffects()
  }

  /// A confirmed deletion from another device clears the followed wait and
  /// ends its Live Activity while the terminal GET is still held.
  @Test
  func deletingAFollowedSessionEndsItsActivityAndCancelsItsTerminalRead() async {
    let script = ScriptedTranscript(hold: { _ in true }) { _ in .success(failedReply) }
    let pushes = LockIsolated<[Content?]>([])
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = partialReply
    state.transcriptCache[other.id] = [.userText(id: "o1", text: "Other")]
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
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)

    await store.send(.serverEvent(.sessionDeleted(sessionID: open.id)))
    #expect(store.state.sessionActivity == nil)
    #expect(store.state.backgroundTranscriptReads[open.id] == nil)
    #expect(store.state.transcriptCache[open.id] == nil)
    #expect(store.state.transcriptSlots[open.id] == nil)
    #expect(await eventually { script.cancelled.value == 1 })
    for _ in 0..<100 where !pushes.value.contains(where: { $0 == nil }) { await Task.yield() }
    #expect(pushes.value.contains { $0 == nil }, "The ended activity was pushed nil")

    await store.send(.snapshotRefreshed(.init(projects: [], sessions: [other], activeSessionIDs: [other.id])))
    #expect(store.state.sessionActivity == nil)
    await store.skipInFlightEffects(strict: false)
  }

  /// After its terminal read fails, a confirmed deletion still clears the
  /// followed wait and ends its Live Activity instead of leaving it Working.
  @Test
  func deletingAFollowedSessionAfterAFailedTerminalReadEndsTheActivity() async {
    let script = ScriptedTranscript { _ in .failure(OpenCodeClientError(message: "offline")) }
    let pushes = LockIsolated<[Content?]>([])
    var state = following(sawServerRun: true, active: true)
    state.connectionStatus = .connected
    state.isEventStreamLive = true
    state.transcriptCache[open.id] = partialReply
    state.transcriptCache[other.id] = [.userText(id: "o1", text: "Other")]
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
    await store.receive(\.cachedTranscriptRefreshed, timeout: .seconds(1))
    #expect(store.state.sessionActivity?.awaitsFinalReply == true)
    #expect(store.state.sessionActivity?.content.phase == .working)

    await store.send(.serverEvent(.sessionDeleted(sessionID: open.id)))
    #expect(store.state.sessionActivity == nil)
    for _ in 0..<100 where !pushes.value.contains(where: { $0 == nil }) { await Task.yield() }
    #expect(pushes.value.contains { $0 == nil }, "The ended activity was pushed nil")
    await store.skipInFlightEffects(strict: false)
  }

  // MARK: Leaving Home

  @Test
  func leavingHomeEndsAFollowedRunsActivity() async {
    var app = AppFeature.State()
    app.connection = .connected
    app.home = following(active: true)
    let pushes = LockIsolated<[Content?]>([])
    let store = TestStore(initialState: app) { AppFeature() } withDependencies: {
      $0.experimentalFeatures = .enabling([.sessionLiveActivity])
      $0.sessionLiveActivity.update = { content, _ in pushes.withValue { $0.append(content) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.pairingCodeScanned("not a pairing code"))
    await store.finish()
    #expect(store.state.home == nil)
    #expect(pushes.value == [nil])
  }
}
