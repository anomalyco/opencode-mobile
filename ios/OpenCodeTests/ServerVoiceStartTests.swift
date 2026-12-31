import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// What a call does when its route settles after the start: consent waits
/// for the server's list, and the voice follows the route.
@MainActor
@Suite("Server voice start", .serialized)
struct ServerVoiceStartTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "secret", name: "My Mac")
  private let studio = OpenCodeServer(url: "http://studio.local:4096", username: "opencode", password: "studio", name: "Studio")
  private let session = OpenCodeSession(
    id: "ses_voice", title: "Start", projectID: "proj_1", directory: "/project",
    updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
  )
  private let now = Date(timeIntervalSince1970: 1_000)
  private let asking = VoiceAIConsentPolicy(isRequired: true)

  private func reset() {
    @Shared(.voiceEngine) var voiceEngine = .gptLive
    @Shared(.callVoice) var callVoice = .marin
    @Shared(.openAIAPIKey) var apiKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verified: String?
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord] = [:]
    @Shared(.serverVoiceProvider) var serverVoiceProvider = .openAI
    @Shared(.serverVoiceModelChoice) var modelChoice
    @Shared(.voiceServerChoice) var voiceServer
    @Shared(.serverVoiceSupportByServer) var support: [String: ServerVoiceSupport] = [:]
    @Shared(.voiceModelsByServer) var models: [String: ServerVoiceModelsAnswer]
    @Shared(.voiceModelsEpochs) var epochs: [String: Int]
    @Shared(.savedServers) var savedServers
    @Shared(.savedServer) var savedServer
    $voiceEngine.withLock { $0 = .gptLive }
    $callVoice.withLock { $0 = .marin }
    $apiKey.withLock { $0 = nil }
    $verified.withLock { $0 = nil }
    $transcripts.withLock { $0 = [:] }
    $serverVoiceProvider.withLock { $0 = .openAI }
    $modelChoice.withLock { $0 = .unset }
    $voiceServer.withLock { $0 = .automatic }
    $support.withLock { $0 = [:] }
    $models.withLock { $0 = [:] }
    $epochs.withLock { $0 = [:] }
    $savedServers.withLock { $0 = [] }
    $savedServer.withLock { $0 = nil }
    for subject in [VoiceAIConsentSubject.openAI, .geminiLive, .xAI] {
      @Shared(.voiceAIConsent(subject)) var given
      $given.withLock { $0 = false }
    }
  }

  private func know(
    _ catalog: ServerVoiceCatalog?, on host: OpenCodeServer? = nil, support known: ServerVoiceSupport? = .supported
  ) {
    let id = (host ?? server).persistenceID
    @Shared(.serverVoiceSupportByServer) var support: [String: ServerVoiceSupport]
    @Shared(.voiceModelsByServer) var models: [String: ServerVoiceModelsAnswer]
    $support.withLock { $0[id] = known }
    if let catalog { $models.withLock { $0[id] = .listed(catalog) } }
  }

  /// `steps` records the start's haptic, audio, models request and session, in order.
  private func callStore(
    models: ServerVoiceCatalog? = nil, asksConsent: Bool = true,
    configs: LockIsolated<[RealtimeSessionConfig]>,
    stream: AsyncThrowingStream<VoiceCallEvent, any Error> = AsyncThrowingStream { $0.finish() },
    continuation: AsyncThrowingStream<VoiceCallEvent, any Error>.Continuation? = nil,
    gone: String? = nil, probe: ServerVoiceSupport = .unknown,
    steps: LockIsolated<[String]> = LockIsolated([])
  ) -> TestStoreOf<VoiceFeature> {
    let now = now
    return TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = now
      $0.voiceAIConsent = VoiceAIConsentPolicy(isRequired: asksConsent)
      $0.serverVoice.checkSupport = { _ in probe }
      $0.serverVoice.models = { _ in
        steps.withValue { $0.append("models") }
        return models
      }
      $0.haptics.voice = { haptic in steps.withValue { $0.append(haptic.rawValue) } }
      $0.voiceAudio.prepare = { _ in
        steps.withValue { $0.append("prepare") }
        return 1
      }
      $0.voiceAudio.discardPrepared = { _ in steps.withValue { $0.append("discard") } }
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { _, config in
        if let gone, config.serverVoice?.persistenceID == gone { throw ServerVoiceError.unsupportedRoute }
        steps.withValue { $0.append("call") }
        configs.withValue { $0.append(config) }
        continuation?.yield(.connected)
        return stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { continuation?.finish() }
    }
  }

  // MARK: Consent

  @Test func consentWaitsWhileTheListIsStillToCome() throws {
    reset()
    defer { reset() }
    let route = VoiceRoute.server(.openAI(.gptLive))
    let never = VoiceAIConsentPolicy(isRequired: false)
    #expect(VoiceAIConsent.gate(asking, route: route, model: nil, on: server, awaitsServer: true) == .deferred)
    #expect(VoiceAIConsent.gate(never, route: route, model: nil, on: server, awaitsServer: true) == .proceed)
    #expect(VoiceAIConsent.gate(asking, route: route, model: nil, on: server, awaitsServer: false) == .ask(.openAI))
    let xai = try #require(BrokeredVoiceModel(.xai()))
    #expect(VoiceAIConsent.gate(asking, route: .server(.xaiRealtime), model: xai, on: server, awaitsServer: false) == .ask(.xAI))
    #expect(VoiceAIConsent.missing(asking, route: .server(.geminiLive), model: nil, on: server) == .geminiLive)
    #expect(VoiceAIConsent.missing(asking, route: .phoneKey(.gptLive), model: nil, on: server) == nil)
    #expect(VoiceAIConsent.missing(VoiceAIConsentPolicy(isRequired: false), route: route, model: nil, on: server) == nil)
  }

  @Test func customConsentHoldsOnlyOnItsServer() throws {
    let local = try #require(BrokeredVoiceModel(.live("local/a", provider: .configured("local"))))
    let here = VoiceAIConsentSubject(local, on: server)
    @Shared(.voiceAIConsent(here)) var given
    defer { $given.withLock { $0 = false } }
    VoiceAIConsent.record(here)
    #expect(VoiceAIConsent.missing(asking, route: .server(local.route), model: local, on: server) == nil)
    let elsewhere = VoiceAIConsentSubject(local, on: studio)
    #expect(VoiceAIConsent.missing(asking, route: .server(local.route), model: local, on: studio) == elsewhere)
  }

  /// A cold start asks about the provider the list names, never OpenAI
  /// first, and leaves the call as it was before the start.
  @Test func aColdStartAsksAboutTheListedProviderAndUnwinds() async {
    reset()
    defer { reset() }
    know(nil)
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let steps = LockIsolated<[String]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = callStore(
      models: [.xai()], configs: configs, stream: stream.stream, continuation: stream.continuation, steps: steps
    )
    let target = store.state.target

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "My Mac", brand: .openAI)
      $0.startedTarget = target
      $0.activeRoute = .server(.openAI(.gptLive))
    }
    await store.receive(.callModelsLoaded(serverID: server.persistenceID, asked: 0, .listed([.xai()]))) {
      $0.$voiceModelsByServer.withLock { $0[server.persistenceID] = .listed([.xai()]) }
    }
    await store.receive(.callPlaceChanged(VoiceCallPlace(name: "My Mac", brand: .xAI))) {
      $0.callPlace = VoiceCallPlace(name: "My Mac", brand: .xAI)
    }
    await store.receive(.callRouteResolved(.server(.xaiRealtime), usesDelegator: false)) {
      $0.activeRoute = .server(.xaiRealtime)
      $0.activeVoice = .eve
    }
    await store.receive(.aiConsentNeeded(.xAI)) {
      $0.pendingAIConsent = .xAI
      $0.startedTarget = nil
      $0.activeRoute = .phoneKey(.gptLive)
      $0.activeVoice = .marin
      $0.callPlace = nil
    }
    #expect(store.state.awaitsFirstStart)
    #expect(configs.value.isEmpty)
    #expect(steps.value == ["models"], "No microphone or start haptic before consent")
    await store.send(.startIfNeeded)

    await store.send(.aiConsentAnswered(true)) { $0.pendingAIConsent = nil }
    await store.receive(\.start) {
      $0.callPlace = VoiceCallPlace(name: "My Mac", brand: .xAI)
      $0.startedTarget = target
      $0.activeRoute = .server(.xaiRealtime)
      $0.activeVoice = .eve
    }
    await store.receive(.callEvent(.connected)) {
      $0.phase = .live
      $0.connectedAt = now
    }
    #expect(VoiceAIConsent.isGiven(.xAI) && !VoiceAIConsent.isGiven(.openAI))
    #expect(configs.value.map(\.model) == ["acme-xai"])
    #expect(steps.value == ["models", "callStarted", "prepare", "call", "discard"])
    stream.continuation.finish()
    await store.receive(.callEnded(errorMessage: nil)) {
      $0.phase = .ended
      $0.$transcripts.withLock { $0["\(server.id):\(session.id)"] = VoiceTranscriptRecord(endedAt: now, tail: [], log: []) }
    }
    await store.receive(.delegate(.ended))
  }

  /// No list to go by: the built-in model's provider is still asked first.
  @Test func aStartWithoutAListStillAsks() async {
    reset()
    defer { reset() }
    know(nil)
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let steps = LockIsolated<[String]>([])
    let store = callStore(models: nil, configs: configs, steps: steps)
    let target = store.state.target

    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.callPlace = VoiceCallPlace(name: "My Mac", brand: .openAI)
      $0.startedTarget = target
      $0.activeRoute = .server(.openAI(.gptLive))
    }
    await store.receive(.callModelsLoaded(serverID: server.persistenceID, asked: 0, .noAnswer)) {
      $0.$voiceModelsByServer.withLock { $0[server.persistenceID] = .noAnswer }
    }
    await store.receive(.aiConsentNeeded(.openAI)) {
      $0.pendingAIConsent = .openAI
      $0.startedTarget = nil
      $0.activeRoute = .phoneKey(.gptLive)
      $0.callPlace = nil
    }
    await store.send(.aiConsentAnswered(false)) { $0.pendingAIConsent = nil }
    await store.receive(.delegate(.ended))
    #expect(configs.value.isEmpty && !VoiceAIConsent.isGiven(.openAI))
    #expect(steps.value == ["models"])
  }

  /// Consent already given to the listed provider: the haptic and the
  /// microphone start once the list is in, ahead of the session.
  @Test func aColdStartWithConsentStartsAudioAfterTheList() async {
    reset()
    defer { reset() }
    VoiceAIConsent.record(.geminiLive)
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let steps = LockIsolated<[String]>([])
    let store = callStore(models: [.gemini()], configs: configs, probe: .supported, steps: steps)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.start)
    await store.receive(.delegate(.ended))
    #expect(steps.value == ["models", "callStarted", "prepare", "call", "discard"])
    #expect(configs.value.map(\.model) == ["acme-gemini"])
  }

  @Test func aColdStartThatFailsBeforeConsentNeverStartsAudio() async {
    reset()
    defer { reset() }
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let steps = LockIsolated<[String]>([])
    let keyless = callStore(models: [.live(available: false)], configs: configs, probe: .supported, steps: steps)
    keyless.exhaustivity = .off(showSkippedAssertions: false)
    await keyless.send(.start)
    await keyless.receive(.callEnded(errorMessage: ServerVoiceError.missingKeyNotice))
    #expect(steps.value == ["models"])

    reset()
    steps.setValue([])
    let tooOld = callStore(configs: configs, probe: .unsupported, steps: steps)
    tooOld.exhaustivity = .off(showSkippedAssertions: false)
    await tooOld.send(.start)
    await tooOld.receive(.callEnded(errorMessage: ServerVoiceError.unsupportedServerNotice))
    await tooOld.finish()
    #expect(steps.value.filter { $0 != "models" }.isEmpty)
  }

  @Test func aColdStartWithoutConsentToAskStartsAudioAtOnce() async {
    reset()
    defer { reset() }
    know(nil)
    let steps = LockIsolated<[String]>([])
    let store = callStore(models: [.live()], asksConsent: false, configs: LockIsolated([]), steps: steps)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.start)
    await store.receive(.delegate(.ended))
    #expect(steps.value == ["callStarted", "prepare", "models", "call", "discard"])
  }

  @Test func aKnownModelAsksBeforeTheStart() async {
    reset()
    defer { reset() }
    know([.gemini()])
    let store = callStore(configs: LockIsolated<[RealtimeSessionConfig]>([]))
    await store.send(.start) {
      $0.diagnosesFailure = true
      $0.pendingAIConsent = .geminiLive
    }
  }

  // MARK: Routes

  @Test func onlyUnsupportedModelsFailWithoutBlamingAKey() async {
    reset()
    defer { reset() }
    know(nil)
    @Shared(.voiceServerChoice) var choice
    $choice.withLock { $0 = VoiceServerChoice(server) }
    let future = ServerVoiceModel(
      model: "acme/future", name: "Future", engine: .unsupported("acme-duplex"), provider: .configured("acme"),
      transports: [.webrtc], available: true
    )
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let store = callStore(models: [future], asksConsent: false, configs: configs)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.start)
    await store.receive(.callEnded(errorMessage: ServerVoiceError.unsupportedModelsNotice))
    #expect(configs.value.isEmpty)
  }

  /// A call that began on a Grok voice and moved on speaks with the new
  /// route's voice.
  @Test func fallingBackTakesTheNewRoutesVoice() async {
    reset()
    defer { reset() }
    @Shared(.savedServers) var savedServers
    $savedServers.withLock { $0 = [server, studio] }
    know([.xai()])
    know([.live()], on: studio)
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = callStore(
      asksConsent: false, configs: configs, stream: stream.stream, continuation: stream.continuation,
      gone: server.persistenceID
    )
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.start) { $0.activeVoice = .eve }
    await store.receive(.callEvent(.connected))
    #expect(store.state.activeRoute == .server(.openAI(.gptLive)))
    #expect(store.state.activeVoice == .marin)
    #expect(configs.value.map(\.voice) == [.marin])
    stream.continuation.finish()
    await store.receive(.delegate(.ended))
  }

  // MARK: A server updated since it was found too old

  @Test(arguments: [false, true])
  func anUpdatedServerStartsOnItsListedModel(cached: Bool) async {
    reset()
    defer { reset() }
    let catalog: ServerVoiceCatalog = [.xai()]
    know(cached ? catalog : nil, support: .unsupported)
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = callStore(
      models: catalog, asksConsent: false, configs: configs, stream: stream.stream,
      continuation: stream.continuation, probe: .supported
    )
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.start)
    await store.receive(.callEvent(.connected))
    #expect(configs.value.map(\.model) == ["acme-xai"])
    #expect(store.state.activeRoute == .server(.xaiRealtime))
    #expect(store.state.callPlace == VoiceCallPlace(name: "My Mac", brand: .xAI))
    stream.continuation.finish()
    await store.receive(.delegate(.ended))
  }

  @Test(arguments: [false, true])
  func anUpdatedServerWithoutAKeyFailsSayingSo(cached: Bool) async {
    reset()
    defer { reset() }
    let catalog: ServerVoiceCatalog = [.live(available: false)]
    know(cached ? catalog : nil, support: .unsupported)
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let store = callStore(models: catalog, asksConsent: false, configs: configs, probe: .supported)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.start)
    await store.receive(.callEnded(errorMessage: ServerVoiceError.missingKeyNotice))
    #expect(configs.value.isEmpty)
  }

  @Test(arguments: [false, true])
  func anUpdatedServerAsksAboutTheListedProvider(cached: Bool) async {
    reset()
    defer { reset() }
    let catalog: ServerVoiceCatalog = [.gemini()]
    know(cached ? catalog : nil, support: .unsupported)
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let steps = LockIsolated<[String]>([])
    let store = callStore(models: catalog, configs: configs, probe: .supported, steps: steps)
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.start)
    await store.receive(.aiConsentNeeded(.geminiLive))
    #expect(steps.value == (cached ? [] : ["models"]))
    #expect(configs.value.isEmpty)
  }

