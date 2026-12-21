import ComposableArchitecture
import Foundation
import Testing
import UIKit
@testable import OpenCode

struct ScreenAwakeTests {
  private let server = OpenCodeServer(url: "http://localhost:4096", username: "", password: "")
  private let session = OpenCodeSession(id: "ses_voice", title: "Fix flaky upload test", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast)

  private func makeStore(_ calls: LockIsolated<[Bool]>, clock: TestClock<Duration>) -> TestStoreOf<AppFeature> {
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: session)
    var app = AppFeature.State()
    app.connection = .connected
    app.home = home
    let store = TestStore(initialState: app) { AppFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.continuousClock = clock
      $0.voiceCall.setMuted = { _ in }
      $0.voiceCall.end = {}
      $0.screenAwake.set = { awake in calls.withValue { $0.append(awake) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return store
  }

  private func voice(_ store: TestStoreOf<AppFeature>, _ action: VoiceFeature.Action) async {
    await store.send(.home(.sessionDetail(.presented(.voice(.presented(action))))))
  }

  /// Settles actions the effects sent back, then reads what the screen was told.
  private func settled(_ store: TestStoreOf<AppFeature>, _ calls: LockIsolated<[Bool]>) async -> [Bool] {
    await store.skipReceivedActions(strict: false)
    return calls.value
  }

  @Test func theScreenStaysAwakeFromConnectingUntilHangUp() async {
    let calls = LockIsolated<[Bool]>([])
    let clock = TestClock()
    let store = makeStore(calls, clock: clock)

    await store.send(.home(.sessionDetail(.presented(.voiceTapped))))
    #expect(store.state.home?.sessionDetail?.voice?.phase == .connecting)
    #expect(await settled(store, calls) == [true], "Connecting already keeps it awake")

    await voice(store, .callEvent(.connected))
    await voice(store, .muteTapped)
    #expect(await settled(store, calls) == [true], "Nothing else in the call touches it")

    await voice(store, .endTapped)
    #expect(store.state.home?.sessionDetail?.voice?.phase == .ended)
    #expect(await settled(store, calls) == [true, false], "Hanging up lets it sleep while the bar sweeps out")
    await clock.advance(by: .seconds(DotScopeSimulation.exitDuration))
    #expect(await settled(store, calls) == [true, false])
    await store.skipInFlightEffects()
  }

  @Test func theBackgroundLetsTheScreenSleepAndReturningKeepsItAwake() async {
    let calls = LockIsolated<[Bool]>([])
    let clock = TestClock()
    let store = makeStore(calls, clock: clock)

    await store.send(.home(.sessionDetail(.presented(.voiceTapped))))
    await voice(store, .callEvent(.connected))
    await store.send(.foregroundChanged(false))
    #expect(store.state.home?.sessionDetail?.voice?.phase == .live, "The call carries on in the background")
    #expect(await settled(store, calls) == [true, false])

    await store.send(.foregroundChanged(true))
    #expect(await settled(store, calls) == [true, false, true])

    // A call that ends in the background never turns it on.
    await store.send(.foregroundChanged(false))
    await voice(store, .endTapped)
    await store.send(.foregroundChanged(true))
    #expect(await settled(store, calls) == [true, false, true, false])
    await store.skipInFlightEffects()
  }

  /// A call that fails as it starts (no API key) turns the screen on and
  /// straight off again, in that order, with nothing left on.
  @Test func aCallThatFailsAsItStartsLeavesTheScreenFreeToSleep() async {
    @Shared(.voiceServerChoice) var voiceServer
    $voiceServer.withLock { $0 = .phone }
    defer { $voiceServer.withLock { $0 = .automatic } }
    let calls = LockIsolated<[Bool]>([])
    let store = makeStore(calls, clock: TestClock())

    await store.send(.home(.sessionDetail(.presented(.voiceTapped))))
    #expect(calls.value == [true])
    await voice(store, .start)
    #expect(store.state.home?.sessionDetail?.voice?.phase == .failed("Add your OpenAI API key in Settings to use Voice."))
    #expect(calls.value == [true, false])
    await store.skipInFlightEffects()
  }

  @Test func aFailedCallLetsTheScreenSleep() async {
    let calls = LockIsolated<[Bool]>([])
    let clock = TestClock()
    let store = makeStore(calls, clock: clock)

    await store.send(.home(.sessionDetail(.presented(.voiceTapped))))
    await voice(store, .callEvent(.connected))
    await voice(store, .callEvent(.serviceError("The connection closed")))
    #expect(store.state.home?.sessionDetail?.voice?.phase == .failed("The connection closed"))
    #expect(await settled(store, calls) == [true, false])
    await store.skipInFlightEffects()
  }

  @Test func leavingHomeMidCallLetsTheScreenSleep() async {
    let calls = LockIsolated<[Bool]>([])
    let clock = TestClock()
    let store = makeStore(calls, clock: clock)

    await store.send(.home(.sessionDetail(.presented(.voiceTapped))))
    await voice(store, .callEvent(.connected))
    await store.send(.pairingCodeScanned("not a pairing code"))
    #expect(store.state.home == nil)
    #expect(await settled(store, calls) == [true, false])
  }

  @Test func dictationKeepsTheScreenAwakeUntilStoppedAndAcrossSubagents() async {
    let calls = LockIsolated<[Bool]>([])
    let (transcripts, feed) = AsyncThrowingStream<String, Error>.makeStream()
    defer { feed.finish() }
    var rootHome = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session], activeSessionIDs: []))
    rootHome.sessionDetail = rootHome.makeDetail(for: session)
    var rootApp = AppFeature.State()
    rootApp.connection = .connected
    rootApp.home = rootHome
    let store = TestStore(initialState: rootApp) { AppFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.continuousClock = TestClock()
      $0.dictation.start = { _ in transcripts }
      $0.dictation.cancel = { _ in feed.finish() }
      $0.screenAwake.set = { awake in calls.withValue { $0.append(awake) } }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.home(.sessionDetail(.presented(.micPressBegan))))
    #expect(store.state.home?.sessionDetail?.dictationPhase == .preparing)
    #expect(calls.value == [true], "Preparing dictation already keeps the screen awake")

