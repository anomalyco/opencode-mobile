import Foundation
@testable import OpenCode

extension ServerVoiceHost {
  /// A provider configured on a server.
  static func configured(_ id: String) -> Self {
    .custom(ServerVoiceCustomHost(id)!)
  }
}

/// Server voice listings for tests.
extension ServerVoiceModel {
  static func live(
    _ model: String = "acme-live", name: String = "Acme live", provider: ServerVoiceHost = .openAI, available: Bool = true
  ) -> Self {
    Self(model: model, name: name, engine: .openAILive, provider: provider, transports: [.webrtc], available: available)
  }

  static func realtime(
    _ model: String = "acme-realtime", name: String = "Acme realtime", provider: ServerVoiceHost = .openAI,
    transports: Set<ServerVoiceTransport> = [.webrtc, .websocket], available: Bool = true
  ) -> Self {
    Self(model: model, name: name, engine: .openAIRealtime, provider: provider, transports: transports, available: available)
  }

  static func xai(
    _ model: String = "acme-xai", name: String = "Acme xAI", provider: ServerVoiceHost = .xAI, available: Bool = true
  ) -> Self {
    Self(model: model, name: name, engine: .xaiRealtime, provider: provider, transports: [.websocket], available: available)
  }

  static func gemini(
    _ model: String = "acme-gemini", name: String = "Acme gemini", provider: ServerVoiceHost = .google, available: Bool = true
  ) -> Self {
    Self(model: model, name: name, engine: .geminiLive, provider: provider, transports: [.websocket], available: available)
  }
}
