import ActivityKit
import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Regression tests for P2-app audit fixes (C008, C009, C010, C016).
@MainActor
struct P2appTests {
  private let serverA = OpenCodeServer(url: "https://a.example:4096", username: "kit", password: "pw")
  private let serverB = OpenCodeServer(url: "https://b.example:4096", username: "kit", password: "pw")
  private let t0 = Date(timeIntervalSince1970: 1_000)
  private let emptySnapshot = OpenCodeHomeSnapshot(projects: [], sessions: [], activeSessionIDs: [])

  // MARK: - C008: Live Activities across direct Home replacement

  @Test func replacingHomeDirectlyEndsVoiceCallLiveActivityOnce() async {
    @Shared(.cachedHomeSnapshots) var cachedHomeSnapshots
    let originalCaches = cachedHomeSnapshots
    defer { $cachedHomeSnapshots.withLock { $0 = originalCaches } }

    var home = HomeFeature.State(server: serverA, snapshot: emptySnapshot)
    home.voiceCallActivity = VoiceCallActivityAttributes.ContentState(
      phase: .live,
      isMuted: false,
      startedAt: t0
    )
    var app = AppFeature.State()
    app.connection = .loadingHome(serverB)
    app.connectionAttempt = .init(id: 1, server: serverB)
    app.home = home

    let updates = LockIsolated<[(VoiceCallActivityAttributes.ContentState?, String?)]>([])
    let store = TestStore(initialState: app) { AppFeature() } withDependencies: {
      $0.voiceLiveActivity.update = { content, attributes in
        updates.withValue { $0.append((content, attributes?.sessionID)) }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.homeResponse(attemptID: 1, .success(emptySnapshot)))
    await store.finish()

    #expect(store.state.home?.server.persistenceID == serverB.persistenceID)
    #expect(updates.value.count == 1)
    #expect(updates.value.first?.0 == nil)
    #expect(updates.value.first?.1 == nil)
  }

  @Test func replacingHomeDirectlyEndsDictationLiveActivityOnce() async {
    @Shared(.cachedHomeSnapshots) var cachedHomeSnapshots
    let originalCaches = cachedHomeSnapshots
    defer { $cachedHomeSnapshots.withLock { $0 = originalCaches } }

    var home = HomeFeature.State(server: serverA, snapshot: emptySnapshot)
    home.dictationActivity = DictationActivityAttributes.ContentState(title: "Draft", startedAt: t0)
    var app = AppFeature.State()
    app.connection = .loadingHome(serverB)
    app.connectionAttempt = .init(id: 1, server: serverB)
    app.home = home

    let updates = LockIsolated<[(DictationActivityAttributes.ContentState?, String?)]>([])
    let store = TestStore(initialState: app) { AppFeature() } withDependencies: {
      $0.dictationLiveActivity.update = { content, attributes in
        updates.withValue { $0.append((content, attributes?.serverID)) }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.homeResponse(attemptID: 1, .success(emptySnapshot)))
    await store.finish()

    #expect(store.state.home?.server.persistenceID == serverB.persistenceID)
    #expect(updates.value.count == 1)
    #expect(updates.value.first?.0 == nil)
    #expect(updates.value.first?.1 == nil)
  }

  @Test func clearingLiveActivitiesWithinSameHomeDoesNotDuplicateEnds() async {
    var home = HomeFeature.State(server: serverA, snapshot: emptySnapshot)
    home.voiceCallActivity = VoiceCallActivityAttributes.ContentState(phase: .live, isMuted: false, startedAt: t0)
    home.dictationActivity = DictationActivityAttributes.ContentState(title: "Draft", startedAt: t0)
    var app = AppFeature.State()
    app.home = home

    let voiceEnds = LockIsolated(0)
    let dictationEnds = LockIsolated(0)
    let store = TestStore(initialState: app) {
      AppFeature().endingLiveActivitiesWithHome(Reduce<AppFeature.State, AppFeature.Action> { state, _ in
        state.home?.voiceCallActivity = nil
        state.home?.dictationActivity = nil
        return .none
      })
    } withDependencies: {
      $0.voiceLiveActivity.update = { _, _ in voiceEnds.withValue { $0 += 1 } }
      $0.dictationLiveActivity.update = { _, _ in dictationEnds.withValue { $0 += 1 } }
    }

    await store.send(.scannerDismissed) {
      $0.home?.voiceCallActivity = nil
      $0.home?.dictationActivity = nil
    }
    await store.finish()

    #expect(voiceEnds.value == 0)
    #expect(dictationEnds.value == 0)
  }

  // MARK: - C009: Resonance cancel rollback after health check

  @Test func cancellingResonanceDuringLoadingHomeRemovesSavedServerAndRestoresHistory() async {
    @Shared(.installHistory) var installHistory
    let originalHistory = installHistory
    $installHistory.withLock { $0 = .fresh }
    defer { $installHistory.withLock { $0 = originalHistory } }

    let link = "http://10.0.10.26:4196/auth/connect/abc"
    let paired = OpenCodeServer(url: "http://10.0.10.26:4196", username: "opencode", password: "1790000000.sig")
    let clock = TestClock()
    let listGate = AsyncStream<Void>.makeStream()
    let listStream = listGate.stream
    defer { listGate.continuation.finish() }

    var initial = AppFeature.State()
    initial.resonance.isShowing = true
    initial.resonance.isFirstRun = true

    let store = TestStore(initialState: initial) { AppFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.haptics.play = { _ in }
      $0.openCodeClient.redeemPairing = { _ throws(OpenCodeClientError) in paired }
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        for await _ in listStream { break }
        return .init(projects: [], sessions: [], activeSessionIDs: [])
      }
      $0.shareInbox.removeTargets = { _ in }
      $0.appIconBadge.forget = { _ in }
      $0.sessionNotifications.forget = { _ in }
      $0.systemIntegration.removeServer = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.resonance(.delegate(.scanned(link))))
    await store.receive(\.healthResponse)
    #expect(store.state.connection == .loadingHome(paired))
    #expect(store.state.savedServer == paired)
    #expect(store.state.savedServers == [paired])
    #expect(installHistory == .paired)

    await store.send(.resonance(.cancelPairingTapped))
    await store.receive(\.serverDeleted)
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.savedServer == nil)
    #expect(store.state.savedServers.isEmpty)
    #expect(store.state.cachedHomeSnapshots[paired.persistenceID] == nil)
    #expect(store.state.home == nil)
    #expect(store.state.resonance.landing == .none)
    #expect(store.state.resonance.priorServerIDs == nil)
    #expect(store.state.resonance.priorInstallHistory == nil)
    #expect(installHistory == .fresh)
  }

