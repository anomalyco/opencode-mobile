import Foundation
import Sharing

/// A transport `GET /api/experimental/voice/models` lists for a model.
nonisolated enum ServerVoiceTransport: String, CaseIterable, Hashable, Sendable {
  case webrtc
  case websocket
}

/// The voice protocol a server's model speaks (`Realtime.engines` on the
/// server). An engine this build doesn't know still decodes, and is never run.
nonisolated enum ServerVoiceEngine: Hashable, Sendable {
  case openAILive
  case openAIRealtime
  case xaiRealtime
  case geminiLive
  case unsupported(String)

  init(wire: String) {
    switch wire {
    case "openai-live": self = .openAILive
    case "openai-realtime": self = .openAIRealtime
    case "xai-realtime": self = .xaiRealtime
    case "gemini-live": self = .geminiLive
    default: self = .unsupported(wire)
    }
  }

  var wire: String {
    switch self {
    case .openAILive: "openai-live"
    case .openAIRealtime: "openai-realtime"
    case .xaiRealtime: "xai-realtime"
    case .geminiLive: "gemini-live"
    case let .unsupported(raw): raw
    }
  }

  /// Who an engine ships with on the server.
  var nativeProvider: ServerVoiceHost? {
    switch self {
    case .openAILive, .openAIRealtime: .openAI
    case .xaiRealtime: .xAI
    case .geminiLive: .google
    case .unsupported: nil
    }
  }

  /// The transports an engine ships with on the server.
  var nativeTransports: Set<ServerVoiceTransport> {
    switch self {
    case .openAILive: [.webrtc]
    case .openAIRealtime: [.webrtc, .websocket]
    case .xaiRealtime, .geminiLive: [.websocket]
    case .unsupported: []
    }
  }
}

/// The ID of a provider configured on a server: trimmed and never blank.
nonisolated struct ServerVoiceCustomHost: Hashable, Sendable {
  let id: String

  init?(_ raw: String) {
    let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty else { return nil }
    self.id = id
  }
}

/// Who runs a server's voice model: one of the providers the server's
/// engines ship with, OpenCode's hosted service, or one configured there.
nonisolated enum ServerVoiceHost: Hashable, Sendable {
  case openAI
  case openCode
  case xAI
  case google
  case custom(ServerVoiceCustomHost)

  /// Nil for a blank ID.
  init?(wire: String) {
    guard let parsed = ServerVoiceCustomHost(wire) else { return nil }
    switch parsed.id {
    case "openai": self = .openAI
    case "opencode": self = .openCode
    case "xai": self = .xAI
    case "google": self = .google
    default: self = .custom(parsed)
    }
  }

  var id: String {
    switch self {
    case .openAI: "openai"
    case .openCode: "opencode"
    case .xAI: "xai"
    case .google: "google"
    case let .custom(host): host.id
    }
  }
}

/// One model `GET /api/experimental/voice/models` lists. `model` is opaque:
/// it's only ever handed back to the server. `available` means the server
/// can start it.
nonisolated struct ServerVoiceModel: Equatable, Sendable, Decodable {
  let model: String
  let name: String
  let engine: ServerVoiceEngine
  let provider: ServerVoiceHost
  let transports: Set<ServerVoiceTransport>
  let available: Bool

  init(
    model: String, name: String, engine: ServerVoiceEngine, provider: ServerVoiceHost,
    transports: Set<ServerVoiceTransport>, available: Bool
  ) {
    self.model = model
    self.name = name
    self.engine = engine
    self.provider = provider
    self.transports = transports
    self.available = available
  }

  private enum CodingKeys: String, CodingKey {
    case model, name, engine, provider, transports, available
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let model = try container.decode(String.self, forKey: .model)
    guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw DecodingError.dataCorruptedError(forKey: .model, in: container, debugDescription: "Empty voice model ID")
    }
    var listedProvider: ServerVoiceHost?
    if let wire = try container.decodeIfPresent(String.self, forKey: .provider) {
      guard let parsed = ServerVoiceHost(wire: wire) else {
        throw DecodingError.dataCorruptedError(forKey: .provider, in: container, debugDescription: "Empty voice provider ID")
      }
      listedProvider = parsed
    }
    let listedTransports = try container.decodeIfPresent([String].self, forKey: .transports)
      .map { Set($0.compactMap { ServerVoiceTransport(rawValue: $0) }) }
    let available = try container.decode(Bool.self, forKey: .available)
    let engine = if let wire = try container.decodeIfPresent(String.self, forKey: .engine) {
      ServerVoiceEngine(wire: wire)
    } else {
      Self.engineBeforeEngines(model: model, provider: listedProvider, transports: listedTransports)
    }
    // A listing that leaves out who runs it, or how, means the engine's own.
    guard let provider = listedProvider ?? engine.nativeProvider else {
      throw DecodingError.dataCorruptedError(forKey: .provider, in: container, debugDescription: "Missing voice provider ID")
    }
    let name = (try container.decodeIfPresent(String.self, forKey: .name) ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    self.init(
      model: model, name: name.isEmpty ? model : name, engine: engine,
      provider: provider, transports: listedTransports ?? engine.nativeTransports, available: available
    )
  }

  /// Servers from before `engine` and `name` (anomalyco/opencode#65491)
  /// listed one fixed model per engine, each with its own provider and
  /// transports. Only a listing without `engine` is read this way, and its
  /// model family counts only when the provider or transports are missing.
  private static func engineBeforeEngines(
    model: String, provider: ServerVoiceHost?, transports: Set<ServerVoiceTransport>?
  ) -> ServerVoiceEngine {
    guard let provider else { return familyBeforeEngines(model) }
    switch provider {
    case .openAI, .openCode:
      guard let transports else { return familyBeforeEngines(model) }
      // Only Realtime spoke over a WebSocket.
      if transports.contains(.websocket) { return .openAIRealtime }
      return transports.contains(.webrtc) ? .openAILive : .unsupported("")
    case .xAI: return .xaiRealtime
    case .google: return .geminiLive
    case .custom: return .unsupported("")
    }
  }

  private static func familyBeforeEngines(_ model: String) -> ServerVoiceEngine {
    if model.hasPrefix("gpt-live") { return .openAILive }
    if model.hasPrefix("gpt-realtime") { return .openAIRealtime }
    if model.hasPrefix("grok-voice") { return .xaiRealtime }
    if model.hasPrefix("gemini-"), model.contains("live") { return .geminiLive }
    return .unsupported("")
  }
}