    await store.send(.home(.sessionDetail(.presented(.dictationReady))))
    #expect(calls.value == [true])

    await store.send(.foregroundChanged(false))
    #expect(calls.value == [true, false])

    await store.send(.foregroundChanged(true))
    #expect(calls.value == [true, false, true])

    await store.send(.home(.sessionDetail(.presented(.micPressCancelled))))
    #expect(store.state.home?.sessionDetail?.dictationPhase == .idle)
    #expect(await settled(store, calls) == [true, false, true, false])

    // Dictation on a pushed subagent also keeps the screen awake.
    let child = OpenCodeSession(id: "ses_child", title: "Explore", projectID: "p", directory: "/Users/kit/project", updatedAt: .distantPast, parentID: session.id)
    let (childTranscripts, childFeed) = AsyncThrowingStream<String, Error>.makeStream()
    defer { childFeed.finish() }
    var subagentApp = AppFeature.State()
    subagentApp.connection = .connected
    var home = HomeFeature.State(server: server, snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [session, child], activeSessionIDs: []))
    home.sessionDetail = home.makeDetail(for: session)
    home.pushSubagent(child)
    subagentApp.home = home
    let childID = home.subagentStack.ids[0]
    let childCalls = LockIsolated<[Bool]>([])
    let childStore = TestStore(initialState: subagentApp) { AppFeature() } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.continuousClock = TestClock()
      $0.dictation.start = { _ in childTranscripts }
      $0.dictation.cancel = { _ in childFeed.finish() }
      $0.screenAwake.set = { awake in childCalls.withValue { $0.append(awake) } }
    }
    childStore.exhaustivity = .off(showSkippedAssertions: false)

    await childStore.send(.home(.subagentStack(.element(id: childID, action: .micPressBegan))))
    #expect(childCalls.value == [true])
    await childStore.send(.home(.subagentStack(.element(id: childID, action: .micPressCancelled))))
    #expect(await settled(childStore, childCalls) == [true, false])

    await store.skipInFlightEffects()
    await childStore.skipInFlightEffects()
  }

  @Test func idleTimerHoldReassertsOnActivationAndIsolatesWindows() {
    var disabled = false
    var writes: [Bool] = []
    let center = NotificationCenter()
    let hold = IdleTimerHold(
      isDisabled: { disabled },
      setDisabled: {
        disabled = $0
        writes.append($0)
      },
      notifications: center
    )
    let first = UUID(0)
    let second = UUID(1)

    // Acquiring before scene activation writes true, then activation bounces
    // false -> true so UIKit forwards the hold to the newly active scene.
    hold.set(true, holder: first)
    #expect(disabled)
    #expect(writes == [true])

    center.post(name: UIScene.didActivateNotification, object: nil)
    #expect(disabled)
    #expect(writes == [true, false, true])

    // If the system cleared the flag externally while held, activation restores it.
    disabled = false
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    #expect(disabled)
    #expect(writes == [true, false, true, true])

    // A second window joining and leaving never drops the first window's hold.
    hold.set(true, holder: second)
    hold.set(false, holder: second)
    #expect(disabled)
    #expect(writes == [true, false, true, true])

    // Once the last holder releases, the timer re-enables and activation stops writing.
    hold.set(false, holder: first)
    #expect(!disabled)
    #expect(writes == [true, false, true, true, false])
    center.post(name: UIScene.didActivateNotification, object: nil)
    #expect(writes == [true, false, true, true, false])

    // An external hold is preserved when we release, and reclaimed on activation
    // if the other owner drops it while we still want the screen awake.
    disabled = true
    writes.removeAll()
    hold.set(true, holder: first)
    #expect(writes.isEmpty)
    center.post(name: UIScene.didActivateNotification, object: nil)
    #expect(writes.isEmpty)
    hold.set(false, holder: first)
    #expect(disabled)
    #expect(writes.isEmpty)

    hold.set(true, holder: first)
    disabled = false
    center.post(name: UIScene.didActivateNotification, object: nil)
    #expect(disabled)
    #expect(writes == [true])
    hold.set(false, holder: first)
    #expect(!disabled)
    #expect(writes == [true, false])
  }
}