  @Test func cancellingResonanceDuringPairingMinimumBeatRemovesSavedServerAndRestoresHistory() async {
    @Shared(.installHistory) var installHistory
    let originalHistory = installHistory
    $installHistory.withLock { $0 = .fresh }
    defer { $installHistory.withLock { $0 = originalHistory } }

    let link = "http://10.0.10.26:4196/auth/connect/abc"
    let paired = OpenCodeServer(url: "http://10.0.10.26:4196", username: "opencode", password: "1790000000.sig")
    let clock = TestClock()

    var initial = AppFeature.State()
    initial.resonance.isShowing = true
    initial.resonance.isFirstRun = true

    let store = TestStore(initialState: initial) { AppFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.haptics.play = { _ in }
      $0.date = .constant(t0)
      $0.uuid = .incrementing
      $0.accessibilityAnnouncer = AccessibilityAnnouncer { _, _ in }
      $0.openCodeClient.redeemPairing = { _ throws(OpenCodeClientError) in paired }
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        .init(projects: [], sessions: [], activeSessionIDs: [])
      }
      $0.openCodeClient.transcript = { _, _, _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Not prefetched")
      }
      $0.openCodeClient.viewSession = { _, _, _ in }
      $0.shareInbox.removeTargets = { _ in }
      $0.appIconBadge.forget = { _ in }
      $0.sessionNotifications.forget = { _ in }
      $0.systemIntegration.removeServer = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.resonance(.delegate(.scanned(link))))
    await store.receive(\.resonance.homeLanded)
    #expect(store.state.resonance.landing == .pairing(minimumMet: false, homeReady: true))
    #expect(store.state.savedServer == paired)
    #expect(store.state.cachedHomeSnapshots[paired.persistenceID] != nil)
    #expect(installHistory == .paired)

