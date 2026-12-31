import AVFoundation
import ComposableArchitecture
import Foundation
import Speech
import Testing
@testable import OpenCode

@MainActor
extension SessionFeatureTests {
  /// Let go to send, then pressed again before the last words landed: the
  /// first message still goes out whole, and the second records meanwhile.
  @Test
  func aPressWhileTheLastMessageFinalizesRecordsTheNext() async {
    let (firstWords, first) = AsyncThrowingStream<String, Error>.makeStream()
    let (secondWords, second) = AsyncThrowingStream<String, Error>.makeStream()
    let streams = LockIsolated([firstWords, secondWords])
    let sent = LockIsolated<[String]>([])
    let store = TestStore(initialState: makeState(draft: "Hey")) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.dictation.start = { _ in streams.withValue { $0.removeFirst() } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.waitForIdle = OpenCodeClient.idleNow
      $0.openCodeClient.getSession = { _, _ in testSession() }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    first.yield("first message")
    await store.receive(.dictationUpdated("first message"))
    await store.send(.micPressReleased) { $0.dictationPhase = .finishing(send: .steer) }

    await store.send(.micPressBegan) {
      $0.dictationPhase = .preparing
      $0.dictationHold = .init(text: "")
      $0.dictationRecording = 1
      $0.draftState = .init()
    }
    #expect(store.state.sendingDictation?.draft.text == "Hey first message")
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }

    // The first recording's last words land, and it goes out on its own.
    first.yield("first message, all of it")
    await store.receive(.dictationUpdated("first message, all of it", recording: 0))
    first.finish()
    await store.receive(.dictationStopped(errorMessage: nil, recording: 0))
    for _ in 0..<100 where sent.value.isEmpty { await Task.yield() }
    #expect(sent.value == ["Hey first message, all of it"])
    #expect(store.state.sendingDictation == nil)
    #expect(store.state.dictationPhase == .recording, "the second recording keeps going")
    #expect(store.state.draft == "")

    second.yield("second")
    await store.receive(.dictationUpdated("second", recording: 1)) { $0.dictationHold?.text = "second" }
    await store.skipInFlightEffects()
  }