/// The transports a brokered Realtime call may use: at least one.
nonisolated enum BrokeredRealtimeTransports: Hashable, Sendable {
  case webrtc
  case websocket
  /// WebRTC first, a WebSocket when it can't get through.
  case either

  init?(_ transports: Set<ServerVoiceTransport>) {
    switch (transports.contains(.webrtc), transports.contains(.websocket)) {
    case (true, true): self = .either
    case (true, false): self = .webrtc
    case (false, true): self = .websocket
    case (false, false): return nil
    }
  }
}

/// A server's model this build can call on: available, on an engine the app
/// speaks, over a transport the app speaks that engine on.
nonisolated struct BrokeredVoiceModel: Hashable, Sendable, Identifiable {
  enum Call: Hashable, Sendable {
    /// `openai-live`, over WebRTC.
    case live
    case realtime(BrokeredRealtimeTransports)
    /// `xai-realtime`, over a WebSocket.
    case xaiRealtime
    /// `gemini-live`, over a WebSocket.
    case geminiLive

    init?(_ engine: ServerVoiceEngine, transports: Set<ServerVoiceTransport>) {
      switch engine {
      case .openAILive:
        guard transports.contains(.webrtc) else { return nil }
        self = .live
      case .openAIRealtime:
        guard let allowed = BrokeredRealtimeTransports(transports) else { return nil }
        self = .realtime(allowed)
      case .xaiRealtime:
        guard transports.contains(.websocket) else { return nil }
        self = .xaiRealtime
      case .geminiLive:
        guard transports.contains(.websocket) else { return nil }
        self = .geminiLive
      case .unsupported:
        return nil
      }
    }

    var route: VoiceRoute.Server {
      switch self {
      case .live: .openAI(.gptLive)
      case .realtime: .openAI(.realtime)
      case .xaiRealtime: .xaiRealtime
      case .geminiLive: .geminiLive
      }
    }
  }

  /// What `POST /api/experimental/voice/session` is asked for.
  let id: String
  /// The server's name for it.
  let name: String
  let provider: ServerVoiceHost
  let call: Call

  init?(_ listed: ServerVoiceModel) {
    guard listed.available, let call = Call(listed.engine, transports: listed.transports) else { return nil }
    id = listed.model
    name = listed.name
    provider = listed.provider
    self.call = call
  }

  var route: VoiceRoute.Server { call.route }

  var isHostedByOpenCode: Bool { provider == .openCode }

  /// The model as its upstream knows it, for the one frame the app sends
  /// upstream naming it (Gemini Live's `setup`). The server lists configured
  /// models as `<provider>/<id>` and doesn't return the upstream ID.
  var upstreamID: String {
    let prefix = provider.id + "/"
    guard id.hasPrefix(prefix), id.count > prefix.count else { return id }
    return String(id.dropFirst(prefix.count))
  }
}