    await store.send(.resonance(.cancelPairingTapped))
    await store.receive(\.serverDeleted)
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(store.state.savedServer == nil)
    #expect(store.state.savedServers.isEmpty)
    #expect(store.state.cachedHomeSnapshots[paired.persistenceID] == nil)
    #expect(store.state.home == nil)
    #expect(store.state.resonance.landing == .none)
    #expect(store.state.resonance.priorServerIDs == nil)
    #expect(store.state.resonance.priorInstallHistory == nil)
    #expect(installHistory == .fresh)
  }

  @Test func backingOutOfResonanceAfterHomeFailureRemovesSavedServerAndPreservesPairedHistory() async {
    @Shared(.installHistory) var installHistory
    let originalHistory = installHistory
    $installHistory.withLock { $0 = .paired }
    defer { $installHistory.withLock { $0 = originalHistory } }

    let link = "http://10.0.10.26:4196/auth/connect/abc"
    let paired = OpenCodeServer(url: "http://10.0.10.26:4196", username: "opencode", password: "1790000000.sig")
    let clock = TestClock()

    var initial = AppFeature.State()
    initial.resonance.isShowing = true
    initial.resonance.isFirstRun = true

    let store = TestStore(initialState: initial) { AppFeature() } withDependencies: {
      $0.continuousClock = clock
      $0.haptics.play = { _ in }
      $0.openCodeClient.redeemPairing = { _ throws(OpenCodeClientError) in paired }
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
        throw OpenCodeClientError(message: "Load failed")
      }
      $0.shareInbox.removeTargets = { _ in }
      $0.appIconBadge.forget = { _ in }
      $0.sessionNotifications.forget = { _ in }
      $0.systemIntegration.removeServer = { _ in }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    await store.send(.resonance(.delegate(.scanned(link))))
    await store.receive(\.homeResponse)
    #expect(store.state.savedServer == paired)
    #expect(store.state.resonanceScreen.page == .failure)

    await store.send(.resonance(.failureCancelTapped))
    await store.receive(\.serverDeleted)
    await store.finish()

    #expect(store.state.savedServer == nil)
    #expect(store.state.savedServers.isEmpty)
    #expect(store.state.resonance.priorServerIDs == nil)
    #expect(store.state.resonance.priorInstallHistory == nil)
    #expect(installHistory == .paired)
  }

  @Test func resonanceLandingFinishedAndDisappearedClearPriorPairingSnapshot() async {
    let clock = TestClock()
    var landingState = ResonanceFeature.State(
      isFirstRun: true,
      isShowing: true,
      landing: .connected,
      priorServerIDs: ["existing"],
      priorInstallHistory: .fresh,
      savedServerIDs: ["added"],
      priorSavedServerID: "existing",
      supersededServers: [serverA]
    )
    let landingStore = TestStore(initialState: landingState) { ResonanceFeature() } withDependencies: {
      $0.continuousClock = clock
    }
    await landingStore.send(.landingFinished) {
      $0.landing = .none
      $0.isFirstRun = false
      $0.priorServerIDs = nil
      $0.priorInstallHistory = nil
      $0.savedServerIDs = []
      $0.priorSavedServerID = nil
      $0.supersededServers = []
    }

    landingState.landing = .pairing(minimumMet: false, homeReady: false)
    let disappearStore = TestStore(initialState: landingState) { ResonanceFeature() } withDependencies: {
      $0.continuousClock = clock
    }
    await disappearStore.send(.disappeared) {
      $0.isShowing = false
      $0.isFirstRun = false
      $0.landing = .none
      $0.priorServerIDs = nil
      $0.priorInstallHistory = nil
      $0.savedServerIDs = []
      $0.priorSavedServerID = nil
      $0.supersededServers = []
    }
  }

  @Test func cancellingResonanceInOneWindowPreservesConcurrentWindowServerAndHistory() async {
    let keychain = KeychainStorage.inMemory()
    let linkA = "http://10.0.10.26:4196/auth/connect/aaa"
    let linkB = "http://10.0.10.27:4196/auth/connect/bbb"
    let pairedA = OpenCodeServer(url: "http://10.0.10.26:4196", username: "opencode", password: "1790000000.siga")
    let pairedB = OpenCodeServer(url: "http://10.0.10.27:4196", username: "opencode", password: "1790000000.sigb")
    let gateA = AsyncStream<Void>.makeStream()
    let gateB = AsyncStream<Void>.makeStream()
    let streamA = gateA.stream
    let streamB = gateB.stream
    defer {
      gateA.continuation.finish()
      gateB.continuation.finish()
    }

    await withDependencies {
      $0.keychainStorage = keychain
    } operation: {
      @Shared(.installHistory) var installHistory
      @Shared(.savedServer) var savedServer
      @Shared(.savedServers) var savedServers
      let originalHistory = installHistory
      $installHistory.withLock { $0 = .fresh }
      defer { $installHistory.withLock { $0 = originalHistory } }

      var initialA = AppFeature.State()
      initialA.resonance.isShowing = true
      initialA.resonance.isFirstRun = true
      var initialB = AppFeature.State()
      initialB.resonance.isShowing = true
      initialB.resonance.isFirstRun = true

      let storeA = TestStore(initialState: initialA) { AppFeature() } withDependencies: {
        $0.continuousClock = TestClock()
        $0.haptics.play = { _ in }
        $0.openCodeClient.redeemPairing = { _ throws(OpenCodeClientError) in pairedA }
        $0.openCodeClient.health = { _ in }
        $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
          for await _ in streamA { break }
          return .init(projects: [], sessions: [], activeSessionIDs: [])
        }
        $0.shareInbox.removeTargets = { _ in }
        $0.appIconBadge.forget = { _ in }
        $0.sessionNotifications.forget = { _ in }
        $0.systemIntegration.removeServer = { _ in }
      }
      let storeB = TestStore(initialState: initialB) { AppFeature() } withDependencies: {
        $0.continuousClock = TestClock()
        $0.haptics.play = { _ in }
        $0.openCodeClient.redeemPairing = { _ throws(OpenCodeClientError) in pairedB }
        $0.openCodeClient.health = { _ in }
        $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
          for await _ in streamB { break }
          return .init(projects: [], sessions: [], activeSessionIDs: [])
        }
        $0.shareInbox.removeTargets = { _ in }
        $0.appIconBadge.forget = { _ in }
        $0.sessionNotifications.forget = { _ in }
        $0.systemIntegration.removeServer = { _ in }
      }
      storeA.exhaustivity = .off(showSkippedAssertions: false)
      storeB.exhaustivity = .off(showSkippedAssertions: false)

      await storeA.send(.resonance(.delegate(.scanned(linkA))))
      await storeA.receive(\.healthResponse)
      #expect(savedServers == [pairedA])

      await storeB.send(.resonance(.delegate(.scanned(linkB))))
      await storeB.receive(\.healthResponse)
      #expect(savedServers == [pairedB, pairedA])
      #expect(storeA.state.savedServers == [pairedB, pairedA])
      #expect(installHistory == .paired)

      await storeA.send(.resonance(.cancelPairingTapped))
      await storeA.receive(\.serverDeleted)
      await storeA.finish()
      await storeA.skipReceivedActions(strict: false)

      #expect(savedServers == [pairedB])
      #expect(savedServer == pairedB)
      #expect(storeB.state.savedServers == [pairedB])
      #expect(storeB.state.savedServer == pairedB)
      #expect(installHistory == .paired)
      #expect(storeA.state.resonance.priorServerIDs == nil)
      #expect(storeA.state.resonance.priorInstallHistory == nil)
      #expect(storeA.state.resonance.savedServerIDs.isEmpty)

      await storeB.skipInFlightEffects()
    }
  }

  @Test func cancellingFirstRunManualFormRollsBackWithoutAffectingOrdinaryEditing() async {
    let keychain = KeychainStorage.inMemory()
    await withDependencies {
      $0.keychainStorage = keychain
    } operation: {
      @Shared(.installHistory) var installHistory
      @Shared(.savedServer) var savedServer
      @Shared(.savedServers) var savedServers
      let originalHistory = installHistory
      $installHistory.withLock { $0 = .fresh }
      defer { $installHistory.withLock { $0 = originalHistory } }

      var initial = AppFeature.State()
      initial.resonance.isShowing = true
      initial.resonance.isFirstRun = true

      let store = TestStore(initialState: initial) { AppFeature() } withDependencies: {
        $0.continuousClock = TestClock()
        $0.haptics.play = { _ in }
        $0.openCodeClient.health = { _ in }
        $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
          throw OpenCodeClientError(message: "Load failed")
        }
        $0.shareInbox.removeTargets = { _ in }
        $0.appIconBadge.forget = { _ in }
        $0.sessionNotifications.forget = { _ in }
        $0.systemIntegration.removeServer = { _ in }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)

      await store.send(.resonance(.delegate(.openManual)))
      await store.send(.resonance(.delegate(.pasteLink("http://10.0.10.26:4196"))))
      await store.send(.resonance(.connectTapped))
      await store.receive(\.homeResponse)
      await store.receive(\.resonance.pairingEnded)

      #expect(store.state.isEditingServer)
      #expect(store.state.editingSavedServer == nil)
      #expect(savedServers.count == 1)
      #expect(installHistory == .paired)

      await store.send(.cancelEditingTapped)
      await store.receive(\.serverDeleted)
      await store.finish()
      await store.skipReceivedActions(strict: false)

      #expect(!store.state.isEditingServer)
      #expect(savedServer == nil)
      #expect(savedServers.isEmpty)
      #expect(store.state.resonance.priorServerIDs == nil)
      #expect(store.state.resonance.priorInstallHistory == nil)
      #expect(store.state.resonance.savedServerIDs.isEmpty)
      #expect(installHistory == .fresh)

      // Ordinary saved-server editing stays untouched when cancelled.
      let existing = OpenCodeServer(url: "http://10.0.10.28:4196", username: "opencode", password: "pw")
      $savedServer.withLock { $0 = existing }
      $savedServers.withLock { $0 = [existing] }
      $installHistory.withLock { $0 = .paired }

      var editState = AppFeature.State()
      editState.isEditingServer = true
      editState.editingSavedServer = existing
      editState.home = HomeFeature.State(server: existing, snapshot: emptySnapshot)
      let editStore = TestStore(initialState: editState) { AppFeature() }
      editStore.exhaustivity = .off(showSkippedAssertions: false)

      await editStore.send(.cancelEditingTapped)
      await editStore.finish()

      #expect(!editStore.state.isEditingServer)
      #expect(editStore.state.editingSavedServer == nil)
      #expect(savedServer == existing)
      #expect(savedServers == [existing])
      #expect(installHistory == .paired)
    }
  }

  @Test(arguments: ["username", "addresses"])
  func cancellingResonanceRePairingRestoresSupersededServer(change: String) async {
    let keychain = KeychainStorage.inMemory()
    let link = "http://10.0.10.26:4196/auth/connect/abc"
    let old = OpenCodeServer(
      url: "http://10.0.10.26:4196",
      username: "opencode",
      password: "old",
      alternateURLs: change == "addresses" ? ["http://100.64.0.1:4196"] : [],
      name: "Studio"
    )
    let repaired = OpenCodeServer(
      url: "http://10.0.10.26:4196",
      username: change == "username" ? "kit" : "opencode",
      password: "1790000000.sig",
      alternateURLs: change == "addresses" ? ["http://100.64.0.2:4196"] : []
    )
    let listGate = AsyncStream<Void>.makeStream()
    let listStream = listGate.stream
    defer { listGate.continuation.finish() }

    await withDependencies {
      $0.keychainStorage = keychain
    } operation: {
      @Shared(.installHistory) var installHistory
      @Shared(.savedServer) var savedServer
      @Shared(.savedServers) var savedServers
      let originalHistory = installHistory
      let originalServer = savedServer
      let originalServers = savedServers
      $installHistory.withLock { $0 = .paired }
      $savedServer.withLock { $0 = old }
      $savedServers.withLock { $0 = [old] }
      defer {
        $installHistory.withLock { $0 = originalHistory }
        $savedServer.withLock { $0 = originalServer }
        $savedServers.withLock { $0 = originalServers }
      }

      var initial = AppFeature.State()
      initial.home = nil
      initial.connection = .picking
      initial.resonance.isShowing = true
      initial.resonance.isPresented = true

      let store = TestStore(initialState: initial) { AppFeature() } withDependencies: {
        $0.continuousClock = TestClock()
        $0.haptics.play = { _ in }
        $0.openCodeClient.redeemPairing = { _ throws(OpenCodeClientError) in repaired }
        $0.openCodeClient.health = { _ in }
        $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
          for await _ in listStream { break }
          return .init(projects: [], sessions: [], activeSessionIDs: [])
        }
        $0.shareInbox.removeTargets = { _ in }
        $0.appIconBadge.forget = { _ in }
        $0.sessionNotifications.forget = { _ in }
        $0.systemIntegration.removeServer = { _ in }
      }
      store.exhaustivity = .off(showSkippedAssertions: false)

      await store.send(.resonance(.delegate(.scanned(link))))
      await store.receive(\.healthResponse)
      #expect(savedServers.map(\.persistenceID) == [repaired.persistenceID])
      #expect(savedServer?.persistenceID == repaired.persistenceID)
      #expect(store.state.resonance.supersededServers == [old])

      await store.send(.resonance(.cancelPairingTapped))
      await store.receive(\.serverDeleted)
      await store.finish()
      await store.skipReceivedActions(strict: false)

      #expect(savedServers == [old])
      #expect(savedServer == old)
      #expect(installHistory == .paired)
      #expect(store.state.resonance.priorServerIDs == nil)
      #expect(store.state.resonance.priorSavedServerID == nil)
      #expect(store.state.resonance.priorInstallHistory == nil)
      #expect(store.state.resonance.savedServerIDs.isEmpty)
      #expect(store.state.resonance.supersededServers.isEmpty)
    }
  }

  @Test func cancellingResonanceRePairingPreservesConcurrentWindowServers() async {
    let keychain = KeychainStorage.inMemory()
    let linkA = "http://10.0.10.26:4196/auth/connect/aaa"
    let linkB = "http://10.0.10.27:4196/auth/connect/bbb"
    let old = OpenCodeServer(url: "http://10.0.10.26:4196", username: "opencode", password: "old")
    let repairedA = OpenCodeServer(url: "http://10.0.10.26:4196", username: "kit", password: "1790000000.siga")
    let otherB = OpenCodeServer(url: "http://10.0.10.27:4196", username: "opencode", password: "1790000000.sigb")
    let gateA = AsyncStream<Void>.makeStream()
    let gateB = AsyncStream<Void>.makeStream()
    let streamA = gateA.stream
    let streamB = gateB.stream
    defer {
      gateA.continuation.finish()
      gateB.continuation.finish()
    }

    await withDependencies {
      $0.keychainStorage = keychain
    } operation: {
      @Shared(.installHistory) var installHistory
      @Shared(.savedServer) var savedServer
      @Shared(.savedServers) var savedServers
      let originalHistory = installHistory
      let originalServer = savedServer
      let originalServers = savedServers
      $installHistory.withLock { $0 = .paired }
      $savedServer.withLock { $0 = old }
      $savedServers.withLock { $0 = [old] }
      defer {
        $installHistory.withLock { $0 = originalHistory }
        $savedServer.withLock { $0 = originalServer }
        $savedServers.withLock { $0 = originalServers }
      }

      var initialA = AppFeature.State()
      initialA.home = nil
      initialA.connection = .picking
      initialA.resonance.isShowing = true
      initialA.resonance.isPresented = true
      var initialB = AppFeature.State()
      initialB.home = nil
      initialB.connection = .picking
      initialB.resonance.isShowing = true
      initialB.resonance.isPresented = true

      let storeA = TestStore(initialState: initialA) { AppFeature() } withDependencies: {
        $0.continuousClock = TestClock()
        $0.haptics.play = { _ in }
        $0.openCodeClient.redeemPairing = { _ throws(OpenCodeClientError) in repairedA }
        $0.openCodeClient.health = { _ in }
        $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
          for await _ in streamA { break }
          return .init(projects: [], sessions: [], activeSessionIDs: [])
        }
        $0.shareInbox.removeTargets = { _ in }
        $0.appIconBadge.forget = { _ in }
        $0.sessionNotifications.forget = { _ in }
        $0.systemIntegration.removeServer = { _ in }
      }
      let storeB = TestStore(initialState: initialB) { AppFeature() } withDependencies: {
        $0.continuousClock = TestClock()
        $0.haptics.play = { _ in }
        $0.openCodeClient.redeemPairing = { _ throws(OpenCodeClientError) in otherB }
        $0.openCodeClient.health = { _ in }
        $0.openCodeClient.homeSnapshot = { _ throws(OpenCodeClientError) in
          for await _ in streamB { break }
          return .init(projects: [], sessions: [], activeSessionIDs: [])
        }
        $0.shareInbox.removeTargets = { _ in }
        $0.appIconBadge.forget = { _ in }
        $0.sessionNotifications.forget = { _ in }
        $0.systemIntegration.removeServer = { _ in }
      }
      storeA.exhaustivity = .off(showSkippedAssertions: false)
      storeB.exhaustivity = .off(showSkippedAssertions: false)

      await storeA.send(.resonance(.delegate(.scanned(linkA))))
      await storeA.receive(\.healthResponse)
      #expect(savedServers == [repairedA])

      await storeB.send(.resonance(.delegate(.scanned(linkB))))
      await storeB.receive(\.healthResponse)
      #expect(savedServers == [otherB, repairedA])
      #expect(savedServer == otherB)

      await storeA.send(.resonance(.cancelPairingTapped))
      await storeA.receive(\.serverDeleted)
      await storeA.finish()
      await storeA.skipReceivedActions(strict: false)

      #expect(savedServers == [otherB, old])
      #expect(savedServer == otherB)
      #expect(installHistory == .paired)
      #expect(storeA.state.resonance.supersededServers.isEmpty)

      await storeB.skipInFlightEffects()
    }
  }
  // MARK: - C010: Secondary window restoration for non-savedServer target

  @Test func secondaryWindowRestoresTargetedKnownServerEvenWhenNotSavedServer() {
    @Shared(.savedServer) var savedServer
    @Shared(.savedServers) var savedServers
    @Shared(.cachedHomeSnapshots) var cachedHomeSnapshots
    @Shared(.lastViewedSessionIDs) var lastViewedSessionIDs
    let originalServer = savedServer
    let originalServers = savedServers
    let originalCaches = cachedHomeSnapshots
    let originalLastViewed = lastViewedSessionIDs
    defer {
      $savedServer.withLock { $0 = originalServer }
      $savedServers.withLock { $0 = originalServers }
      $cachedHomeSnapshots.withLock { $0 = originalCaches }
      $lastViewedSessionIDs.withLock { $0 = originalLastViewed }
    }

    let sessionA = OpenCodeSession(
      id: "ses_a", title: "A", projectID: "p", directory: "/a",
      updatedAt: t0, idleMilliseconds: 1_000, viewedMilliseconds: 1_000
    )
    let sessionB = OpenCodeSession(
      id: "ses_b", title: "B", projectID: "p", directory: "/b",
      updatedAt: t0, idleMilliseconds: 1_000, viewedMilliseconds: 1_000
    )
    let snapA = OpenCodeHomeSnapshot(projects: [], sessions: [sessionA], activeSessionIDs: [])
    let snapB = OpenCodeHomeSnapshot(projects: [], sessions: [sessionB], activeSessionIDs: [])

    $savedServer.withLock { $0 = serverA }
    $savedServers.withLock { $0 = [serverA, serverB] }
    $cachedHomeSnapshots.withLock {
      $0[serverA.persistenceID] = CachedHomeSnapshot(serverID: serverA.persistenceID, snapshot: snapA, capturedAt: t0)
      $0[serverB.persistenceID] = CachedHomeSnapshot(serverID: serverB.persistenceID, snapshot: snapB, capturedAt: t0)
    }

    let targetB = SessionWindowTarget(serverID: serverB.persistenceID, sessionID: sessionB.id)
    let withOtherSaved = withDependencies {
      $0.homeSnapshotDate = .constant(t0)
    } operation: {
      AppFeature.State(window: targetB)
    }
    #expect(withOtherSaved.home?.server.persistenceID == serverB.persistenceID)
    #expect(withOtherSaved.home?.sessionDetail?.session?.id == sessionB.id)
    #expect(savedServer == serverA)
    #expect(lastViewedSessionIDs[serverB.persistenceID] == nil)

    $savedServer.withLock { $0 = nil }
    let withNilSaved = withDependencies {
      $0.homeSnapshotDate = .constant(t0)
    } operation: {
      AppFeature.State(window: targetB)
    }
    #expect(withNilSaved.home?.server.persistenceID == serverB.persistenceID)
    #expect(withNilSaved.home?.sessionDetail?.session?.id == sessionB.id)
    #expect(savedServer == nil)

    let unknown = withDependencies {
      $0.homeSnapshotDate = .constant(t0)
    } operation: {
      AppFeature.State(window: SessionWindowTarget(serverID: "unknown", sessionID: "ses_x"))
    }
    #expect(unknown.home == nil)
  }

  @Test func targetedSecondaryWindowPreservesSharedReadStateOfRememberedSession() {
    @Shared(.savedServer) var savedServer
    @Shared(.savedServers) var savedServers
    @Shared(.cachedHomeSnapshots) var cachedHomeSnapshots
    @Shared(.lastViewedSessionIDs) var lastViewedSessionIDs
    @Shared(.manuallyUnreadSessionKeys) var manuallyUnreadSessionKeys
    @Shared(.sessionReadDates) var sessionReadDates
    let originalServer = savedServer
    let originalServers = savedServers
    let originalCaches = cachedHomeSnapshots
    let originalLastViewed = lastViewedSessionIDs
    let originalManuallyUnread = manuallyUnreadSessionKeys
    let originalReadDates = sessionReadDates
    defer {
      $savedServer.withLock { $0 = originalServer }
      $savedServers.withLock { $0 = originalServers }
      $cachedHomeSnapshots.withLock { $0 = originalCaches }
      $lastViewedSessionIDs.withLock { $0 = originalLastViewed }
      $manuallyUnreadSessionKeys.withLock { $0 = originalManuallyUnread }
      $sessionReadDates.withLock { $0 = originalReadDates }
    }

    let rememberedA = OpenCodeSession(
      id: "ses_a_unread", title: "Unread A", projectID: "p", directory: "/a",
      updatedAt: t0.addingTimeInterval(10), idleMilliseconds: 2_000, viewedMilliseconds: 1_000
    )
    let rememberedB = OpenCodeSession(
      id: "ses_b_unread", title: "Unread B", projectID: "p", directory: "/b",
      updatedAt: t0.addingTimeInterval(20), idleMilliseconds: 2_000, viewedMilliseconds: 1_000
    )
    let targetB = OpenCodeSession(
      id: "ses_b_target", title: "Target B", projectID: "p", directory: "/b",
      updatedAt: t0.addingTimeInterval(30), idleMilliseconds: 3_000, viewedMilliseconds: 1_000
    )
    let keyA = "\(serverA.persistenceID)|\(rememberedA.id)"
    let keyB = "\(serverB.persistenceID)|\(rememberedB.id)"

    $savedServer.withLock { $0 = serverA }
    $savedServers.withLock { $0 = [serverA, serverB] }
    $cachedHomeSnapshots.withLock {
      $0[serverA.persistenceID] = CachedHomeSnapshot(
        serverID: serverA.persistenceID,
        snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [rememberedA], activeSessionIDs: []),
        capturedAt: t0
      )
      $0[serverB.persistenceID] = CachedHomeSnapshot(
        serverID: serverB.persistenceID,
        snapshot: OpenCodeHomeSnapshot(projects: [], sessions: [rememberedB, targetB], activeSessionIDs: []),
        capturedAt: t0
      )
    }
    let expectedLastViewed = [
      serverA.persistenceID: rememberedA.id,
      serverB.persistenceID: rememberedB.id,
    ]
    $lastViewedSessionIDs.withLock { $0 = expectedLastViewed }
    $manuallyUnreadSessionKeys.withLock { $0 = [keyA, keyB] }
    $sessionReadDates.withLock { $0 = [:] }

    let window = withDependencies {
      $0.homeSnapshotDate = .constant(t0)
    } operation: {
      AppFeature.State(window: SessionWindowTarget(serverID: serverB.persistenceID, sessionID: targetB.id))
    }

    #expect(window.home?.server.persistenceID == serverB.persistenceID)
    #expect(window.home?.sessionDetail?.session?.id == targetB.id)
    #expect(window.home?.lastViewedSessionIDs == [serverB.persistenceID: targetB.id])
    #expect(lastViewedSessionIDs == expectedLastViewed)
    #expect(manuallyUnreadSessionKeys.contains(keyA))
    #expect(manuallyUnreadSessionKeys.contains(keyB))
    #expect(sessionReadDates[keyA] == nil)
    #expect(sessionReadDates[keyB] == nil)
    #expect(window.home?.sessions.first(where: { $0.id == rememberedB.id })?.viewedMilliseconds == 1_000)
  }

  // MARK: - C016: Distinct window targetContentIdentifier per server

  @Test func windowTargetActivityUsesDistinctTargetContentIdentifierPerServer() {
    let first = SessionWindowTarget(serverID: "server-a", sessionID: "ses_1")
    let second = SessionWindowTarget(serverID: "server-b", sessionID: "ses_1")
    let firstActivity = first.userActivity
    let secondActivity = second.userActivity

    #expect(firstActivity.targetContentIdentifier == "session-window/server-a/ses_1")
    #expect(secondActivity.targetContentIdentifier == "session-window/server-b/ses_1")
    #expect(firstActivity.targetContentIdentifier != secondActivity.targetContentIdentifier)
    #expect(SessionWindowTarget(activity: firstActivity) == first)
    #expect(SessionWindowTarget(activity: secondActivity) == second)
  }
}
