import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Server-driven voice: `GET /api/experimental/voice/models` parsed once,
/// routed by `engine` and `transports`, chosen by the saved model and then
/// the server's `default`, and shown under the server's `name`.
@MainActor
@Suite("Server voice catalog", .serialized)
struct ServerVoiceCatalogTests {
  private let server = OpenCodeServer(url: "http://127.0.0.1:4096", username: "opencode", password: "secret", name: "My Mac")
  private let studio = OpenCodeServer(url: "http://studio.local:4096", username: "opencode", password: "studio", name: "Studio")
  private let session = OpenCodeSession(
    id: "ses_voice", title: "Catalog", projectID: "proj_1", directory: "/project",
    updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
  )
  private let context = VoiceInstructions.Context(
    sessionTitle: "Catalog", directoryName: "project", recentMessages: [], previousTail: [], previousEndedAt: nil
  )

  private let a = ServerVoiceModel.live("custom/voice-a", name: "Voice A", provider: .configured("custom"))
  private let b = ServerVoiceModel.realtime("acme/live-1", name: "Acme One", provider: .configured("acme"), transports: [.websocket])
  private let c = ServerVoiceModel.gemini("acme/two", name: "Acme Two", provider: .configured("acme"))
  private let d = ServerVoiceModel.xai("acme/three", name: "Acme Three", provider: .configured("acme"))

  private func reset() {
    @Shared(.voiceEngine) var voiceEngine = .gptLive
    @Shared(.callVoice) var callVoice = .marin
    @Shared(.openAIAPIKey) var apiKey: String?
    @Shared(.xaiAPIKey) var xaiKey: String?
    @Shared(.voiceTranscripts) var transcripts: [String: VoiceTranscriptRecord] = [:]
    @Shared(.serverVoiceProvider) var serverVoiceProvider = .openAI
    @Shared(.serverVoiceModelChoice) var modelChoice
    @Shared(.voiceServerChoice) var voiceServer
    @Shared(.serverVoiceSupportByServer) var supportByServer: [String: ServerVoiceSupport] = [:]
    @Shared(.voiceModelsByServer) var voiceModels: [String: ServerVoiceModelsAnswer]
    @Shared(.voiceModelsEpochs) var voiceModelsEpochs: [String: Int]
    @Shared(.savedServers) var savedServers
    @Shared(.savedServer) var savedServer
    $voiceEngine.withLock { $0 = .gptLive }
    $callVoice.withLock { $0 = .marin }
    $apiKey.withLock { $0 = nil }
    $xaiKey.withLock { $0 = nil }
    $transcripts.withLock { $0 = [:] }
    $serverVoiceProvider.withLock { $0 = .openAI }
    $modelChoice.withLock { $0 = .unset }
    $voiceServer.withLock { $0 = .automatic }
    $supportByServer.withLock { $0 = [:] }
    $voiceModelsEpochs.withLock { $0 = [:] }
    $voiceModels.withLock { $0 = [:] }
    $savedServers.withLock { $0 = [] }
    $savedServer.withLock { $0 = nil }
  }

  private func know(_ catalog: ServerVoiceCatalog, on server: OpenCodeServer? = nil) {
    let id = (server ?? self.server).persistenceID
    @Shared(.serverVoiceSupportByServer) var support: [String: ServerVoiceSupport]
    @Shared(.voiceModelsByServer) var models: [String: ServerVoiceModelsAnswer]
    $support.withLock { $0[id] = .supported }
    $models.withLock { $0[id] = .listed(catalog) }
  }

  private func decode(_ json: String) throws -> ServerVoiceCatalog {
    try ServerVoiceCatalog.decode(Data(json.utf8))
  }

  private func config(_ listed: ServerVoiceModel, voice: CallVoice = .marin) throws -> RealtimeSessionConfig {
    let model = try #require(BrokeredVoiceModel(listed))
    return VoiceRoute.server(model.route).sessionConfig(
      voice: voice, context: context, isAtEar: false, server: server, brokered: model
    )
  }

  // MARK: Decoding

