import ComposableArchitecture
import Foundation
import Sharing
import Testing
@testable import OpenCode

@MainActor
@Suite(.serialized)
struct VoiceLifecycleSafetyTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let connection = UUID(uuidString: "00000000-0000-0000-0000-000000000009")!
  private let song = CallAudioTrack(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!, title: "Song", duration: 120)
  private let clip = CallAudioTrack(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!, title: "Clip", duration: 5)
  private let now = Date(timeIntervalSince1970: 20_000)

  private nonisolated final class Gate: Sendable {
    private let state = LockIsolated<(isOpen: Bool, waiter: CheckedContinuation<Void, Never>?)>((false, nil))

    func wait() async {
      await withCheckedContinuation { continuation in
        let isOpen = state.withValue { state in
          if !state.isOpen { state.waiter = continuation }
          return state.isOpen
        }
        if isOpen { continuation.resume() }
      }
    }

    func open() {
      let waiter = state.withValue { state in
        state.isOpen = true
        defer { state.waiter = nil }
        return state.waiter
      }
      waiter?.resume()
    }
  }

  private nonisolated final class RawAudioHarness: Sendable {
    let calls = LockIsolated<[String]>([])
    /// Records every `clientTools.reply` call without deduplication so duplicate
    /// replies from a cancellation backstop race are always caught.
    let replies = LockIsolated<[(id: JSONRPCID, result: ClientToolResult)]>([])
    let haptics = LockIsolated<[String]>([])
    private let listener = LockIsolated<AsyncStream<CallAudioEvent>.Continuation?>(nil)
    let streamCount = LockIsolated(0)

    func events() -> AsyncStream<CallAudioEvent> {
      let (stream, continuation) = AsyncStream<CallAudioEvent>.makeStream()
      listener.setValue(continuation)
      streamCount.withValue { $0 += 1 }
      return stream
    }

    func client(
      play: @escaping @Sendable (URL, String?) async -> Result<CallAudioTrack, CallAudioFailure>
    ) -> CallAudioClient {
      CallAudioClient(
        play: play,
        pause: { self.calls.withValue { $0.append("pause") } },
        resume: { self.calls.withValue { $0.append("resume") } },
        stop: { self.calls.withValue { $0.append("stop") } },
        stopTrack: { id in self.calls.withValue { $0.append("stop \(id.uuidString.suffix(2))") } },
        events: { self.events() }
      )
    }

    func yield(_ event: CallAudioEvent) async {
      for _ in 0..<1_000 where listener.value == nil { await Task.yield() }
      listener.value?.yield(event)
    }
  }

  private func until(_ condition: () -> Bool) async {
    for _ in 0..<20_000 where !condition() { await Task.yield() }
  }

  private func playCall(_ id: Int, url: String = "https://example.com/song.mp3", title: String = "Song") -> ClientToolCall {
    ClientToolCall(connection: connection, id: .number(id), tool: .voicePlayAudio, sessionID: "ses_agent", url: url, title: title)
  }

  // MARK: - s2-voice-01: Single reply owner for cancelled call audio loads

  @Test(.timeLimit(.minutes(1)))
  func playReplacementAndCallEndNeverEmitDuplicateCancelledReply() async {
    let harness = RawAudioHarness()
    let slowEntered = Gate()
    let slowGate = Gate()
    let holdReplacedReply = Gate()
    let song = song, clip = clip
    let first = playCall(1, url: "https://example.com/slow.mp3", title: "Slow")
    let second = playCall(2, url: "https://example.com/clip.wav", title: "Clip")

    let store = TestStore(initialState: VoiceCallAudioFeature.State()) {
      VoiceCallAudioFeature()
    } withDependencies: {
      $0.haptics = .recording(harness.haptics)
      $0.callAudio = harness.client { url, _ in
        guard url.lastPathComponent == "slow.mp3" else { return .success(clip) }
        slowEntered.open()
        await slowGate.wait()
        return .success(song)
      }
      $0.clientTools.reply = { call, result in
        if call.id == .number(1), result == .failure(VoiceCallAudioFeature.Reply.replaced) {
          await holdReplacedReply.wait()
        }
        harness.replies.withValue { $0.append((call.id, result)) }
        return true
      }
    }

    await store.send(.playRequested(first)) { $0.loading = first }
    await slowEntered.wait()
    await store.send(.playRequested(second)) { $0.loading = second }
    // Let the cancelled first load finish before the `.replaced` reply runs.
    slowGate.open()
    await until { harness.calls.value == ["stop B1"] }
    holdReplacedReply.open()

    await store.receive(.started(second, .success(clip), replied: true)) {
      $0.loading = nil
      $0.track = clip
    }
    await store.send(.callEnded) { $0.track = nil }
    await store.finish()

    let firstReplies = harness.replies.value.filter { $0.id == .number(1) }.map(\.result)
    #expect(firstReplies == [.failure(VoiceCallAudioFeature.Reply.replaced)])

    // Call end while downloading: delayed `.callEnded` reply still sends only once, never `.cancelled`.
    let endHarness = RawAudioHarness()
    let endEntered = Gate()
    let endGate = Gate()
    let holdEndReply = Gate()
    let third = playCall(3, url: "https://example.com/end.mp3", title: "End")
    let endStore = TestStore(initialState: VoiceCallAudioFeature.State()) {
      VoiceCallAudioFeature()
    } withDependencies: {
      $0.haptics = .recording(endHarness.haptics)
      $0.callAudio = endHarness.client { _, _ in
        endEntered.open()
        await endGate.wait()
        return .success(clip)
      }
      $0.clientTools.reply = { call, result in
        if result == .failure(VoiceCallAudioFeature.Reply.callEnded) {
          await holdEndReply.wait()
        }
        endHarness.replies.withValue { $0.append((call.id, result)) }
        return true
      }
    }

    await endStore.send(.playRequested(third)) { $0.loading = third }
    await endEntered.wait()
    await endStore.send(.callEnded) { $0.loading = nil }
    endGate.open()
    await until { endHarness.calls.value.contains("stop B2") }
    holdEndReply.open()
    await endStore.finish()

    #expect(endHarness.replies.value.map(\.result) == [.failure(VoiceCallAudioFeature.Reply.callEnded)])

    // External teardown (nobody claimed the reply): backstop still sends `.cancelled`.
    let cancelHarness = RawAudioHarness()
    let cancelEntered = Gate()
    let cancelGate = Gate()
    let fourth = playCall(4, url: "https://example.com/cancel.mp3", title: "Cancel")
    let cancelStore = TestStore(initialState: VoiceCallAudioFeature.State()) {
      VoiceCallAudioFeature()
    } withDependencies: {
      $0.haptics = .recording(cancelHarness.haptics)
      $0.callAudio = cancelHarness.client { _, _ in
        cancelEntered.open()
        await cancelGate.wait()
        return .failure(.download("cancelled"))
      }
      $0.clientTools.reply = { call, result in
        cancelHarness.replies.withValue { $0.append((call.id, result)) }
        return true
      }
    }

    let task = await cancelStore.send(.playRequested(fourth)) { $0.loading = fourth }
    await cancelEntered.wait()
    await task.cancel()
    cancelGate.open()
    await until { !cancelHarness.replies.value.isEmpty }
    #expect(cancelHarness.replies.value.map(\.result) == [.failure(VoiceCallAudioFeature.Reply.cancelled)])
  }

  // MARK: - s2-voice-04: Keep audio events alive while replacement loads

  @Test(.timeLimit(.minutes(1)))
  func finishedAndStoppedTrackKeepEventsAliveWhileReplacementLoads() async {
    let harness = RawAudioHarness()
    let gate = Gate()
    let song = song, clip = clip
    let first = playCall(1, url: "https://example.com/song.mp3", title: "Song")
    let second = playCall(2, url: "https://example.com/clip.wav", title: "Clip")

    let store = TestStore(initialState: VoiceCallAudioFeature.State()) {
      VoiceCallAudioFeature()
    } withDependencies: {
      $0.haptics = .recording(harness.haptics)
      $0.callAudio = harness.client { url, _ in
        if url.lastPathComponent == "clip.wav" { await gate.wait(); return .success(clip) }
        return .success(song)
      }
      $0.clientTools.reply = { _, _ in true }
    }

    await store.send(.playRequested(first)) { $0.loading = first }
    await store.receive(.started(first, .success(song), replied: true)) {
      $0.loading = nil
      $0.track = song
    }
    await store.send(.playRequested(second)) { $0.loading = second }
    await until { harness.streamCount.value == 2 }
    await harness.yield(.finished(song.id))
    await store.receive(.player(.finished(song.id))) { $0.track = nil }
    gate.open()
    await store.receive(.started(second, .success(clip), replied: true)) {
      $0.loading = nil
      $0.track = clip
    }
    await harness.yield(.ducked(true))
    await store.receive(.player(.ducked(true))) { $0.isDucked = true }
    await harness.yield(.finished(clip.id))
    await store.receive(.player(.finished(clip.id))) {
      $0.track = nil
      $0.isDucked = false
    }
    await store.finish()

    // Stopping the playing track while a replacement loads stops only the old track and keeps listening.
    let stopHarness = RawAudioHarness()
    let stopGate = Gate()
    let stopStore = TestStore(initialState: VoiceCallAudioFeature.State()) {
      VoiceCallAudioFeature()
    } withDependencies: {
      $0.haptics = .recording(stopHarness.haptics)
      $0.callAudio = stopHarness.client { url, _ in
        if url.lastPathComponent == "clip.wav" { await stopGate.wait(); return .success(clip) }
        return .success(song)
      }
      $0.clientTools.reply = { _, _ in true }
    }

    await stopStore.send(.playRequested(first)) { $0.loading = first }
    await stopStore.receive(.started(first, .success(song), replied: true)) {
      $0.loading = nil
      $0.track = song
    }
    await stopStore.send(.playRequested(second)) { $0.loading = second }
    await until { stopHarness.streamCount.value == 2 }
    await stopStore.send(.stopTapped) { $0.track = nil }
    stopGate.open()
    await stopStore.receive(.started(second, .success(clip), replied: true)) {
      $0.loading = nil
      $0.track = clip
    }
    await stopHarness.yield(.finished(clip.id))
    await stopStore.receive(.player(.finished(clip.id))) { $0.track = nil }
    await stopStore.finish()

    #expect(stopHarness.calls.value == ["stop B1"])
  }

  @Test(.timeLimit(.minutes(1)))
  func replacedPlayStopsOwnTrackWhenSuspendedReplySucceedsAndReplacementFails() async {
    let harness = RawAudioHarness()
    let replyEntered = Gate()
    let replyGate = Gate()
    let song = song
    let playingReply = ClientToolResult(content: [.text(VoiceCallAudioFeature.Reply.playing(song))])
    let first = playCall(1, url: "https://example.com/slow-reply.mp3", title: "Slow")
    let second = playCall(2, url: "https://example.com/missing.mp3", title: "Missing")

    let store = TestStore(initialState: VoiceCallAudioFeature.State()) {
      VoiceCallAudioFeature()
    } withDependencies: {
      $0.haptics = .recording(harness.haptics)
      $0.callAudio = harness.client { url, _ in
        url.lastPathComponent == "slow-reply.mp3" ? .success(song) : .failure(.download("HTTP 404"))
      }
      $0.clientTools.reply = { call, result in
        if call.id == .number(1), result == playingReply {
          replyEntered.open()
          await replyGate.wait()
        }
        harness.replies.withValue { $0.append((call.id, result)) }
        return true
      }
    }

    await store.send(.playRequested(first)) { $0.loading = first }
    await replyEntered.wait()
    // Replacement arrives after `first` claimed its successful reply, then fails.
    await store.send(.playRequested(second)) { $0.loading = second }
    await store.receive(.started(second, .failure(.download("HTTP 404")), replied: true)) {
      $0.loading = nil
    }
    replyGate.open()
    await until { harness.calls.value == ["stop B1"] }
    await store.finish()

    #expect(store.state.track == nil)
    #expect(harness.calls.value == ["stop B1"])
    let firstReplies = harness.replies.value.filter { $0.id == .number(1) }.map(\.result)
    let secondReplies = harness.replies.value.filter { $0.id == .number(2) }.map(\.result)
    #expect(firstReplies == [playingReply])
    #expect(secondReplies == [.failure(CallAudioFailure.download("HTTP 404").message)])
  }

  @Test(.timeLimit(.minutes(1)))
  func shortClipFinishingBeforeStartedDoesNotResurrectOrLeakListener() async {
    let harness = RawAudioHarness()
    let replyEntered = Gate()
    let replyGate = Gate()
    let song = song, clip = clip
    let first = playCall(1, url: "https://example.com/clip.wav", title: "Clip")

    let store = TestStore(initialState: VoiceCallAudioFeature.State()) {
      VoiceCallAudioFeature()
    } withDependencies: {
      $0.haptics = .recording(harness.haptics)
      $0.callAudio = harness.client { _, _ in .success(clip) }
      $0.clientTools.reply = { _, _ in
        replyEntered.open()
        await replyGate.wait()
        return true
      }
    }

    await store.send(.playRequested(first)) { $0.loading = first }
    await replyEntered.wait()
    await until { harness.streamCount.value == 1 }
    await harness.yield(.finished(clip.id))
    await store.receive(.player(.finished(clip.id))) {
      $0.finishedBeforeStarted = [clip.id]
    }
    replyGate.open()
    await store.receive(.started(first, .success(clip), replied: true)) {
      $0.loading = nil
      $0.finishedBeforeStarted = []
    }
    await store.finish()
    #expect(store.state.track == nil)
    #expect(harness.calls.value.isEmpty)

    // When a short replacement finishes early, the superseded track is also cleared.
    let replaceHarness = RawAudioHarness()
    let replaceEntered = Gate()
    let replaceGate = Gate()
    var initial = VoiceCallAudioFeature.State()
    initial.track = song
    initial.isDucked = true
    let second = playCall(2, url: "https://example.com/clip.wav", title: "Clip")
    let replaceStore = TestStore(initialState: initial) {
      VoiceCallAudioFeature()
    } withDependencies: {
      $0.haptics = .recording(replaceHarness.haptics)
      $0.callAudio = replaceHarness.client { _, _ in .success(clip) }
      $0.clientTools.reply = { _, _ in
        replaceEntered.open()
        await replaceGate.wait()
        return true
      }
    }

    await replaceStore.send(.playRequested(second)) { $0.loading = second }
    await replaceEntered.wait()
    await until { replaceHarness.streamCount.value == 1 }
    await replaceHarness.yield(.finished(clip.id))
    await replaceStore.receive(.player(.finished(clip.id))) {
      $0.finishedBeforeStarted = [clip.id]
    }
    replaceGate.open()
    await replaceStore.receive(.started(second, .success(clip), replied: true)) {
      $0.loading = nil
      $0.track = nil
      $0.isDucked = false
      $0.finishedBeforeStarted = []
    }
    await replaceStore.finish()

    // Ending the call clears early-finished IDs and stops cleanly.
    let endHarness = RawAudioHarness()
    let endEntered = Gate()
    let endGate = Gate()
    let third = playCall(3, url: "https://example.com/clip.wav", title: "Clip")
    let endStore = TestStore(initialState: VoiceCallAudioFeature.State()) {
      VoiceCallAudioFeature()
    } withDependencies: {
      $0.haptics = .recording(endHarness.haptics)
      $0.callAudio = endHarness.client { _, _ in .success(clip) }
      $0.clientTools.reply = { _, _ in
        endEntered.open()
        await endGate.wait()
        return true
      }
    }

    await endStore.send(.playRequested(third)) { $0.loading = third }
    await endEntered.wait()
    await until { endHarness.streamCount.value == 1 }
    await endHarness.yield(.finished(clip.id))
    await endStore.receive(.player(.finished(clip.id))) {
      $0.finishedBeforeStarted = [clip.id]
    }
    await endStore.send(.callEnded) {
      $0.loading = nil
      $0.finishedBeforeStarted = []
    }
    endGate.open()
    await until { Set(endHarness.calls.value) == ["stop", "stop B2"] }
    await endStore.finish()
    #expect(Set(endHarness.calls.value) == ["stop", "stop B2"])
    #expect(endHarness.calls.value.count == 2)
  }

  // MARK: - s2-voice-02: Reset endsAfterDelegation on finish, failure and start

  @Test(.timeLimit(.minutes(1)))
  func endsAfterDelegationResetsOnDropAndFailurePaths() async {
    let restore = VoiceSessionDelegatorTests().preserveSettings()
    defer { restore() }

    var state = VoiceFeature.State(server: server, draftDirectory: "/work/app", model: nil)
    state.phase = .live
    state.usesSessionDelegator = true
    state.endsAfterDelegation = true
    let store = TestStore(initialState: state) { VoiceFeature() } withDependencies: {
      $0.date.now = now
    }

    await store.send(.callDropped) {
      $0.phase = .dropped
      $0.endsAfterDelegation = false
    }
    // Late request after terminal phase stays ignored.
    await store.send(.delegatorRequestedEnd)
    await store.finish()

    // Failed built-in delegation clears endsAfterDelegation when no other work remains.
    var builtIn = VoiceFeature.State(server: server, draftDirectory: "/work/app", model: nil)
    builtIn.phase = .live
    builtIn.delegatorWork = ["d1"]
    builtIn.endsAfterDelegation = true
    _ = builtIn.replyWatch.step(.delegatorStarted(requestID: "d1"))
    let builtInStore = TestStore(initialState: builtIn) { VoiceFeature() } withDependencies: {
      $0.date.now = now
      $0.voiceCall.completeFunction = { _, _ in }
    }
    await builtInStore.send(.delegatorFinished(callID: "d1", .failure(OpenCodeClientError(message: "boom")))) {
      $0.delegatorWork = []
      $0.endsAfterDelegation = false
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "d1", spoken: nil))
    }
    await builtInStore.finish()

    // Failed session-delegator admission clears endsAfterDelegation only when no active turns remain.
    var multi = VoiceFeature.State(server: server, draftDirectory: "/work/app", model: nil)
    multi.phase = .live
    multi.usesSessionDelegator = true
    multi.endsAfterDelegation = true
    multi.delegatorWork = ["t1", "t2"]
    multi.sessionDelegator.activeSessionID = "ses_voice"
    multi.sessionDelegator.turns = [
      .init(callID: "t1", capture: .empty, sessionID: "ses_voice", promptID: "msg_1", saidTurn: 0),
      .init(callID: "t2", capture: .empty, sessionID: "ses_voice", admitting: true, saidTurn: 1),
    ]
    _ = multi.replyWatch.step(.delegatorStarted(requestID: "t2"))
    let multiStore = TestStore(initialState: multi) { VoiceFeature() } withDependencies: {
      $0.date.now = now
      $0.voiceCall.completeFunction = { _, _ in }
    }
    await multiStore.send(.sessionDelegatorAdmissionFailed(callID: "t2", OpenCodeClientError(message: "boom", statusCode: 500))) {
      $0.sessionDelegator.turns.removeLast()
      $0.delegatorWork = ["t1"]
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "t2", spoken: nil))
    }
    #expect(multiStore.state.endsAfterDelegation)
    await multiStore.finish()

    var single = VoiceFeature.State(server: server, draftDirectory: "/work/app", model: nil)
    single.phase = .live
    single.usesSessionDelegator = true
    single.endsAfterDelegation = true
    single.delegatorWork = ["t1"]
    single.sessionDelegator.activeSessionID = "ses_voice"
    single.sessionDelegator.turns = [
      .init(callID: "t1", capture: .empty, sessionID: "ses_voice", admitting: true, saidTurn: 0),
    ]
    _ = single.replyWatch.step(.delegatorStarted(requestID: "t1"))
    let singleStore = TestStore(initialState: single) { VoiceFeature() } withDependencies: {
      $0.date.now = now
      $0.voiceCall.completeFunction = { _, _ in }
    }
    await singleStore.send(.sessionDelegatorAdmissionFailed(callID: "t1", OpenCodeClientError(message: "boom", statusCode: 500))) {
      $0.sessionDelegator.turns = []
      $0.sessionDelegator.activeSessionID = nil
      $0.delegatorWork = []
      $0.endsAfterDelegation = false
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "t1", spoken: nil))
    }
    await singleStore.finish()
  }

  // MARK: - s2-voice-03: Reset ReplyWatch per-call history on call start

  @Test(.timeLimit(.minutes(1)))
  func replyWatchResetForCallStartClearsHistoryAndKeepsActiveSessions() async {
    var watch = ReplyWatch(callPhase: .live)
    watch.activeSessionIDs = ["ses_running"]
    watch.noteUserActed()
    _ = watch.step(.sent([ReplyWatch.Prompt(promptID: "msg_1", sessionID: "ses_old", title: "Old")]))
    _ = watch.step(.waitSucceeded(promptID: "msg_1", reply: "Finished earlier."))
    #expect(watch.completed.count == 1)
    #expect(watch.resolvedPromptIDs.contains("msg_1"))
    #expect(watch.userTurns == 1)

    watch.resetForCallStart()
    #expect(watch.watched.isEmpty)
    #expect(watch.completed.isEmpty)
    #expect(watch.resolvedPromptIDs.isEmpty)
    #expect(watch.connectingNotices.isEmpty)
    #expect(watch.delegatorReplies.isEmpty)
    #expect(watch.deferredNotices.isEmpty)
    #expect(watch.delegatorsInFlight.isEmpty)
    #expect(watch.pendingAnswers.isEmpty)
    #expect(watch.delegatorWaits.isEmpty)
    #expect(watch.userTurns == 0)
    #expect(watch.callPhase == .connecting)
    #expect(watch.activeSessionIDs == ["ses_running"])

    let restore = VoiceSessionDelegatorTests().preserveSettings()
    defer { restore() }
    let (events, _) = AsyncThrowingStream<VoiceCallEvent, any Error>.makeStream()
    var state = VoiceFeature.State(server: server, draftDirectory: "/work/app", model: nil)
    state.phase = .live
    state.endsAfterDelegation = true
    state.replyWatch.noteUserActed()
    _ = state.replyWatch.step(.sent([ReplyWatch.Prompt(promptID: "msg_old", sessionID: "ses_old", title: "Old")]))
    _ = state.replyWatch.step(.waitSucceeded(promptID: "msg_old", reply: "Done."))
    state.replyWatch.activeSessionIDs = ["ses_running"]
    state.phase = .dropped
    state.$apiKey.withLock { $0 = "sk-test" }
    state.$voiceServer.withLock { $0 = .phone }

    let store = TestStore(initialState: state) { VoiceFeature() } withDependencies: {
      $0.date.now = now
      $0.voiceCall.start = { _, _ in events }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.start)
    #expect(store.state.replyWatch.completed.isEmpty)
    #expect(store.state.replyWatch.resolvedPromptIDs.isEmpty)
    #expect(store.state.replyWatch.userTurns == 0)
    #expect(store.state.replyWatch.activeSessionIDs == ["ses_running"])
    #expect(!store.state.endsAfterDelegation)
    await store.skipInFlightEffects()
  }

  // MARK: - s2-voice-05: Scope announce and cancelWireAnnouncements to callScope

  @Test(.timeLimit(.minutes(1)))
  func announceAndCancelWireAnnouncementsCancelOnCallEnd() async {
    let restore = VoiceSessionDelegatorTests().preserveSettings()
    defer { restore() }

    let announceStarted = LockIsolated(false)
    let announceCancelled = LockIsolated(false)
    let prompt = ReplyWatch.Prompt(promptID: "msg_1", sessionID: "ses_1", title: "Work")
    var announceState = VoiceFeature.State(server: server, draftDirectory: "/work/app", model: nil)
    announceState.phase = .live
    _ = announceState.replyWatch.step(.sent([prompt]))
    let announceStore = TestStore(initialState: announceState) { VoiceFeature() } withDependencies: {
      $0.date.now = now
      $0.voiceCall.announce = { _, _, _ in
        announceStarted.setValue(true)
        await withTaskCancellationHandler {
          try? await Task.sleep(for: .seconds(60))
        } onCancel: {
          announceCancelled.setValue(true)
        }
      }
    }
    await announceStore.send(.replyWatch(.waitSucceeded(promptID: "msg_1", reply: "All set."))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "msg_1", reply: "All set."))
    }
    await until { announceStarted.value }
    await announceStore.send(.callDropped) {
      $0.phase = .dropped
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
    }
    await until { announceCancelled.value }
    await announceStore.finish()
    #expect(announceCancelled.value)

    let cancelStarted = LockIsolated(false)
    let cancelCancelled = LockIsolated(false)
    var cancelState = VoiceFeature.State(server: server, draftDirectory: "/work/app", model: nil)
    cancelState.phase = .live
    _ = cancelState.replyWatch.step(.delegatorStarted(requestID: "d1"))
    _ = cancelState.replyWatch.step(.delegatorAnswered(sessionID: "ses_1", reply: "Done.", promptIDs: ["msg_1"], requestID: "d1"))
    let cancelStore = TestStore(initialState: cancelState) { VoiceFeature() } withDependencies: {
      $0.date.now = now
      $0.voiceCall.cancelPendingAnnouncements = { _ in
        cancelStarted.setValue(true)
        await withTaskCancellationHandler {
          try? await Task.sleep(for: .seconds(60))
        } onCancel: {
          cancelCancelled.setValue(true)
        }
      }
    }
    await cancelStore.send(.replyWatch(.delegatorFinished(requestID: "d1", spoken: "Done."))) {
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "d1", spoken: "Done."))
    }
    await until { cancelStarted.value }
    await cancelStore.send(.callDropped) {
      $0.phase = .dropped
      _ = $0.replyWatch.step(.callPhaseChanged(.ended))
    }
    await until { cancelCancelled.value }
    await cancelStore.finish()
    #expect(cancelCancelled.value)
  }

  // MARK: - s2-voice-07: Silent client_verify does not store "VERIFIED" in delegatorReplies

  @Test(.timeLimit(.minutes(1)))
  func silentVerifyDoesNotRecordVerifiedInDelegatorReplies() async {
    let restore = VoiceSessionDelegatorTests().preserveSettings()
    defer { restore() }

    // Session delegator path: sibling independent watch stays free of "VERIFIED".
    var other = ReplyWatch.Prompt(promptID: "watch-other", sessionID: "ses_voice", title: "Voice")
    other.readsLatestSessionReply = true
    let verifyPrompt = ReplyWatch.Prompt(promptID: "msg_verify", sessionID: "ses_voice", title: "Voice")
    var state = VoiceFeature.State(server: server, draftDirectory: "/work/app", model: nil)
    state.phase = .live
    state.usesSessionDelegator = true
    state.delegatorWork = ["client_verify_1"]
    state.sessionDelegator.activeSessionID = "ses_voice"
    state.sessionDelegator.turns = [
      .init(callID: "client_verify_1", capture: .empty, sessionID: "ses_voice", promptID: "msg_verify", saidTurn: 0),
    ]
    _ = state.replyWatch.step(.delegatorStarted(requestID: "client_verify_1"))
    _ = state.replyWatch.step(.delegatorWaiting(sessionID: "ses_voice", requestID: "client_verify_1", isWaiting: true))
    _ = state.replyWatch.step(.sent([other, verifyPrompt]))

    let announced = LockIsolated<[String]>([])
    let store = TestStore(initialState: state) { VoiceFeature() } withDependencies: {
      $0.date.now = now
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
      $0.voiceCall.announce = { _, _, text in announced.withValue { $0.append(text) } }
    }
    await store.send(.replyWatch(.waitSucceeded(promptID: "msg_verify", reply: "VERIFIED"))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "msg_verify", reply: "VERIFIED"))
      $0.sessionDelegator.turns = []
      $0.sessionDelegator.activeSessionID = nil
      $0.delegatorWork = []
      $0.replyWatch.removeCompleted(promptIDs: ["msg_verify"])
      _ = $0.replyWatch.step(.delegatorAnswered(sessionID: "ses_voice", reply: nil, promptIDs: ["msg_verify"], requestID: "client_verify_1"))
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "client_verify_1", spoken: ""))
    }
    #expect(store.state.replyWatch.delegatorReplies.isEmpty)

    await store.send(.replyWatch(.waitSucceeded(promptID: "watch-other", reply: "Build passed."))) {
      _ = $0.replyWatch.step(.waitSucceeded(promptID: "watch-other", reply: "Build passed."))
    }
    await store.finish()
    #expect(announced.value == [ReplyWatch.Outcome.replied("Build passed.").notice(for: "Voice")])

    // Built-in delegator path: silent verify skips delegatorReplies; corrective verify records its reply.
    var builtIn = VoiceFeature.State(server: server, draftDirectory: "/work/app", model: nil)
    builtIn.phase = .live
    builtIn.delegatorWork = ["client_verify_2"]
    _ = builtIn.replyWatch.step(.sent([other]))
    _ = builtIn.replyWatch.step(.delegatorStarted(requestID: "client_verify_2"))
    _ = builtIn.replyWatch.step(.delegatorAnswered(sessionID: "ses_voice", reply: nil, promptIDs: ["msg_v2"], requestID: "client_verify_2"))
    let builtInStore = TestStore(initialState: builtIn) { VoiceFeature() } withDependencies: {
      $0.date.now = now
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }
    await builtInStore.send(.delegatorFinished(callID: "client_verify_2", .success(.init(reply: "VERIFIED", responseID: nil, unanswered: [])))) {
      $0.delegatorWork = []
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "client_verify_2", spoken: ""))
    }
    #expect(builtInStore.state.replyWatch.delegatorReplies.isEmpty)
    await builtInStore.finish()

    var corrective = VoiceFeature.State(server: server, draftDirectory: "/work/app", model: nil)
    corrective.phase = .live
    corrective.delegatorWork = ["client_verify_3"]
    _ = corrective.replyWatch.step(.sent([other]))
    _ = corrective.replyWatch.step(.delegatorStarted(requestID: "client_verify_3"))
    _ = corrective.replyWatch.step(.delegatorAnswered(sessionID: "ses_voice", reply: nil, promptIDs: ["msg_v3"], requestID: "client_verify_3"))
    let correctiveStore = TestStore(initialState: corrective) { VoiceFeature() } withDependencies: {
      $0.date.now = now
      $0.voiceCall.completeFunction = { _, _ in }
      $0.voiceCall.cancelPendingAnnouncements = { _ in }
    }
    await correctiveStore.send(.delegatorFinished(callID: "client_verify_3", .success(.init(reply: "Actually the build failed.", responseID: nil, unanswered: [])))) {
      $0.delegatorWork = []
      _ = $0.replyWatch.step(.delegatorFinished(requestID: "client_verify_3", spoken: "Actually the build failed."))
    }
    #expect(correctiveStore.state.replyWatch.delegatorReplies["ses_voice"]?.reply == "Actually the build failed.")
    await correctiveStore.finish()
  }

  // MARK: - s2-voice-08: Guard createdViewedDraft adoption by draft directory

  @Test(.timeLimit(.minutes(1)))
  func createdViewedDraftWithMismatchedDirectoryIsNotAdopted() async {
    let restore = VoiceSessionDelegatorTests().preserveSettings()
    defer { restore() }

    let oldCreated = OpenCodeSession(id: "ses_old", title: "Old draft", projectID: "p1", directory: "/work/old", updatedAt: now)
    var state = VoiceFeature.State(server: server, draftDirectory: "/work/old", model: nil)
    state.phase = .live
    state.usesSessionDelegator = true
    state.delegatorWork = ["del_old"]
    state.sessionDelegator.creatingViewedDraft = true
    state.sessionDelegator.turns = [
      .init(callID: "del_old", capture: .empty, sessionID: nil, createsViewedDraft: true, admitting: true, saidTurn: 0),
    ]
    _ = state.replyWatch.step(.delegatorStarted(requestID: "del_old"))
    state.moveDraft(to: "/work/new")

    let oldAdmission = VoiceSessionDelegator.Admission(
      sessionID: oldCreated.id,
      title: "Old draft",
      promptID: "msg_old",
      promptText: "hi",
      explained: false,
      contextLine: "ctx",
      createdViewedDraft: oldCreated
    )
    let store = TestStore(initialState: state) { VoiceFeature() } withDependencies: {
      $0.date.now = now
      $0.voiceWork.awaitReply = { _, _, _ in
        try? await Task.sleep(for: .seconds(60))
        return nil
      }
    }
    await store.send(.sessionDelegatorAdmitted(callID: "del_old", oldAdmission)) {
      $0.sessionDelegator.turns[0].admitting = false
      $0.sessionDelegator.turns[0].createsViewedDraft = false
      $0.sessionDelegator.turns[0].sessionID = "ses_old"
      $0.sessionDelegator.turns[0].title = "Old draft"
      $0.sessionDelegator.turns[0].promptID = "msg_old"
      $0.sessionDelegator.activeSessionID = "ses_old"
      $0.sessionDelegator.creatingViewedDraft = false
      $0.sessionDelegator.lastContextBySession["ses_old"] = "ctx"
      _ = $0.replyWatch.step(.delegatorWaiting(sessionID: "ses_old", requestID: "del_old", isWaiting: true))
      var prompt = ReplyWatch.Prompt(promptID: "msg_old", sessionID: "ses_old", title: "Old draft")
      prompt.saidTurn = 0
      _ = $0.replyWatch.step(.sent([prompt]))
    }
    #expect(store.state.isOnDraft)
    #expect(store.state.target.sessionID == nil)
    #expect(store.state.target.directory == "/work/new")
    #expect(store.state.adoptedDraftSessionID == nil)
    await store.skipInFlightEffects()

    // Matching directory is still adopted.
    let newCreated = OpenCodeSession(id: "ses_new", title: "New draft", projectID: "p2", directory: "/work/new", updatedAt: now)
    var matching = VoiceFeature.State(server: server, draftDirectory: "/work/new", model: nil)
    matching.phase = .live
    matching.usesSessionDelegator = true
    matching.delegatorWork = ["del_new"]
    matching.sessionDelegator.creatingViewedDraft = true
    matching.sessionDelegator.turns = [
      .init(callID: "del_new", capture: .empty, sessionID: nil, createsViewedDraft: true, admitting: true, saidTurn: 0),
    ]
    _ = matching.replyWatch.step(.delegatorStarted(requestID: "del_new"))
    let newAdmission = VoiceSessionDelegator.Admission(
      sessionID: newCreated.id,
      title: "New draft",
      promptID: "msg_new",
      promptText: "hi",
      explained: false,
      contextLine: "ctx",
      createdViewedDraft: newCreated
    )
    let matchingStore = TestStore(initialState: matching) { VoiceFeature() } withDependencies: {
      $0.date.now = now
      $0.voiceWork.awaitReply = { _, _, _ in
        try? await Task.sleep(for: .seconds(60))
        return nil
      }
      $0.voiceCall.updateInstructions = { _, _ in }
    }
    await matchingStore.send(.sessionDelegatorAdmitted(callID: "del_new", newAdmission)) {
      $0.sessionDelegator.turns[0].admitting = false
      $0.sessionDelegator.turns[0].createsViewedDraft = false
      $0.sessionDelegator.turns[0].sessionID = "ses_new"
      $0.sessionDelegator.turns[0].title = "New draft"
      $0.sessionDelegator.turns[0].promptID = "msg_new"
      $0.sessionDelegator.activeSessionID = "ses_new"
      $0.sessionDelegator.creatingViewedDraft = false
      $0.sessionDelegator.lastContextBySession["ses_new"] = "ctx"
      $0.adoptDraftSession(newCreated)
      _ = $0.replyWatch.step(.delegatorWaiting(sessionID: "ses_new", requestID: "del_new", isWaiting: true))
      var prompt = ReplyWatch.Prompt(promptID: "msg_new", sessionID: "ses_new", title: "New draft")
      prompt.saidTurn = 0
      _ = $0.replyWatch.step(.sent([prompt]))
    }
    await matchingStore.receive(.delegate(.sessionCreated(newCreated)))
    #expect(matchingStore.state.target.sessionID == "ses_new")
    await matchingStore.skipInFlightEffects()
  }

  // MARK: - s2-voice-09: Distinct refusal for install links

  @Test func openLinkSeparatesInstallRefusalFromSchemeRefusal() {
    func check(_ url: String) -> Result<URL, VoiceOpenLinkFeature.Failure> {
      VoiceOpenLinkFeature.link(for: ClientToolCall(connection: connection, id: .number(1), tool: .voiceOpenURL, url: url))
    }
    for installURL in [
      "itms-services://?action=download-manifest&url=https://example.com/a.plist",
      "itms-apps://apps.apple.com/app/id1",
      "ITMS://x",
    ] {
      #expect(check(installURL) == .failure(.init(VoiceOpenLinkFeature.Refusal.install)), "\(installURL)")
    }
    #expect(!VoiceOpenLinkFeature.Refusal.install.contains("not https:"))
    #expect(check("https://apps.apple.com/app/id1") == .success(URL(string: "https://apps.apple.com/app/id1")!))
    #expect(check("tel:+15551234567") == .failure(.init(VoiceOpenLinkFeature.Refusal.scheme("tel"))))
  }

  // MARK: - s2-voice-10: Captions for phone client tools

  @Test func toolCaptionFormatsPhoneClientTools() {
    #expect(VoiceSessionDelegator.toolCaption(name: "ios_voice_open_url", input: nil) == "Opening link")
    #expect(VoiceSessionDelegator.toolCaption(name: "ios_voice_request_screen", input: nil) == "Requesting screen")
    #expect(VoiceSessionDelegator.toolCaption(name: "ios_voice_play_audio", input: nil) == "Playing audio")
    #expect(VoiceSessionDelegator.toolCaption(name: "mcp.ios_voice_play_audio", input: nil) == "Playing audio")
    #expect(VoiceSessionDelegator.toolCaption(name: "ios_voice_audio_control", input: nil) == "Controlling audio")
    #expect(VoiceSessionDelegator.toolCaption(name: "ios_voice_audio_control", input: .object(["action": .string("pause")])) == "Pausing audio")
    #expect(VoiceSessionDelegator.toolCaption(name: "ios_voice_audio_control", input: .object(["action": .string("resume")])) == "Resuming audio")
    #expect(VoiceSessionDelegator.toolCaption(name: "ios_voice_audio_control", input: .object(["action": .string("stop")])) == "Stopping audio")
    #expect(VoiceSessionDelegator.toolCaption(name: "ios_voice_audio_control", input: .object(["action": .string("PAUSE")])) == "Pausing audio")
    for name in ["ios_voice_open_url", "ios_voice_request_screen", "ios_voice_play_audio", "ios_voice_audio_control"] {
      let caption = VoiceSessionDelegator.toolCaption(name: name, input: nil)
      #expect(caption.flatMap(VoiceProgressLine.activity(caption:)) == nil, "\(name)")
    }
  }
}