#if !APP_STORE
  /// A server whose default is a Gemini model, found without the voice
  /// routes by the probe or by the session: Automatic takes the phone's key.
  @Test(arguments: [false, true])
  func anAutomaticGeminiServerFallsBackToThePhoneKey(foundByProbe: Bool) async {
    reset()
    defer { reset() }
    @Shared(.openAIAPIKey) var apiKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verified: String?
    @Shared(.savedServers) var savedServers
    $apiKey.withLock { $0 = "sk-phone" }
    $verified.withLock { $0 = VoiceKeyFingerprint.make(key: "sk-phone", model: VoiceEngine.gptLive.modelID) }
    $savedServers.withLock { $0 = [server, studio] }
    know(
      ServerVoiceCatalog(models: [.live(), .gemini()], defaultModel: "acme-gemini"),
      support: foundByProbe ? nil : .supported
    )
    know([.live()], on: studio)
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = callStore(
      asksConsent: false, configs: configs, stream: stream.stream, continuation: stream.continuation,
      gone: server.persistenceID, probe: .unsupported
    )
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.start) { $0.activeRoute = .server(.geminiLive) }
    await store.receive(.callEvent(.connected))
    #expect(store.state.activeRoute == .phoneKey(.gptLive))
    #expect(store.state.callPlace == nil)
    #expect(configs.value.map(\.model) == [VoiceEngine.gptLive.modelID])
    #expect(configs.value.first?.serverVoice == nil)
    stream.continuation.finish()
    await store.receive(.delegate(.ended))
  }

  @Test func fallingBackToThePhoneKeyTakesItsVoice() async {
    reset()
    defer { reset() }
    @Shared(.openAIAPIKey) var apiKey: String?
    @Shared(.verifiedVoiceKeyFingerprint) var verified: String?
    @Shared(.callVoice) var callVoice = .marin
    $apiKey.withLock { $0 = "sk-phone" }
    $verified.withLock { $0 = VoiceKeyFingerprint.make(key: "sk-phone", model: VoiceEngine.gptLive.modelID) }
    $callVoice.withLock { $0 = .quartz }
    know([.xai()])
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = callStore(
      asksConsent: false, configs: configs, stream: stream.stream, continuation: stream.continuation,
      gone: server.persistenceID
    )
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.start) { $0.activeVoice = .eve }
    await store.receive(.callEvent(.connected))
    #expect(store.state.activeRoute == .phoneKey(.gptLive))
    #expect(store.state.activeVoice == .quartz)
    #expect(configs.value.map(\.voice) == [.quartz])
    stream.continuation.finish()
    await store.receive(.delegate(.ended))
  }
#endif
}