  @Test func everyFieldOfTheCatalogDecodes() throws {
    let catalog = try decode("""
    { "data": { "default": "acme/live-1", "models": [
      { "model": "custom/voice-a", "name": "Voice A", "engine": "openai-live", "provider": "custom", "transports": ["webrtc"], "available": true },
      { "model": "acme/live-1", "name": "Acme One", "engine": "openai-realtime", "provider": "acme", "transports": ["webrtc", "websocket"], "available": true },
      { "model": "demo-3", "name": "Demo Three", "engine": "xai-realtime", "provider": "xai", "transports": ["websocket"], "available": false },
      { "model": "demo-4", "name": "Demo Four", "engine": "gemini-live", "provider": "google", "transports": ["websocket"], "available": true },
      { "model": "demo-5", "name": "Demo Five", "engine": "openai-live", "provider": "opencode", "transports": ["webrtc"], "available": true },
      { "model": "demo-6", "name": "Demo Six", "engine": "openai-live", "provider": "openai", "transports": ["webrtc"], "available": false }
    ] } }
    """)
    #expect(catalog.defaultModel == "acme/live-1")
    #expect(catalog.models == [
      a,
      .realtime("acme/live-1", name: "Acme One", provider: .configured("acme")),
      .xai("demo-3", name: "Demo Three", available: false),
      .gemini("demo-4", name: "Demo Four"),
      .live("demo-5", name: "Demo Five", provider: .openCode),
      .live("demo-6", name: "Demo Six", available: false),
    ])
    #expect(catalog.runnable.map(\.id) == ["custom/voice-a", "acme/live-1", "demo-4", "demo-5"])
    #expect(catalog.runnable.map(\.call) == [.live, .realtime(.either), .geminiLive, .live])
    #expect(try decode(#"{ "data": { "models": [] } }"#).defaultModel == nil)
  }

  @Test func enginesRoundTripTheirWireNames() {
    for wire in ["openai-live", "openai-realtime", "xai-realtime", "gemini-live"] {
      let engine = ServerVoiceEngine(wire: wire)
      #expect(engine != .unsupported(wire))
      #expect(engine.wire == wire)
    }
    #expect(ServerVoiceEngine(wire: "acme-duplex") == .unsupported("acme-duplex"))
    #expect(ServerVoiceEngine(wire: "acme-duplex").wire == "acme-duplex")
  }

  @Test func aMalformedListingIsRejected() {
    #expect(throws: DecodingError.self) {
      try decode(#"{ "data": { "models": [{ "model": "", "name": "A", "engine": "openai-live", "provider": "acme", "transports": [], "available": true }] } }"#)
    }
    for provider in ["", "  \\n"] {
      #expect(throws: DecodingError.self) {
        try decode(#"{ "data": { "models": [{ "model": "acme/a", "name": "A", "engine": "openai-live", "provider": "\#(provider)", "transports": ["webrtc"], "available": true }] } }"#)
      }
    }
    #expect(ServerVoiceHost(wire: " ") == nil)
    #expect(ServerVoiceHost(wire: " acme ") == .configured("acme"))
    #expect(ServerVoiceHost(wire: " xai") == .xAI)
  }

  @Test func aMalformedListingLeavesTheRest() throws {
    let catalog = try decode("""
    { "data": { "models": [
      { "model": "acme/a", "engine": "openai-live", "provider": " ", "transports": ["webrtc"], "available": true },
      { "model": 7 },
      "nonsense",
      { "model": "acme-live", "name": "Acme live", "engine": "openai-live", "provider": "openai", "transports": ["webrtc"], "available": true }
    ] } }
    """)
    #expect(catalog.models == [.live()])
  }

  @Test func missingFieldsTakeTheEnginesOwn() throws {
    let catalog = try decode("""
    { "data": { "models": [
      { "model": "acme/a", "engine": "openai-realtime", "provider": "acme", "available": true },
      { "model": "demo-4", "name": "Demo Four", "engine": "gemini-live", "transports": ["websocket"], "available": true },
      { "model": "gpt-live-1", "available": true },
      { "model": "gpt-realtime-2", "provider": "openai", "available": true },
      { "model": "grok-voice-3.0", "transports": ["websocket"], "available": true },
      { "model": "gemini-3.8-live", "available": true }
    ] } }
    """)
    #expect(catalog.models == [
      .realtime("acme/a", name: "acme/a", provider: .configured("acme")),
      .gemini("demo-4", name: "Demo Four"),
      .live("gpt-live-1", name: "gpt-live-1"),
      .realtime("gpt-realtime-2", name: "gpt-realtime-2"),
      .xai("grok-voice-3.0", name: "grok-voice-3.0"),
      .gemini("gemini-3.8-live", name: "gemini-3.8-live"),
    ])
  }

  @Test func anEmptyNameShowsTheModelID() throws {
    let catalog = try decode(#"{ "data": { "models": [{ "model": "acme/a", "name": " ", "engine": "openai-live", "provider": "acme", "transports": ["webrtc"], "available": true }] } }"#)
    #expect(catalog.models.map(\.name) == ["acme/a"])
  }

  /// Servers from before `engine` are read by provider and transports.
  @Test func aListingFromBeforeEnginesStillReads() throws {
    let catalog = try decode("""
    { "data": { "models": [
      { "model": "old-1", "provider": "opencode", "transports": ["webrtc"], "available": true },
      { "model": "old-2", "provider": "openai", "transports": ["webrtc", "websocket"], "available": true },
      { "model": "old-3", "provider": "xai", "transports": ["websocket"], "available": true },
      { "model": "old-4", "provider": "google", "transports": ["websocket"], "available": true },
      { "model": "old-5", "provider": "acme", "transports": ["websocket"], "available": true },
      { "model": "old-6", "provider": "openai", "transports": ["websocket"], "available": true }
    ] } }
    """)
    #expect(catalog.models.map(\.engine) == [
      .openAILive, .openAIRealtime, .xaiRealtime, .geminiLive, .unsupported(""), .openAIRealtime,
    ])
    #expect(catalog.models.first?.name == "old-1")
  }

  // MARK: Routing

  /// The engine alone decides the route, whatever the ID looks like.
  @Test func customModelsRouteByEngineAlone() throws {
    let cases: [(ServerVoiceModel, VoiceRoute.Server)] = [
      (a, .openAI(.gptLive)),
      (b, .openAI(.realtime)),
      (c, .geminiLive),
      (d, .xaiRealtime),
      // IDs that look like another engine's still follow `engine`.
      (.gemini(LiveSessionConfig.defaultModel), .geminiLive),
      (.live(RealtimeSessionConfig.defaultModel), .openAI(.gptLive)),
      (.realtime(GeminiLiveSessionConfig.defaultModel), .openAI(.realtime)),
    ]
    for (listed, expected) in cases {
      let readiness = VoiceReadiness(answers: [server.persistenceID: .listed([listed])])
      let broker = VoiceBroker(choice: .automatic, connected: server, saved: [], readiness: readiness)
      let route = broker.route(engine: .gptLive, support: .supported, hasOpenAIKey: false, hasXAIKey: false)
      #expect(route == .server(expected))
#if !APP_STORE
      // Found without the voice routes, Automatic falls back whatever the engine.
      #expect(broker.route(engine: .realtime, support: .unsupported, hasOpenAIKey: true, hasXAIKey: false) == .phoneKey(.realtime))
      #expect(broker.route(engine: .gptLive, support: .unsupported, hasOpenAIKey: false, hasXAIKey: false) == .unavailable(.missingPhoneKey(.gptLive)))
#endif
      let picked = VoiceBroker(choice: VoiceServerChoice(server), connected: server, saved: [], readiness: readiness)
      #expect(picked.route(engine: .gptLive, support: .unsupported, hasOpenAIKey: true, hasXAIKey: false) == .unavailable(.serverUnsupported))
      let config = route.sessionConfig(voice: .marin, context: context, isAtEar: false, server: server, brokered: broker.model)
      #expect(config.model == listed.model)
      #expect(config.serverVoice == server)
      #expect(config.engine == route.engine)
      switch expected {
      case .openAI(.gptLive): #expect(config.liveSessionConfig().model == listed.model)
      case .geminiLive:
        #expect(config.provider == .geminiLive)
        #expect(GeminiLiveSessionConfig(from: config).model == listed.model)
      case .openAI(.realtime), .xaiRealtime: #expect(config.provider == .openAI)
      }
    }
  }

  @Test func transportsLimitWhatRuns() {
    func call(_ engine: ServerVoiceEngine, _ transports: Set<ServerVoiceTransport>) -> BrokeredVoiceModel.Call? {
      BrokeredVoiceModel(ServerVoiceModel(
        model: "acme/demo", name: "Demo", engine: engine, provider: .configured("acme"), transports: transports, available: true
      ))?.call
    }
    #expect(call(.openAILive, [.webrtc]) == .live)
    #expect(call(.openAILive, [.websocket]) == nil)
    #expect(call(.openAIRealtime, [.webrtc]) == .realtime(.webrtc))
    #expect(call(.openAIRealtime, [.websocket]) == .realtime(.websocket))
    #expect(call(.openAIRealtime, [.webrtc, .websocket]) == .realtime(.either))
    #expect(call(.openAIRealtime, []) == nil)
    #expect(call(.xaiRealtime, [.websocket]) == .xaiRealtime)
    #expect(call(.xaiRealtime, [.webrtc]) == nil)
    #expect(call(.geminiLive, [.websocket]) == .geminiLive)
    #expect(call(.geminiLive, [.webrtc]) == nil)
  }

  @Test func unknownEnginesAndTransportsAreSkipped() throws {
    let catalog = try decode("""
    { "data": { "default": "acme/future", "models": [
      { "model": "acme/future", "name": "Future", "engine": "acme-duplex", "provider": "acme", "transports": ["webrtc"], "available": true },
      { "model": "acme/quic", "name": "Quic", "engine": "openai-realtime", "provider": "acme", "transports": ["webtransport"], "available": true },
      { "model": "acme/live-1", "name": "Acme One", "engine": "openai-realtime", "provider": "acme", "transports": ["webtransport", "websocket"], "available": true }
    ] } }
    """)
    #expect(catalog.models.count == 3)
    #expect(catalog.models[0].engine == .unsupported("acme-duplex"))
    #expect(catalog.models[1].transports.isEmpty)
    #expect(catalog.models[2] == b)
    #expect(catalog.runnable.map(\.id) == ["acme/live-1"])
    #expect(catalog.select()?.id == "acme/live-1")
    #expect(catalog.select(.model("acme/future"))?.id == "acme/live-1")
  }

  @Test func aModelForAnotherRouteIsNeverSent() throws {
    let model = try #require(BrokeredVoiceModel(a))
    let phone = VoiceRoute.phoneKey(.gptLive).sessionConfig(
      voice: .marin, context: context, isAtEar: false, server: server, brokered: model
    )
    #expect(phone.model == VoiceEngine.gptLive.modelID)
    #expect(phone.brokered == nil && phone.serverVoice == nil)
  }

  // MARK: Wire

  @Test func theBrokerIsAskedForTheListedID() async throws {
    let asked = LockIsolated<[ServerVoiceSessionRequest]>([])
    let live = try config(a).liveSessionConfig()
    let realtime = try config(b)
    let xai = try config(d)
    let gemini = GeminiLiveSessionConfig(from: try config(c))
    await withDependencies {
      $0.serverVoice.createSession = { _, request in
        asked.withValue { $0.append(request) }
        throw ServerVoiceError.rejected(status: 503, message: "Not now")
      }
    } operation: {
      _ = try? await VoiceBrokerTransport(server: server).exchange(config: live, sdp: "offer")
      _ = try? await RealtimeClient.liveValue.connect("", realtime)
      _ = try? await RealtimeClient.liveValue.connect("", xai)
      _ = try? await GeminiLiveClient.liveValue.connect("", gemini)
    }
    #expect(asked.value.map(\.model) == ["custom/voice-a", "acme/live-1", "acme/three", "acme/two"])
    #expect(Array(asked.value.map(\.transport).dropFirst()) == [.websocket, .websocket, .websocket])
  }

  @Test func upstreamFramesLeaveTheListedIDOut() throws {
    let realtime = try config(b)
    #expect(realtime.sessionPayload(includeAudioFormat: true)["model"] == .string("acme/live-1"))
    #expect(realtime.sessionUpdate["session"]?["model"] == nil)
    #expect(realtime.sessionUpdate["session"]?["type"] == .string("realtime"))
    let phone = RealtimeSessionConfig(instructions: "", tools: [])
    #expect(phone.sessionUpdate["session"]?["model"] == .string(RealtimeSessionConfig.defaultModel))

    let gemini = GeminiLiveSessionConfig(from: try config(c))
    #expect(gemini.model == "acme/two")
    #expect(gemini.setupBody["model"] == .string("models/two"))
    #expect(GeminiLiveSessionConfig(from: try config(.gemini("demo-4"))).modelResourceName == "models/demo-4")
  }

  @Test func theVoiceFitsTheListedEngine() throws {
    #expect(try config(b, voice: .quartz).voice == .marin)
    #expect(try config(a, voice: .quartz).voice == .quartz)
    let xai = try config(d, voice: .marin)
    #expect(xai.voice == .eve)
    #expect(xai.sessionUpdate["session"]?["voice"] == .string("eve"))
  }

  // MARK: Selection

  @Test func selectionPrefersTheSavedModelThenTheDefaultThenTheFirst() {
    let off = ServerVoiceModel.live("acme/off", available: false)
    let catalog = ServerVoiceCatalog(models: [off, a, b, c], defaultModel: "acme/live-1")
    #expect(catalog.select(.model("acme/two"))?.id == "acme/two")
    #expect(catalog.select()?.id == "acme/live-1")
    #expect(catalog.select(.model("acme/off"))?.id == "acme/live-1", "Saved but unavailable")
    #expect(catalog.select(.model("acme/gone"))?.id == "acme/live-1", "Saved but no longer listed")

    #expect(ServerVoiceCatalog(models: [off, a, b]).select()?.id == "custom/voice-a")
    #expect(ServerVoiceCatalog(models: [off, a, b], defaultModel: "acme/off").select()?.id == "custom/voice-a")
    #expect(ServerVoiceCatalog(models: [off, a, b], defaultModel: "acme/gone").select()?.id == "custom/voice-a")
    #expect(ServerVoiceCatalog(models: [off], defaultModel: "acme/off").select() == nil)
    #expect(ServerVoiceCatalog(models: []).select() == nil)
  }

  @Test func anEarlierBuildsChoiceHoldsWhileItsEngineIsListed() {
    func preference(_ choice: ServerVoiceModelChoice, _ provider: ServerVoiceProvider, _ engine: VoiceEngine) -> ServerVoicePreference {
      ServerVoicePreference(choice, legacyProvider: provider, legacyEngine: engine)
    }
    #expect(preference(.unset, .openAI, .gptLive) == .none)
    #expect(preference(.unset, .geminiLive, .realtime) == .engine(.geminiLive))
    #expect(preference(.unset, .openAI, .realtime) == .engine(.openAI(.realtime)))
    #expect(preference(.automatic, .geminiLive, .realtime) == .none)
    #expect(preference(.model("acme/two"), .openAI, .realtime) == .model("acme/two"))

    let later = ServerVoiceModel.gemini("acme/later")
    let catalog = ServerVoiceCatalog(models: [a, c, later], defaultModel: "acme/later")
    #expect(catalog.select(.engine(.geminiLive))?.id == "acme/later")
    #expect(ServerVoiceCatalog(models: [a, c, later]).select(.engine(.geminiLive))?.id == "acme/two")
    #expect(catalog.select(.engine(.openAI(.realtime)))?.id == "acme/later")
  }

  @Test func theSavedChoiceRoundTrips() {
    for choice in [ServerVoiceModelChoice.unset, .automatic, .model("custom/voice-a"), .model("automatic")] {
      #expect(ServerVoiceModelChoice(rawValue: choice.rawValue) == choice)
    }
    #expect(ServerVoiceModelChoice(rawValue: "model:") == .unset)
    #expect(ServerVoiceModelChoice(rawValue: "nonsense") == .unset)
  }

  /// Automatic takes any engine the server offers, ahead of the phone's key.
  @Test func automaticTakesWhicheverEngineTheServerOffers() {
    func pick(_ answers: [String: ServerVoiceModelsAnswer], choice: ServerVoiceModelChoice = .unset) -> VoicePick {
      VoicePick.resolve(
        choice: .automatic, provider: .openAI, connected: server, saved: [server, studio],
        readiness: VoiceReadiness(answers: answers, hasPhoneKey: true, modelChoice: choice)
      )
    }
    let gemini = pick([server.persistenceID: .listed([c])])
    #expect(gemini.server == server && gemini.isAutomatic)
    #expect(gemini.provider == .geminiLive && gemini.model?.id == "acme/two")
    #expect(pick([server.persistenceID: .listed([d])]).model?.route == .xaiRealtime)
    #expect(pick([server.persistenceID: .listed([a, b])], choice: .model("acme/live-1")).model?.id == "acme/live-1")

    let elsewhere = VoicePick.resolve(
      choice: .automatic, provider: .openAI, connected: server, saved: [server, studio],
      readiness: VoiceReadiness(answers: [
        server.persistenceID: .listed([.live(available: false)]),
        studio.persistenceID: .listed(ServerVoiceCatalog(models: [a, c], defaultModel: "acme/two")),
      ])
    )
    #expect(elsewhere.server == studio && elsewhere.model?.id == "acme/two")
  }

  @Test func aListOfOnlyUnsupportedModelsIsntMissingAKey() {
    let future = ServerVoiceModel(
      model: "acme/future", name: "Future", engine: .unsupported("acme-duplex"), provider: .configured("acme"),
      transports: [.webrtc], available: true
    )
    let quic = ServerVoiceModel.realtime(transports: [])
    #expect(VoiceProviderState.server(.listed([future]), support: .supported) == .unsupported)
    #expect(VoiceProviderState.server(.listed([.live(available: false), quic]), support: .supported) == .unsupported)
    #expect(VoiceProviderState.server(.listed([.live(available: false)]), support: .supported) == .noKey)
    #expect(VoiceProviderState.unsupported.label == "Not supported")
    let readiness = VoiceReadiness(answers: [server.persistenceID: .listed([future])])
    #expect(VoiceBroker(choice: VoiceServerChoice(server), connected: server, saved: [], readiness: readiness).listsNoModel)
    let diagnosis = VoiceCallDiagnosis.diagnose(
      message: ServerVoiceError.unsupportedModelsNotice, route: .server(.openAI(.gptLive)), place: "My Mac"
    )
    #expect(diagnosis.sentence == "This app doesn’t support the voice models on My Mac.")
    #expect(diagnosis.fix == .chooseProvider)
  }

  @Test func theTileFollowsWhoRunsTheModel() throws {
    func brand(_ listed: ServerVoiceModel) throws -> VoiceProviderOption.Brand {
      VoiceProviderOption.Brand(try #require(BrokeredVoiceModel(listed)))
    }
    #expect(try brand(.live()) == .openAI)
    #expect(try brand(.live(provider: .openCode)) == .openCode)
    #expect(try brand(.gemini()) == .gemini)
    #expect(try brand(.xai()) == .xAI)
    for listed in [a, b, c, d] { #expect(try brand(listed) == .custom) }
  }

  @Test func consentFollowsWhoHearsTheCall() throws {
    func subject(_ listed: ServerVoiceModel, on host: OpenCodeServer? = nil) throws -> VoiceAIConsentSubject {
      VoiceAIConsentSubject(try #require(BrokeredVoiceModel(listed)), on: host ?? server)
    }
    #expect(try subject(.live()) == .openAI)
    #expect(try subject(.live(provider: .openCode)) == .openAI)
    #expect(try subject(.gemini()) == .geminiLive)
    #expect(try subject(.xai()) == .xAI)
    let custom = try subject(a)
    let host = try #require(ServerVoiceCustomHost("custom"))
    #expect(custom == .custom(VoiceAIConsentSubject.Custom(serverID: server.persistenceID, host: host)))
    #expect(VoiceAIConsent.company(custom) == "custom")
    let key = try subject(b).storageKey
    #expect(try key == subject(c).storageKey)
    #expect(try key != subject(b, on: studio).storageKey, "Scoped to the server")
    #expect(!custom.storageKey.contains("."))
    #expect(VoiceAIConsentSubject.openAI.storageKey == "openai")
    #expect(VoiceAIConsentSubject.geminiLive.storageKey == "gemini-live")
  }

  // MARK: Settings

  @Test func settingsShowTheServersNames() {
    reset()
    defer { reset() }
    know(ServerVoiceCatalog(models: [a, b, .live("acme/off", available: false)], defaultModel: "acme/live-1"))
    let settings = VoiceSettingsFeature.State(server: server)
    let catalog = settings.providerCatalog
    #expect(catalog.active.title == "Acme One")
    #expect(catalog.active.name == "Acme One on My Mac")
    #expect(catalog.active.state == .ready)
    #expect(catalog.others.map(\.title) == ["Voice A"])
    #expect(catalog.others.map(\.model?.id) == ["custom/voice-a"])
    #expect(settings.modelRowValue == "Acme One")
    #expect(settings.brokeredModels.map(\.name) == ["Voice A", "Acme One"])
    #expect(settings.callVoiceEngine == .realtime)
    #expect(settings.delegatorRouteAvailability == .unsupportedEngine(.realtime))
    #expect(settings.keySource == .serverModel(name: "Acme One"))
    #expect(settings.keySource.footer == "Calls use Acme One through your server.")
    #expect(settings.keyBadgeTitle == "Acme One")
    #expect(settings.keyRowTitle == "On Your Server")
    #expect(settings.serverModelSelection == .automatic)
  }

  @Test func aPinnedServerCanGoBackToItsDefault() async {
    reset()
    defer { reset() }
    know(ServerVoiceCatalog(models: [a, b], defaultModel: "acme/live-1"))
    var state = VoiceSettingsFeature.State(server: server)
    state.$voiceServer.withLock { $0 = VoiceServerChoice(server) }
    state.$serverVoiceModelChoice.withLock { $0 = .model("custom/voice-a") }
    state.previewingVoice = .marin
    #expect(state.serverModelSelection == .model("custom/voice-a"))
    #expect(state.holdsServerModel)
    let stopped = LockIsolated(false)
    let store = TestStore(initialState: state) {
      VoiceSettingsFeature()
    } withDependencies: {
      $0.voicePreview.stop = { stopped.setValue(true) }
    }
    await store.send(.serverVoiceModelChosen(.automatic)) {
      $0.$serverVoiceModelChoice.withLock { $0 = .automatic }
      $0.previewingVoice = nil
    }
    await store.finish()
    #expect(stopped.value)
    #expect(store.state.serverModelSelection == .automatic && !store.state.holdsServerModel)
    #expect(store.state.modelRowValue == "Acme One")
    #expect(store.state.voiceServer == VoiceServerChoice(server), "The server stays pinned")
  }

  /// A saved model that can't run here leaves the server's default checked,
  /// so the model standing in for it can still be chosen.
  @Test func aSavedModelThatCantRunChecksAutomatic() async {
    reset()
    defer { reset() }
    know(ServerVoiceCatalog(models: [a, b, .live("acme/off", available: false)], defaultModel: "acme/live-1"))
    let state = VoiceSettingsFeature.State(server: server)
    state.$voiceEngine.withLock { $0 = .realtime }
    #expect(state.serverModelSelection == .model("acme/live-1"), "An earlier build's engine, listed")
    state.$serverVoiceProvider.withLock { $0 = .geminiLive }
    #expect(state.serverModelSelection == .automatic, "An earlier build's engine, not listed")
    state.$serverVoiceProvider.withLock { $0 = .openAI }
    for stale in ["acme/gone", "acme/off"] {
      state.$serverVoiceModelChoice.withLock { $0 = .model(stale) }
      #expect(state.brokeredModel?.id == "acme/live-1")
      #expect(state.serverModelSelection == .automatic)
      #expect(state.holdsServerModel, "The stale choice can still be cleared")
    }
    let store = TestStore(initialState: state) { VoiceSettingsFeature() }
    await store.send(.serverVoiceModelChosen(.model("acme/live-1"))) {
      $0.$serverVoiceModelChoice.withLock { $0 = .model("acme/live-1") }
    }
    #expect(store.state.serverModelSelection == .model("acme/live-1"))
  }

  @Test func choosingAModelIsSavedAndEveryEntryPointFollows() async {
    reset()
    defer { reset() }
    know([a, c, d])
    let store = TestStore(initialState: VoiceSettingsFeature.State(server: server)) { VoiceSettingsFeature() }
    #expect(store.state.route == .server(.openAI(.gptLive)))

    await store.send(.serverVoiceModelChosen(.model("acme/three"))) {
      $0.$serverVoiceModelChoice.withLock { $0 = .model("acme/three") }
    }
    #expect(store.state.modelRowValue == "Acme Three")
    #expect(store.state.callVoiceEngine == .grok)
    #expect(store.state.showsProviderRow)
    #expect(SessionFeature.State(server: server, session: session).voiceRoute == .server(.xaiRealtime))
    #expect(VoiceRoutePreferences().route(server: server) == .server(.xaiRealtime))

    await store.send(.serverVoiceModelChosen(.automatic)) {
      $0.$serverVoiceModelChoice.withLock { $0 = .automatic }
    }
    #expect(store.state.modelRowValue == "Voice A")
  }

  @Test func choosingAModelReplacesAnEarlierGeminiChoice() async {
    reset()
    defer { reset() }
    know([a, c])
    let state = VoiceSettingsFeature.State(server: server)
    state.$serverVoiceProvider.withLock { $0 = .geminiLive }
    #expect(state.modelRowValue == "Acme Two")
    let store = TestStore(initialState: state) { VoiceSettingsFeature() }
    await store.send(.serverVoiceModelChosen(.model("custom/voice-a"))) {
      $0.$serverVoiceModelChoice.withLock { $0 = .model("custom/voice-a") }
      $0.$voiceServer.withLock { $0 = VoiceServerChoice(server) }
      $0.$serverVoiceProvider.withLock { $0 = .openAI }
    }
    #expect(store.state.modelRowValue == "Voice A")
    #expect(!store.state.broker.isAutomatic)
  }

#if !APP_STORE
  @Test func choosingAModelLeavesGrokOnThePhoneKey() async {
    reset()
    defer { reset() }
    know([a, b])
    let state = VoiceSettingsFeature.State(server: server)
    state.$voiceEngine.withLock { $0 = .grok }
    #expect(state.keySource == .phone(.xAI))
    #expect(state.brokeredModel == nil)
    #expect(state.brokeredModels.count == 2)
    #expect(state.serverModelSelection == nil)
    let store = TestStore(initialState: state) { VoiceSettingsFeature() }
    await store.send(.serverVoiceModelChosen(.model("acme/live-1"))) {
      $0.$serverVoiceModelChoice.withLock { $0 = .model("acme/live-1") }
      $0.$voiceEngine.withLock { $0 = .gptLive }
    }
    #expect(store.state.route == .server(.openAI(.realtime)))
  }

  // MARK: Calls

  /// Starts a call and returns what it started with and the route it ran on.
  private func startCall(
    models: ServerVoiceCatalog? = nil, delegator: Bool = false
  ) async -> (configs: [RealtimeSessionConfig], state: VoiceFeature.State) {
    let configs = LockIsolated<[RealtimeSessionConfig]>([])
    let stream = AsyncThrowingStream.makeStream(of: VoiceCallEvent.self)
    let store = TestStore(initialState: VoiceFeature.State(server: server, session: session)) {
      VoiceFeature()
    } withDependencies: {
      $0.date.now = Date(timeIntervalSince1970: 1_000)
      $0.serverVoice.checkSupport = { _ in .supported }
      $0.serverVoice.models = { _ in models }
      $0.voiceDelegator.isEnabled = delegator
      $0.voiceWork.recentMessages = { _, _, _ in [] }
      $0.voiceCall.start = { key, config in
        #expect(key.isEmpty)
        configs.withValue { $0.append(config) }
        stream.continuation.yield(.connected)
        return stream.stream
      }
      $0.voiceCall.setAtEar = { _ in }
      $0.voiceCall.end = { stream.continuation.finish() }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.start)
    await store.receive(.callEvent(.connected))
    let state = store.state
    stream.continuation.finish()
    await store.receive(.delegate(.ended))
    return (configs.value, state)
  }

  @Test func aCallStartsOnTheServersDefault() async {
    reset()
    defer { reset() }
    know(ServerVoiceCatalog(models: [a, b], defaultModel: "acme/live-1"))
    let (configs, state) = await startCall()
    #expect(configs.map(\.model) == ["acme/live-1"])
    #expect(configs.first?.brokered?.call == .realtime(.websocket))
    #expect(state.activeRoute == .server(.openAI(.realtime)))
  }

  @Test func aCallStartsOnTheSavedModel() async {
    reset()
    defer { reset() }
    know(ServerVoiceCatalog(models: [a, b, d], defaultModel: "acme/live-1"))
    @Shared(.serverVoiceModelChoice) var choice
    $choice.withLock { $0 = .model("acme/three") }
    let (configs, state) = await startCall()
    #expect(configs.map(\.model) == ["acme/three"])
    #expect(configs.first?.engine == .grok && configs.first?.voice == .eve)
    #expect(state.activeRoute == .server(.xaiRealtime))
    #expect(state.activeVoice == .eve)
  }

  /// Right after launch the list arrives mid-start and moves the call to
  /// the engine the server offers.
  @Test func aColdStartMovesToTheListedEngine() async {
    reset()
    defer { reset() }
    let (configs, state) = await startCall(models: [.live(available: false), c])
    #expect(configs.map(\.model) == ["acme/two"])
    #expect(configs.first?.provider == .geminiLive)
    #expect(state.activeRoute == .server(.geminiLive))
    #expect(state.callPlace == VoiceCallPlace(name: "My Mac", brand: .custom))
  }

  @Test func aLiveModelKeepsTheBuiltInDelegatorWhateverEngineWasSaved() async {
    reset()
    defer { reset() }
    @Shared(.voiceEngine) var engine = .gptLive
    $engine.withLock { $0 = .realtime }
    let (configs, state) = await startCall(models: [a], delegator: true)
    #expect(state.activeRoute == .server(.openAI(.gptLive)))
    #expect(state.usesDelegator)
    guard case let .responses(backend)? = configs.first?.liveDelegation else {
      Issue.record("A brokered live call delegates on the server")
      return
    }
    #expect(backend.model == VoiceDelegator.model)
  }

  @Test func aKnownListWithNothingToRunIsAskedAgain() async {
    reset()
    defer { reset() }
    know([.live(available: false)])
    let (configs, _) = await startCall(models: [b])
    #expect(configs.map(\.model) == ["acme/live-1"])
  }
#endif
}