  @Test
  func slidingLeftCancelsAHeldMicWithoutSending() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let calls = LockIsolated<[String]>([])
    let store = TestStore(initialState: makeState(draft: "Typed")) { SessionFeature() } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        calls.withValue { $0.append("stop") }
        feed.finish()
      }
      // Discarding: the audio and the model's work are thrown away at once.
      $0.dictation.cancel = { _ in
        calls.withValue { $0.append("cancel") }
        feed.finish()
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("A cancelled recording must not send")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan) {
      $0.dictationPhase = .preparing
      $0.dictationHold = .init(text: "Typed")
    }
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    feed.yield("never mind")
    await store.receive(.dictationUpdated("never mind")) {
      $0.dictationHold?.text = "Typed never mind"
    }
    await store.send(.micPressCancelled) {
      $0.dictationPhase = .idle
      $0.dictationHold = nil
    }
    #expect(store.state.draft == "Typed")
    await store.finish()
    #expect(store.state.items.isEmpty)
    #expect(calls.value == ["cancel"], "A cancel discards rather than finalizing")
  }

  @Test
  func lockedRecordingIgnoresReleaseAndInsertsIntoDraftOnStop() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: makeState(draft: "Check")) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        feed.yield("the failing test suite")
        feed.finish()
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("Stopping a locked recording must leave the transcription in the draft, not send it")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan) {
      $0.dictationPhase = .preparing
      $0.dictationHold = .init(text: "Check")
    }
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.micPressLocked) {
      $0.dictationHold?.isLocked = true
    }
    // The finger lifting after the tap/lock must not end or send the recording.
    await store.send(.micPressReleased)
    #expect(store.state.isDictating)
    feed.yield("the failing test")
    await store.receive(.dictationUpdated("the failing test")) {
      $0.dictationHold?.text = "Check the failing test"
    }
    #expect(store.state.draft == "Check")
    await store.send(.dictationInsertTapped) {
      $0.dictationPhase = .finishing(send: nil)
    }
    await store.receive(.dictationUpdated("the failing test suite")) {
      $0.dictationHold?.text = "Check the failing test suite"
    }
    await store.receive(.dictationStopped(errorMessage: nil)) {
      $0.dictationPhase = .idle
      $0.dictationHold = nil
      $0.draft = "Check the failing test suite"
    }
    #expect(store.state.items.isEmpty)
    await store.finish()
  }

  struct SentPrompt: Equatable {
    var text: String
    var attachments: Int
    var delivery: OpenCodeDelivery
  }

  /// A locked recording (tapped, or slid up and released) whose engine says
  /// `words` so far and `final` when stopped. Every send is recorded.
  func lockedRecording(
    _ state: SessionFeature.State,
    words: String?,
    final: String?,
    finishesOnStop: Bool = true
  ) async -> (TestStoreOf<SessionFeature>, LockIsolated<[SentPrompt]>, AsyncThrowingStream<String, Error>.Continuation) {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let sent = LockIsolated<[SentPrompt]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        guard finishesOnStop else { return }
        if let final { feed.yield(final) }
        feed.finish()
      }
      $0.openCodeClient.sendPrompt = { _, _, text, attachments, _, _, delivery in
        sent.withValue { $0.append(SentPrompt(text: text, attachments: attachments.count, delivery: delivery)) }
      }
      $0.openCodeClient.waitForIdle = OpenCodeClient.idleNow
      $0.openCodeClient.getSession = { _, _ in testSession() }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
      $0.openCodeClient.message = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Missing", statusCode: 404)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.micPressLocked) { $0.dictationHold?.isLocked = true }
    if let words {
      feed.yield(words)
      await store.receive(\.dictationUpdated)
    }
    return (store, sent, feed)
  }

  @Test
  func lockedBarSendSendsTheWordsWithTheDraftAndAttachments() async {
    var state = makeState(draft: "Check")
    state.pendingAttachments = [.init(data: Data([1, 2, 3]), mime: "image/png")]
    let (store, sent, _) = await lockedRecording(state, words: "the failing", final: "the failing test suite")
    #expect(store.state.draft == "Check", "Recording keeps its words off the draft")
    await store.send(.dictationSendTapped) {
      $0.dictationPhase = .finishing(send: .steer)
    }
    await store.receive(\.dictationStopped)
    await store.receive(.deferredSendReady(.steer))
    await store.finish()
    #expect(sent.value == [SentPrompt(text: "Check the failing test suite", attachments: 1, delivery: .steer)])
    #expect(store.state.draft == "")
    #expect(store.state.pendingAttachments.isEmpty)
    #expect(store.state.dictationHold == nil)
  }

  @Test
  func lockedBarSendDuringARunSteersAndItsMenuQueues() async {
    for (action, delivery) in [(SessionFeature.Action.dictationSendTapped, OpenCodeDelivery.steer), (.dictationQueueTapped, .queue)] {
      let (store, sent, _) = await lockedRecording(makeState(isRunning: true), words: "Also check", final: "Also check the docs")
      await store.send(action) {
        $0.dictationPhase = .finishing(send: delivery)
      }
      await store.receive(\.dictationStopped)
      await store.finish()
      #expect(sent.value == [SentPrompt(text: "Also check the docs", attachments: 0, delivery: delivery)])
    }
  }

  @Test
  func lockedBarSendBeforeAnyWordsSendsOnlyAnExistingDraft() async {
    let (empty, sentNothing, _) = await lockedRecording(makeState(), words: nil, final: nil)
    await empty.send(.dictationSendTapped)
    await empty.receive(\.dictationStopped)
    await empty.finish()
    #expect(sentNothing.value.isEmpty, "Nothing to send: Send does nothing")
    #expect(empty.state.dictationPhase == .idle)
    #expect(empty.state.items.isEmpty)

    let (typed, sentDraft, _) = await lockedRecording(makeState(draft: "Typed first"), words: nil, final: nil)
    await typed.send(.dictationSendTapped)
    await typed.receive(\.dictationStopped)
    await typed.finish()
    #expect(sentDraft.value == [SentPrompt(text: "Typed first", attachments: 0, delivery: .steer)])
  }

  /// Stop, then Send before the engine has finished: the words go with the message.
  @Test
  func sendWhileFinishingAfterStopSendsTheWords() async {
    let (store, sent, feed) = await lockedRecording(makeState(), words: "Rename", final: nil, finishesOnStop: false)
    await store.send(.dictationInsertTapped) {
      $0.dictationPhase = .finishing(send: nil)
    }
    await store.send(.dictationSendTapped) {
      $0.dictationPhase = .finishing(send: .steer)
    }
    feed.yield("Rename the tab")
    feed.finish()
    await store.receive(\.dictationStopped)
    await store.finish()
    #expect(sent.value == [SentPrompt(text: "Rename the tab", attachments: 0, delivery: .steer)])
  }

  /// Sliding only arms; letting go commits what is armed.
  @Test
  func slidingArmsAndReleasingCommits() async {
    for arm in [SessionFeature.State.DictationHold.Arm.lock, .cancel, nil] {
      let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
      let sent = LockIsolated<[String]>([])
      let store = TestStore(initialState: makeState(draft: "Typed")) { SessionFeature() } withDependencies: {
        $0.uuid = .incrementing
        $0.dictation.start = { _ in transcripts }
        $0.dictation.stop = { _ in feed.finish() }
        $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
        $0.openCodeClient.waitForIdle = OpenCodeClient.idleNow
        $0.openCodeClient.getSession = { _, _ in testSession() }
        $0.openCodeClient.transcript = { _, _, _ in [] }
        $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
        $0.openCodeClient.pendingInputs = { _, _ in [] }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(.micPressBegan)
      await store.receive(.dictationReady) { $0.dictationPhase = .recording }
      feed.yield("and more")
      await store.receive(\.dictationUpdated)
      // Slide past both thresholds and back: arming alone commits nothing.
      await store.send(.micPressArmed(.lock)) { $0.dictationHold?.armed = .lock }
      await store.send(.micPressArmed(.cancel)) { $0.dictationHold?.armed = .cancel }
      await store.send(.micPressArmed(nil)) { $0.dictationHold?.armed = nil }
      #expect(store.state.isDictating)
      #expect(store.state.dictationHold?.isLocked == false)
      if let arm { await store.send(.micPressArmed(arm)) { $0.dictationHold?.armed = arm } }

      await store.send(.micPressReleased)
      switch arm {
      case .lock:
        #expect(store.state.dictationHold == .init(text: "Typed and more", isLocked: true, armed: .lock))
        #expect(store.state.isDictating)
        feed.finish()
        await store.finish()
        #expect(sent.value.isEmpty)
      case .cancel:
        await store.receive(.micPressCancelled)
        await store.finish()
        #expect(store.state.dictationHold == nil)
        #expect(store.state.draft == "Typed")
        #expect(sent.value.isEmpty)
      case nil:
        await store.finish()
        #expect(sent.value == ["Typed and more"])
      }
    }
  }

  /// A held mic that has heard words whose touch the system takes (Control
  /// Center, a call banner, another finger, the app leaving) carries on
  /// locked: the user chooses Stop or Send, whatever was armed.
  @Test
  func aStolenTouchLocksTheRecordingInsteadOfSending() async {
    for arm in [SessionFeature.State.DictationHold.Arm?.none, .lock, .cancel] {
      let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
      let store = TestStore(initialState: makeState(draft: "Check")) { SessionFeature() } withDependencies: {
        $0.dictation.start = { _ in transcripts }
        $0.dictation.stop = { _ in
          feed.yield("the failing test suite")
          feed.finish()
        }
        $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
          Issue.record("A stolen touch must not send")
        }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)
      await store.send(.micPressBegan)
      await store.receive(.dictationReady) { $0.dictationPhase = .recording }
      feed.yield("the failing")
      await store.receive(\.dictationUpdated)
      if let arm { await store.send(.micPressArmed(arm)) }
      await store.send(.micPressInterrupted) {
        $0.dictationHold?.isLocked = true
        $0.dictationHold?.armed = nil
      }
      #expect(store.state.dictationPhase == .recording)
      await store.send(.dictationInsertTapped)
      await store.receive(\.dictationStopped)
      await store.finish()
      #expect(store.state.dictationHold == nil)
      #expect(store.state.draft == "Check the failing test suite", "armed: \(String(describing: arm))")
      #expect(store.state.items.isEmpty)
    }
  }

  /// A silent recording taken by the system cancels unless the finger slid
  /// up onto the lock target first.
  @Test
  func anInterruptedSilentRecordingKeepsOnlyAnArmedLock() async {
    for arm in [SessionFeature.State.DictationHold.Arm?.none, .lock, .cancel] {
      let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
      let cancels = LockIsolated(0)
      let store = TestStore(initialState: makeState(draft: "Keep")) { SessionFeature() } withDependencies: {
        $0.dictation.start = { _ in transcripts }
        $0.dictation.stop = { _ in feed.finish() }
        $0.dictation.cancel = { _ in
          cancels.withValue { $0 += 1 }
          feed.finish()
        }
        $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
          Issue.record("An interrupted silent press must not send")
        }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)

      await store.send(.micPressBegan)
      await store.receive(.dictationReady) { $0.dictationPhase = .recording }
      if let arm { await store.send(.micPressArmed(arm)) }
      if arm == .lock {
        await store.send(.micPressInterrupted) {
          $0.dictationHold?.isLocked = true
          $0.dictationHold?.armed = nil
        }
        #expect(store.state.dictationHold?.isLocked == true, "armed: \(String(describing: arm))")
        #expect(store.state.dictationPhase == .recording)
        await store.send(.micPressCancelled) {
          $0.dictationPhase = .idle
          $0.dictationHold = nil
        }
      } else {
        await store.send(.micPressInterrupted) {
          $0.dictationPhase = .idle
          $0.dictationHold = nil
        }
        #expect(store.state.dictationPhase == .idle, "armed: \(String(describing: arm))")
      }
      await store.finish()
      #expect(cancels.value == 1, "armed: \(String(describing: arm))")
      #expect(store.state.draft == "Keep")
      #expect(store.state.items.isEmpty)
    }
  }

  /// UIKit can end a resting finger's touch as the scene goes inactive
  /// before anything was said: discard it instead of locking it on.
  @Test
  func releasingSilentRecordingWhileInactiveCancelsInsteadOfLocking() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let cancels = LockIsolated(0)
    let store = TestStore(initialState: makeState(draft: "Keep", hasRenderedFirstContentFrame: false)) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        Issue.record("A silent press ended as the app left must cancel, not stop")
      }
      $0.dictation.cancel = { _ in
        cancels.withValue { $0 += 1 }
        feed.finish()
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("A silent press ended as the app left must not send")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.sceneActiveChanged(false)) { $0.isSceneActive = false }
    await store.send(.micPressReleased) {
      $0.dictationPhase = .idle
      $0.dictationHold = nil
    }
    await store.finish()
    #expect(cancels.value == 1)
    #expect(store.state.isDictating == false)
    #expect(store.state.dictationHold == nil)
    #expect(store.state.draft == "Keep")
    #expect(store.state.items.isEmpty)
  }

  /// An unlocked hold already finishing its Stop keeps its last words if the
  /// finger lifts as the scene goes inactive: it locks, never cancels.
  @Test
  func releasingAnUnlockedFinishingHoldWhileInactiveNeverCancelsItsWords() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let stops = LockIsolated(0)
    let store = TestStore(initialState: makeState(draft: "Keep", hasRenderedFirstContentFrame: false)) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        stops.withValue { $0 += 1 }
      }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("Finishing a hold as the app left must not send")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.dictationInsertTapped) { $0.dictationPhase = .finishing(send: nil) }
    await store.send(.sceneActiveChanged(false)) { $0.isSceneActive = false }
    await store.send(.micPressReleased) { $0.dictationHold?.isLocked = true }
    #expect(store.state.dictationPhase == .finishing(send: nil))
    #expect(store.state.dictationHold?.isLocked == true)
    feed.yield("final words")
    feed.finish()
    await store.receive(\.dictationUpdated) { $0.dictationHold?.text = "Keep final words" }
    await store.receive(\.dictationStopped) {
      $0.dictationPhase = .idle
      $0.dictationHold = nil
      $0.draft = "Keep final words"
    }
    await store.finish()
    #expect(stops.value == 1)
    #expect(store.state.draft == "Keep final words")
    #expect(store.state.items.isEmpty)
  }

  /// A still hold whose 150 ms timer fired after lift commits at the lift;
  /// its immediate release meets the release-while-preparing rule and locks.
  @Test
  func aStillHoldCommittedAtLiftReleasesBeforeReadyAndLocks() async {
    let (allow, allowed) = AsyncStream<Void>.makeStream()
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    var actions: [SessionFeature.Action] = []
    let press = MicPress(callbacks: MicPressCallbacks(
      onBegan: { actions.append(.micPressBegan) },
      onDrag: { _ in },
      onArmed: { actions.append(.micPressArmed($0)) },
      onReleased: { actions.append(.micPressReleased) },
      onLocked: { actions.append(.micPressLocked) },
      onInterrupted: { actions.append(.micPressInterrupted) }
    ))
    press.began(at: ProcessInfo.processInfo.systemUptime)
    press.ended(after: 0.5, cancelled: false)
    #expect(actions == [.micPressBegan, .micPressReleased])

    let store = TestStore(initialState: makeState()) { SessionFeature() } withDependencies: {
      $0.dictation.start = { _ in
        for await _ in allow { break }
        return transcripts
      }
      $0.dictation.stop = { _ in feed.finish() }
      $0.dictation.cancel = { _ in feed.finish() }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("A release before ready must not send")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    for action in actions { await store.send(action) }
    #expect(store.state.dictationPhase == .preparing)
    #expect(store.state.dictationHold?.isLocked == true)
    allowed.yield()
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.micPressCancelled) {
      $0.dictationPhase = .idle
      $0.dictationHold = nil
    }
    await store.finish()
  }

  /// The permission prompt takes the touch while setup waits on Allow:
  /// recording carries on locked, as when the finger lifts then.
  @Test
  func aStolenTouchWhilePreparingLocks() async {
    let (allow, allowed) = AsyncStream<Void>.makeStream()
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let stops = LockIsolated(0)
    let store = TestStore(initialState: makeState()) { SessionFeature() } withDependencies: {
      $0.dictation.start = { _ in
        for await _ in allow { break }
        return transcripts
      }
      $0.dictation.stop = { _ in stops.withValue { $0 += 1 } }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("A stolen touch must not send")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.micPressBegan)
    await store.send(.micPressInterrupted) {
      $0.dictationHold?.isLocked = true
    }
    #expect(store.state.dictationPhase == .preparing)
    #expect(stops.value == 0)
    allowed.yield()
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    feed.finish()
    await store.finish()
    #expect(store.state.items.isEmpty)
  }

  /// UIKit cancels the touch while the scene is merely inactive, before it
  /// reaches the background. If that ever ends as a release, the send still
  /// waits on the engine, and leaving downgrades it to Stop.
  @Test
  func backgroundingMidHoldNeverSends() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: makeState(draft: "Check")) { SessionFeature() } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in}
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("Leaving the app must not send a dictation")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    feed.yield("the failing")
    await store.receive(\.dictationUpdated)
    await store.send(.micPressReleased) {
      $0.dictationPhase = .finishing(send: .steer)
    }
    await store.send(.sceneEnteredBackground) {
      $0.dictationPhase = .finishing(send: nil)
    }
    feed.yield("the failing test suite")
    feed.finish()
    await store.receive(\.dictationStopped)
    await store.finish()
    #expect(store.state.draft == "Check the failing test suite")
    #expect(store.state.items.isEmpty)
  }

  @Test
  func tappedRecordingCancelDiscardsWordsAndKeepsTypedDraft() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: makeState(draft: "Keep this")) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in feed.finish() }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("Cancelling a locked recording must not send")
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan) {
      $0.dictationPhase = .preparing
      $0.dictationHold = .init(text: "Keep this")
    }
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.micPressLocked) {
      $0.dictationHold?.isLocked = true
    }
    feed.yield("discard me")
    await store.receive(.dictationUpdated("discard me")) {
      $0.dictationHold?.text = "Keep this discard me"
    }
    await store.send(.micPressCancelled) {
      $0.dictationPhase = .idle
      $0.dictationHold = nil
    }
    #expect(store.state.draft == "Keep this")
    #expect(store.state.items.isEmpty)
    await store.finish()
  }

  @Test
  func dictationFailureSurfacesTheReason() async {
    let store = TestStore(initialState: makeState()) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.start = { _ in throw DictationError.microphoneDenied }
      $0.dictation.stop = { _ in}
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micTapped) {
      $0.dictationPhase = .preparing
    }
    await store.receive(.dictationStopped(errorMessage: DictationError.microphoneDenied.localizedDescription)) {
      $0.dictationPhase = .idle
      $0.dictationError = DictationError.microphoneDenied.localizedDescription
    }
  }

  @Test
  func failedDictationFinalizationDoesNotSendAnEmptyTranscript() async {
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    let store = TestStore(initialState: makeState()) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        feed.finish(throwing: DictationError.microphoneDenied)
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micTapped) { $0.dictationPhase = .preparing }
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.dictationSendTapped) {
      $0.dictationPhase = .finishing(send: .steer)
    }
    await store.receive(.dictationStopped(errorMessage: DictationError.microphoneDenied.localizedDescription)) {
      $0.dictationPhase = .idle
      $0.dictationError = DictationError.microphoneDenied.localizedDescription
    }
    #expect(store.state.items.isEmpty)
    await store.finish()
  }

  @Test
  func rawAVFAudioNopeErrorNeverSurfacesVerbatimAndClearsWhenTyping() async {
    let rawError = NSError(domain: DictationError.avfAudioErrorDomain, code: 1_852_797_029)
    let store = TestStore(initialState: makeState()) {
      SessionFeature()
    } withDependencies: {
      $0.dictation.start = { _ in throw rawError }
      $0.dictation.stop = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micTapped) {
      $0.dictationPhase = .preparing
    }
    await store.receive(.dictationStopped(errorMessage: "Couldn’t start dictation right now")) {
      $0.dictationPhase = .idle
      $0.dictationError = "Couldn’t start dictation right now"
    }
    #expect(store.state.dictationError?.contains("avfaudio") == false)
    #expect(store.state.dictationError?.contains("1852797029") == false)

    await store.send(\.binding.draft, "typed instead") {
      $0.draft = "typed instead"
      $0.dictationError = nil
    }
  }

  @Test
  func dictationErrorUserMessagesAndDiagnosticSummary() {
    let nope = NSError(domain: DictationError.avfAudioErrorDomain, code: 1_852_797_029)
    #expect(DictationError.userMessage(for: nope) == "Couldn’t start dictation right now")
    #expect(DictationError.userMessage(for: nope, didStart: true) == "Couldn’t finish dictation")
    #expect(DictationError.diagnosticSummary(for: nope) == "com.apple.coreaudio.avfaudio/1852797029 (nope)")
    #expect(DictationError.isRetryableCaptureError(nope))

    let siri = NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.siriIsRecording.rawValue)
    #expect(DictationError.userMessage(for: siri) == "Couldn’t start dictation while Siri is listening")
    #expect(!DictationError.isRetryableCaptureError(siri))

    let busy = NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.insufficientPriority.rawValue)
    #expect(DictationError.userMessage(for: busy) == "Couldn’t start dictation while another app is using the mic")
    #expect(!DictationError.isRetryableCaptureError(busy))

    let offline = URLError(.notConnectedToInternet)
    #expect(DictationError.userMessage(for: offline) == "Couldn’t download the dictation model")
    #expect(!DictationError.isRetryableCaptureError(offline))

    let negative = NSError(domain: DictationError.avfAudioErrorDomain, code: -10863)
    #expect(DictationError.diagnosticSummary(for: negative) == "com.apple.coreaudio.avfaudio/-10863")
    #expect(DictationError.isRetryableCaptureError(negative))
  }

  @Test
  func returnKeyOnEmptyDraftJustClearsTheNewline() async {
    @Shared(.returnKeySends) var returnKeySends = false
    $returnKeySends.withLock { $0 = true }
    defer { $returnKeySends.withLock { $0 = false } }
    let store = TestStore(initialState: makeState(draft: "\n")) { SessionFeature() }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.returnKeyTapped) {
      $0.draft = ""
    }
  }

  @Test
  func shorterWindowSplicesInsteadOfFreezingTheTranscript() {
    let expanded: [OpenCodeTranscriptItem] = [
      .userText(id: "m1", text: "one"),
      .tool(id: "m2", call: .test(name: "read")),
      .tool(id: "m3", call: .test(name: "edit")),
      .userText(id: "m4", text: "two"),
    ]
    // A poll returns only the newest messages — fewer items than we hold.
    let window: [OpenCodeTranscriptItem] = [
      .userText(id: "m4", text: "two"),
      .userText(id: "m5", text: "three"),
    ]

    #expect(
      SessionFeature.mergeTranscript(fetched: window, into: expanded) == [
        .userText(id: "m1", text: "one"),
        .tool(id: "m2", call: .test(name: "read")),
        .tool(id: "m3", call: .test(name: "edit")),
        .userText(id: "m4", text: "two"),
        .userText(id: "m5", text: "three"),
      ]
    )
  }

  @Test
  func releasingUnlockedHoldWithoutNewWordsDoesNotSend() async throws {
    func runUnlockedRelease(
      _ initialState: SessionFeature.State,
      transcript: String? = nil
    ) async -> (state: SessionFeature.State, dispatched: [String]) {
      let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
      let dispatched = LockIsolated<[String]>([])
      let store = TestStore(initialState: initialState) {
        CombineReducers {
          Reduce<SessionFeature.State, SessionFeature.Action> { _, action in
            switch action {
            case .deferredSendReady: dispatched.withValue { $0.append("deferredSendReady") }
            case .requestDock(.barSent): dispatched.withValue { $0.append("requestBarSent") }
            default: break
            }
            return .none
          }
          SessionFeature()
        }
      } withDependencies: {
        $0.dictation.start = { _ in transcripts }
        $0.dictation.stop = { _ in feed.finish() }
        $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
          Issue.record("Releasing an unlocked hold without new words must not send")
        }
        $0.openCodeClient.replyPermission = { _, _, _, _, _ in
          Issue.record("Releasing an unlocked hold without new words must not reply to a permission")
        }
        $0.openCodeClient.replyForm = { _, _, _, _ in
          Issue.record("Releasing an unlocked hold without new words must not submit a form")
        }
        $0.openCodeClient.cancelForm = { _, _, _, _ in
          Issue.record("Releasing an unlocked hold without new words must not cancel a form")
        }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)

      await store.send(.micPressBegan)
      await store.receive(.dictationReady) { $0.dictationPhase = .recording }
      if let transcript {
        feed.yield(transcript)
        await store.receive(.dictationUpdated(transcript))
      }
      await store.send(.micPressReleased) { $0.dictationPhase = .finishing(send: .steer) }
      await store.receive(.dictationStopped(errorMessage: nil)) {
        $0.dictationPhase = .idle
        $0.dictationHold = nil
      }
      await store.finish()
      return (store.state, dispatched.value)
    }

    let silentDraft = await runUnlockedRelease(makeState(draft: "Unfinished"))
    #expect(silentDraft.dispatched.isEmpty)
    #expect(silentDraft.state.draft == "Unfinished")

    let whitespaceDraft = await runUnlockedRelease(makeState(draft: "Unfinished"), transcript: "   \n ")
    #expect(whitespaceDraft.dispatched.isEmpty)
    #expect(whitespaceDraft.state.draft == "Unfinished    \n ")

    let attachment = OpenCodeOutgoingAttachment(id: UUID(1), data: Data([1, 2, 3]), mime: "image/png", name: "shot.png")
    var withAttachment = makeState()
    withAttachment.pendingAttachments = [attachment]
    let silentAttachment = await runUnlockedRelease(withAttachment)
    #expect(silentAttachment.dispatched.isEmpty)
    #expect(silentAttachment.state.draft == "")
    #expect(silentAttachment.state.pendingAttachments == [attachment])

    let permission = try JSONDecoder().decode(OpenCodePermissionRequest.self, from: Data(#"""
    {"id":"per_1","sessionID":"ses_1","action":"shell","resources":["git status"],
     "source":{"type":"tool","messageID":"msg_1","id":"call_1"}}
    """#.utf8))
    var answering = makeState(draft: "Keep")
    answering.permissionRequests = [permission]
    answering.parkedComposer = .init(text: "Keep")
    answering.answerShownTarget = permission.id
    answering.draft = "Not yet"
    answering.requestDock.answerBarBaseline = "Not yet"
    let silentAnswer = await runUnlockedRelease(answering)
    #expect(silentAnswer.dispatched.isEmpty)
    #expect(silentAnswer.state.isAnsweringRequest)
    #expect(silentAnswer.state.draft == "Not yet")
  }

  @Test(arguments: [false, true])
  func failedPreviousDictationWhileNextRecordsKeepsDraftAndAttachments(switchedFamily: Bool) async {
    let root = testSession(id: "ses_root", title: "Root")
    let child = testSession(id: "ses_child", title: "Child", updatedAt: .distantPast, parentID: root.id)
    let attachment = OpenCodeOutgoingAttachment(id: UUID(1), data: Data([1, 2, 3]), mime: "image/png", name: "shot.png")
    let file = ComposerFileAttachment(id: UUID(2), uploaded: .init(name: "spec.pdf", mime: "application/pdf", path: "/server/spec.pdf"))
    var state = makeState(session: root, draft: "Hey")
    state.familySessions = [root, child]
    state.pendingAttachments = [attachment]
    state.pendingFiles = [file]
    let (firstWords, first) = AsyncThrowingStream<String, Error>.makeStream()
    let (secondWords, second) = AsyncThrowingStream<String, Error>.makeStream()
    let streams = LockIsolated([firstWords, secondWords])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.dictation.start = { _ in streams.withValue { $0.removeFirst() } }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("A failed recording must not send")
      }
      $0.openCodeClient.getSession = { _, id in id == child.id ? child : root }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.runningShells = { _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: [], forms: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    first.yield("first message")
    await store.receive(.dictationUpdated("first message"))
    await store.send(.micPressReleased) { $0.dictationPhase = .finishing(send: .steer) }
    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    if switchedFamily {
      await store.send(.familyPicked(child.id))
    } else {
      second.yield("second")
      await store.receive(.dictationUpdated("second", recording: 1))
    }

    first.finish(throwing: DictationError.microphoneDenied)
    await store.receive(.dictationStopped(errorMessage: DictationError.microphoneDenied.localizedDescription, recording: 0))
    #expect(store.state.sendingDictation == nil)
    if switchedFamily {
      #expect(store.state.familyDrafts[root.id]?.text == "Hey first message")
      #expect(store.state.familyDrafts[root.id]?.attachments == [attachment])
      #expect(store.state.familyDrafts[root.id]?.files == [file])
      #expect(store.state.draft == "")
      #expect(store.state.pendingAttachments.isEmpty)
      #expect(store.state.pendingFiles.isEmpty)
    } else {
      #expect(store.state.draft == "Hey first message")
      #expect(store.state.dictationHold?.text == "Hey first message second")
      #expect(store.state.pendingAttachments == [attachment])
      #expect(store.state.pendingFiles == [file])
    }
    await store.skipInFlightEffects()
  }

  @Test(arguments: [nil, "   \n "] as [String?])
  func silentOrWhitespacePreviousUnlockedHoldDoesNotSendWhenNextPressBegins(finalTranscript: String?) async {
    let (firstWords, first) = AsyncThrowingStream<String, Error>.makeStream()
    let (secondWords, second) = AsyncThrowingStream<String, Error>.makeStream()
    let streams = LockIsolated([firstWords, secondWords])
    let attachment = OpenCodeOutgoingAttachment(id: UUID(1), data: Data([1, 2, 3]), mime: "image/png", name: "shot.png")
    var initial = makeState(draft: "Unfinished")
    initial.pendingAttachments = [attachment]

    let store = TestStore(initialState: initial) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.dictation.start = { _ in streams.withValue { $0.removeFirst() } }
      $0.openCodeClient.sendPrompt = { _, _, _, _, _, _, _ in
        Issue.record("A blank previous unlocked hold must not send")
      }
      $0.openCodeClient.waitForIdle = OpenCodeClient.idleNow
      $0.openCodeClient.getSession = { _, _ in testSession() }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.micPressReleased) { $0.dictationPhase = .finishing(send: .steer) }
    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    second.yield("second")
    await store.receive(.dictationUpdated("second", recording: 1))

    if let finalTranscript {
      first.yield(finalTranscript)
      await store.receive(.dictationUpdated(finalTranscript, recording: 0))
    }
    first.finish()
    await store.receive(.dictationStopped(errorMessage: nil, recording: 0))

    let expectedDraft = finalTranscript.map { "Unfinished " + $0 } ?? "Unfinished"
    #expect(store.state.sendingDictation == nil)
    #expect(store.state.dictationPhase == .recording)
    #expect(store.state.draft == expectedDraft)
    #expect(store.state.pendingAttachments == [attachment])
    await store.skipInFlightEffects()
  }

  @Test
  func lateNonblankTranscriptOnPreviousUnlockedHoldStillSendsWhenNextPressBegins() async {
    let (firstWords, first) = AsyncThrowingStream<String, Error>.makeStream()
    let (secondWords, _) = AsyncThrowingStream<String, Error>.makeStream()
    let streams = LockIsolated([firstWords, secondWords])
    let sent = LockIsolated<[String]>([])
    let store = TestStore(initialState: makeState(draft: "Unfinished")) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.dictation.start = { _ in streams.withValue { $0.removeFirst() } }
      $0.openCodeClient.sendPrompt = { _, _, text, _, _, _, _ in sent.withValue { $0.append(text) } }
      $0.openCodeClient.waitForIdle = OpenCodeClient.idleNow
      $0.openCodeClient.getSession = { _, _ in testSession() }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }
    await store.send(.micPressReleased) { $0.dictationPhase = .finishing(send: .steer) }
    await store.send(.micPressBegan)
    await store.receive(.dictationReady) { $0.dictationPhase = .recording }

    // Silent when released, then finalized with real words while the second press records.
    first.yield("ship it")
    await store.receive(.dictationUpdated("ship it", recording: 0))
    first.finish()
    await store.receive(.dictationStopped(errorMessage: nil, recording: 0))

    #expect(await eventually { !sent.value.isEmpty })
    #expect(sent.value == ["Unfinished ship it"])
    #expect(store.state.sendingDictation == nil)
    #expect(store.state.dictationPhase == .recording)
    #expect(store.state.draft == "")
    await store.skipInFlightEffects()
  }

  nonisolated static func feedSampleVoiceAudio(into input: DictationInput) {
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2)!
    pcm.frameLength = 2
    pcm.int16ChannelData![0][0] = 123
    pcm.int16ChannelData![0][1] = -2
    input.append(pcm)
    let (_, sink) = AsyncStream<AnalyzerInput>.makeStream()
    input.connect(converter: BufferConverter(from: format, to: format), builder: sink)
    input.end()
  }

  @Test(arguments: ["audio", "audioEmptyDraft", "text", "off", "ineligibleAudio"])
  func unlockedHoldWithEmptyTranscriptSendsOnlyEligibleAudio(mode: String) async throws {
    let expectsSend = mode == "audio" || mode == "audioEmptyDraft"
    let supportsAudio = expectsSend || mode == "off"
    let initialDraft = mode == "audioEmptyDraft" ? "" : "Listen:"
    let session = testSession()
    var state = makeState(session: session, draft: initialDraft)
    let model = OpenCodeModel(
      modelID: "voice", providerID: "example", name: "Voice",
      inputs: supportsAudio ? ["audio"] : []
    )
    state.models = [model]
    state.currentModel = model.ref
    let originalSendVoiceAsAudio = state.sendVoiceAsAudio
    state.$sendVoiceAsAudio.withLock { $0 = mode != "off" }
    defer { state.$sendVoiceAsAudio.withLock { $0 = originalSendVoiceAsAudio } }

    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    defer { feed.finish() }
    let sent = LockIsolated<[OpenCodeClient.PromptBody]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.dictation.begin = { input in
        if mode != "ineligibleAudio" { Self.feedSampleVoiceAudio(into: input) }
        return 1
      }
      $0.dictation.start = { _ in transcripts }
      $0.dictation.stop = { _ in
        if mode != "ineligibleAudio" { feed.finish() }
      }
      $0.dictation.cancel = { _ in feed.finish() }
      $0.openCodeClient.sendPrompt = { _, _, text, attachments, files, id, delivery in
        sent.withValue {
          $0.append(OpenCodeClient.promptBody(
            messageID: id, text: text, attachments: attachments, files: files, delivery: delivery
          ))
        }
      }
      $0.openCodeClient.waitForIdle = OpenCodeClient.idleNow
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(.dictationReady)
    await store.send(.micPressReleased)
    if mode == "ineligibleAudio" {
      await store.send(.dictation(.stopped(errorMessage: nil, recording: 0, audio: Data([1, 2, 3, 4]))))
    } else if expectsSend {
      await store.receive(\.deferredSendReady)
    } else {
      await store.receive(\.dictationStopped)
    }
    await store.finish()

    if expectsSend {
      let body = try #require(sent.value.first)
      #expect(sent.value.count == 1)
      #expect(body.text == initialDraft)
      #expect(body.files?.count == 1)
      #expect(body.files?.first?.uri.hasPrefix("data:audio/wav;base64,") == true)
      #expect(body.metadata?.voice == true)
      #expect(store.state.draft == "")
    } else {
      #expect(sent.value.isEmpty)
      #expect(store.state.draft == initialDraft)
    }
  }

  @Test(arguments: ["audio", "text", "off", "ineligibleAudio"])
  func previousUnlockedHoldWithEmptyTranscriptSendsOnlyEligibleAudio(mode: String) async throws {
    let expectsSend = mode == "audio"
    let supportsAudio = expectsSend || mode == "off"
    let session = testSession()
    var state = makeState(session: session, draft: "Listen:")
    let model = OpenCodeModel(
      modelID: "voice", providerID: "example", name: "Voice",
      inputs: supportsAudio ? ["audio"] : []
    )
    state.models = [model]
    state.currentModel = model.ref
    let originalSendVoiceAsAudio = state.sendVoiceAsAudio
    state.$sendVoiceAsAudio.withLock { $0 = mode != "off" }
    defer { state.$sendVoiceAsAudio.withLock { $0 = originalSendVoiceAsAudio } }

    let (firstWords, first) = AsyncThrowingStream<String, Error>.makeStream()
    let (secondWords, second) = AsyncThrowingStream<String, Error>.makeStream()
    defer {
      first.finish()
      second.finish()
    }
    let streams = LockIsolated([firstWords, secondWords])
    let presses = LockIsolated(0)
    let sent = LockIsolated<[OpenCodeClient.PromptBody]>([])
    let store = TestStore(initialState: state) { SessionFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.dictation.begin = { input in
        let press = presses.withValue { count in
          count += 1
          return count
        }
        if press == 1, mode != "ineligibleAudio" { Self.feedSampleVoiceAudio(into: input) }
        return press
      }
      $0.dictation.start = { _ in streams.withValue { $0.removeFirst() } }
      $0.dictation.stop = { _ in }
      $0.openCodeClient.sendPrompt = { _, _, text, attachments, files, id, delivery in
        sent.withValue {
          $0.append(OpenCodeClient.promptBody(
            messageID: id, text: text, attachments: attachments, files: files, delivery: delivery
          ))
        }
      }
      $0.openCodeClient.waitForIdle = OpenCodeClient.idleNow
      $0.openCodeClient.getSession = { _, _ in session }
      $0.openCodeClient.transcript = { _, _, _ in [] }
      $0.openCodeClient.familyPendingRequests = { _, _, _ in .init(permissions: []) }
      $0.openCodeClient.pendingInputs = { _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.micPressBegan)
    await store.receive(.dictationReady)
    await store.send(.micPressReleased)
    await store.send(.micPressBegan)
    await store.receive(.dictationReady)

    if mode == "ineligibleAudio" {
      await store.send(.dictation(.stopped(errorMessage: nil, recording: 0, audio: Data([1, 2, 3, 4]))))
    } else {
      first.finish()
      await store.receive(\.dictationStopped)
    }

    if expectsSend {
      #expect(await eventually { !sent.value.isEmpty })
      let body = try #require(sent.value.first)
      #expect(sent.value.count == 1)
      #expect(body.text == "Listen:")
      #expect(body.files?.count == 1)
      #expect(body.files?.first?.uri.hasPrefix("data:audio/wav;base64,") == true)
      #expect(body.metadata?.voice == true)
      #expect(store.state.draft == "")
    } else {
      #expect(sent.value.isEmpty)
      #expect(store.state.draft == "Listen:")
    }
    #expect(store.state.sendingDictation == nil)
    #expect(store.state.dictationPhase == .recording)
    await store.skipInFlightEffects()
  }}
