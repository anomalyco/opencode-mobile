import ComposableArchitecture
import SwiftUI

/// Settings › Voice › Voice Provider: which provider calls use. Automatic by default (the connected server, this
/// iPhone's key, then another saved server that's ready), or one picked.
extension VoiceSettingsFeature.State {
  /// The server calls start from: Home's, else the last one used.
  var connectedServer: OpenCodeServer? { server ?? savedServer }

  var hasOpenAIKey: Bool { !(openAIAPIKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  var readiness: VoiceReadiness {
    VoiceReadiness(
      answers: voiceModelsByServer, support: serverVoiceSupportByServer, hasPhoneKey: hasOpenAIKey, engine: voiceEngine,
      modelChoice: serverVoiceModelChoice
    )
  }
  var broker: VoiceBroker {
    VoiceBroker(
      choice: voiceServer, provider: serverVoiceProvider, connected: connectedServer,
      saved: savedServers + [savedServer].compactMap { $0 }, readiness: readiness
    )
  }

  /// Every saved server but the connected one, each once, the last used first.
  var otherSavedServers: [OpenCodeServer] {
    var seen = Set([connectedServer?.persistenceID].compactMap { $0 })
    return (savedServers + [savedServer].compactMap { $0 }).filter { seen.insert($0.persistenceID).inserted }
  }

  /// The Voice Provider row and its page.
  var providerCatalog: VoiceProviderCatalog {
    VoiceProviderCatalog(
      choice: voiceServer, provider: serverVoiceProvider,
      connected: connectedServer, others: otherSavedServers, readiness: readiness
    )
  }

  /// The listed model calls run on; nil on this iPhone or before the server lists one.
  var brokeredModel: BrokeredVoiceModel? {
    route.isServer ? broker.model : nil
  }

  /// The broker's listed models the Model menu offers. While Grok runs on
  /// this iPhone's key, they're the way back to the server.
  var brokeredModels: [BrokeredVoiceModel] {
    let broker = broker
    guard let server = broker.server, broker.model != nil else { return [] }
    return readiness.models(of: server)
  }

  private var serverModelPreference: ServerVoicePreference {
    ServerVoicePreference(serverVoiceModelChoice, legacyProvider: serverVoiceProvider, legacyEngine: voiceEngine)
  }

  /// What the Model menu checks: the saved model while it runs, else the
  /// server's default. Nil while this iPhone's key takes calls.
  var serverModelSelection: ServerVoiceModelChoice? {
    guard let model = brokeredModel else { return nil }
    return serverModelPreference.isMet(by: model) ? .model(model.id) : .automatic
  }

  /// A chosen model is saved instead of the server's default, also while
  /// it can't run here: clearing it keeps it from coming back later.
  var holdsServerModel: Bool {
    brokeredModel != nil && serverModelPreference != .none
  }

  /// The engine whose voices calls offer.
  var callVoiceEngine: VoiceEngine {
    brokeredModel.flatMap { VoiceRoute.server($0.route).engine } ?? voiceEngine
  }

  /// Where calls' credentials live. A broker that lists the call's model as
  /// OpenCode's starts it through its OpenCode Console connection.
  var keySource: VoiceKeySource {
    guard let model = brokeredModel else { return route.keySource }
    switch model.provider {
    case .openCode: return .openCode
    case .custom: return .serverModel(name: model.name)
    case .openAI, .xAI, .google: return route.keySource
    }
  }
}

extension VoiceSettingsFeature {
  /// Saves the listed model calls run on, or goes back to the server's
  /// default. Either way calls stay on the server they were held on.
  func chooseServerModel(_ choice: ServerVoiceModelChoice, _ state: inout State) {
    if state.serverVoiceModelChoice != choice {
      state.$serverVoiceModelChoice.withLock { $0 = choice }
    }
    // A Gemini choice from an earlier build held calls on the connected server.
    if state.serverVoiceProvider != .openAI {
      if state.voiceServer == .automatic, let connected = state.connectedServer {
        state.$voiceServer.withLock { $0 = VoiceServerChoice(connected) }
      }
      state.$serverVoiceProvider.withLock { $0 = .openAI }
    }
    if state.voiceEngine == .grok {
      state.$voiceEngine.withLock { $0 = .gptLive }
      state.revealsKey = false
    }
    state.isCheckingKey = false
    state.keyVerificationError = nil
    state.previewError = nil
  }

  /// Asks saved servers which voice models they hold keys for, so Voice
  /// Provider can say which are ready and Automatic can move on to them. A
  /// server that doesn't answer reads as offline; one without the list (a
  /// 404) as needing an update. Settings › Voice asks the connected server;
  /// the others only when Voice Provider's page, which lists them, opens: a
  /// saved server may be asleep, and asking one that won't answer is traffic
  /// into a dead route.
  func checkVoiceServers(_ servers: [OpenCodeServer]) -> Effect<Action> {
    .merge(servers.map { server in
      let epoch = VoiceModelsCache.epoch(of: server.persistenceID)
      return .run { [serverVoice] send in
        let models = await serverVoice.models(server)
        await send(.voiceModelsLoaded(serverID: server.persistenceID, asked: epoch, models.map { .listed($0) } ?? .noAnswer))
      }
      .cancellable(id: CancelID.voiceModels(serverID: server.persistenceID), cancelInFlight: true)
    })
  }
}