/// The voice model the person saved for server-brokered calls.
nonisolated enum ServerVoiceModelChoice: RawRepresentable, Hashable, Sendable {
  /// Nothing saved by this build: a choice an earlier build saved still counts.
  case unset
  /// The server's default.
  case automatic
  case model(String)

  private static let automaticValue = "automatic"
  private static let modelPrefix = "model:"

  init(rawValue: String) {
    if rawValue == Self.automaticValue {
      self = .automatic
    } else if rawValue.hasPrefix(Self.modelPrefix), rawValue.count > Self.modelPrefix.count {
      self = .model(String(rawValue.dropFirst(Self.modelPrefix.count)))
    } else {
      self = .unset
    }
  }

  var rawValue: String {
    switch self {
    case .unset: ""
    case .automatic: Self.automaticValue
    case let .model(id): Self.modelPrefix + id
    }
  }
}

extension SharedKey where Self == AppStorageKey<ServerVoiceModelChoice>.Default {
  /// Settings › Voice › Model, while a server brokers calls.
  nonisolated static var serverVoiceModelChoice: Self {
    Self[.appStorage("server-voice-model"), default: .unset]
  }
}

/// What the person asked a server's catalog for.
nonisolated enum ServerVoicePreference: Equatable, Sendable {
  case none
  case model(String)
  /// Earlier builds saved an engine or provider instead of a model.
  case engine(VoiceRoute.Server)

  init(_ choice: ServerVoiceModelChoice, legacyProvider: ServerVoiceProvider, legacyEngine: VoiceEngine) {
    switch choice {
    case let .model(id): self = .model(id)
    case .automatic: self = .none
    case .unset:
      // GPT-Live on OpenAI was the default, so only the others were chosen.
      if legacyProvider == .geminiLive {
        self = .engine(.geminiLive)
      } else if legacyEngine == .realtime {
        self = .engine(.openAI(.realtime))
      } else {
        self = .none
      }
    }
  }

  /// Whether `model`, as `ServerVoiceCatalog.select` chose it, is what was
  /// asked for rather than the server's default in its place.
  func isMet(by model: BrokeredVoiceModel) -> Bool {
    switch self {
    case .none: false
    case let .model(id): model.id == id
    case let .engine(route): model.route == route
    }
  }
}

/// `GET /api/experimental/voice/models`, parsed once: every model listed,
/// the server's default, and the models this build can run, in server order.
nonisolated struct ServerVoiceCatalog: Equatable, Sendable, ExpressibleByArrayLiteral {
  let models: [ServerVoiceModel]
  let defaultModel: String?
  let runnable: [BrokeredVoiceModel]

  init(models: [ServerVoiceModel], defaultModel: String? = nil) {
    self.models = models
    self.defaultModel = defaultModel
    // The server starts the first model listed under an ID.
    var seen = Set<String>()
    runnable = models.filter { seen.insert($0.model).inserted }.compactMap { BrokeredVoiceModel($0) }
  }

  init(arrayLiteral elements: ServerVoiceModel...) {
    self.init(models: elements)
  }

  var isEmpty: Bool { models.isEmpty }

  /// The server can start a model, but none this build can run.
  var listsOnlyUnsupported: Bool { runnable.isEmpty && models.contains { $0.available } }

  private struct Envelope: Decodable {
    struct Payload: Decodable {
      var models: [Entry]
      var `default`: String?
    }
    /// One listing, nil when it can't be read: the rest still count.
    struct Entry: Decodable {
      let model: ServerVoiceModel?
      init(from decoder: any Decoder) {
        model = try? ServerVoiceModel(from: decoder)
      }
    }
    var data: Payload
  }

  /// Skips listings it can't read. Throws when the body isn't a catalog or
  /// none of its listings can be read, which is no answer, never an empty list.
  static func decode(_ data: Data) throws -> Self {
    let payload = try JSONDecoder().decode(Envelope.self, from: data).data
    let models = payload.models.compactMap(\.model)
    if models.isEmpty, !payload.models.isEmpty {
      throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "No readable voice model"))
    }
    return Self(models: models, defaultModel: payload.default.flatMap { $0.isEmpty ? nil : $0 })
  }

  /// The model a call runs on: the saved one, else the server's default,
  /// else the first listed, each only while it can run.
  func select(_ preference: ServerVoicePreference = .none) -> BrokeredVoiceModel? {
    let fallback = runnable.first { $0.id == defaultModel }
    let saved: BrokeredVoiceModel? = switch preference {
    case .none:
      nil
    case let .model(id):
      runnable.first { $0.id == id }
    case let .engine(route):
      fallback?.route == route ? fallback : runnable.first { $0.route == route }
    }
    return saved ?? fallback ?? runnable.first
  }
}
