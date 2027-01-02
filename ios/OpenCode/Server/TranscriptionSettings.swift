import Foundation
import Sharing

/// Remote Dictation's per-server choices: model, optional language hint and
/// custom prompt. Empty entries are removed from storage.
nonisolated struct TranscriptionSettings: Codable, Hashable, Sendable {
  static let defaultProviderID = "opencode"
  static let defaultModelID = "gemini-helium"

  var model: OpenCodeModelRef? = nil
  var language: String? = nil
  var prompt: String? = nil

  var isEmpty: Bool {
    model == nil
      && (language?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
      && (prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
  }

  /// Whether `model` is the default server transcription model
  /// (`opencode/gemini-helium`).
  static func isRecommendedDefault(_ model: OpenCodeModel) -> Bool {
    model.providerID == defaultProviderID && (model.key == defaultModelID || model.modelID == defaultModelID)
  }
}

extension SharedKey where Self == FileStorageKey<[String: TranscriptionSettings]>.Default {
  /// Each server's Remote Dictation settings, keyed by its persistence ID.
  nonisolated static var transcriptionSettingsByServer: Self {
    Self[.fileStorage(.documentsDirectory.appending(component: "transcription-settings.json")), default: [:]]
  }
}

/// One model Remote Dictation may send audio to: a dedicated transcription
/// model, or an audio-capable chat model.
nonisolated struct TranscriptionModel: Equatable, Identifiable, Sendable {
  var model: OpenCodeModel
  var isDedicated: Bool

  var id: String { model.id }

  /// Dedicated transcription models use their default; chat models start at
  /// their lowest reasoning variant.
  var defaultPickedVariant: String? {
    isDedicated ? nil : ModelVariant.sorted(model.variants).first
  }
}

/// Whether the connected server offers server transcription.
nonisolated enum TranscriptionSupport: Equatable, Hashable, Sendable {
  case unknown
  case supported
  case unsupported
}

/// One recording to transcribe. `description` keeps audio bytes and prompt
/// text out of logs.
nonisolated struct TranscriptionRequest: Equatable, Sendable, CustomStringConvertible {
  var model: OpenCodeModelRef
  var audio: Data
  var mime: String = "audio/wav"
  var language: String? = nil
  var prompt: String? = nil

  var description: String {
    let variant = model.variant.map { "#\($0)" } ?? ""
    return "TranscriptionRequest(model: \(model.providerID)/\(model.id)\(variant), mime: \(mime), audioBytes: \(audio.count), language: \(language ?? "nil"), promptLength: \(prompt?.count ?? 0))"
  }
}

nonisolated enum TranscriptionSource: Equatable, Sendable {
  case local
  case fallback
  case none
}

nonisolated struct ResolvedTranscription: Equatable, Sendable {
  var model: OpenCodeModelRef?
  var source: TranscriptionSource
  var language: String?
  var prompt: String?
}

nonisolated extension [TranscriptionModel] {
  /// The catalogue entry for `ref`: the catalogue key first, else a stored
  /// API model ID.
  func findModel(_ ref: OpenCodeModelRef) -> TranscriptionModel? {
    first { $0.model.matches(ref) }
      ?? first { $0.model.providerID == ref.providerID && $0.model.modelID == ref.id }
  }
}

/// The model Remote Dictation should send to: the saved model, else the
/// default `opencode/gemini-helium` (its lowest variant for chat models).
nonisolated func resolveTranscription(
  _ settings: TranscriptionSettings,
  models: [TranscriptionModel]
) -> ResolvedTranscription {
  let model: OpenCodeModelRef?
  let source: TranscriptionSource
  if let saved = settings.model {
    model = saved
    source = .local
  } else if let fallback = models.first(where: {
    $0.model.providerID == TranscriptionSettings.defaultProviderID
      && ($0.model.key == TranscriptionSettings.defaultModelID || $0.model.modelID == TranscriptionSettings.defaultModelID)
  }) {
    model = fallback.model.ref(variant: fallback.defaultPickedVariant)
    source = .fallback
  } else {
    model = nil
    source = .none
  }
  let language = settings.language?.trimmingCharacters(in: .whitespacesAndNewlines)
  let prompt = settings.prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
  return ResolvedTranscription(
    model: model,
    source: source,
    language: (language?.isEmpty ?? true) ? nil : language,
    prompt: (prompt?.isEmpty ?? true) ? nil : prompt
  )
}

/// Copy shared by the transcription client and Settings.
nonisolated enum TranscriptionCopy {
  static let unsupportedServer = "This server needs a newer OpenCode for remote dictation."
  static let modelNotFound = "The selected transcription model isn’t available. Choose another model in Settings."
  static let modelUnsupported = "This model can’t be used for remote dictation. Choose another model in Settings, or update OpenCode."
  static let emptyAudio = "No speech was recorded."
}
