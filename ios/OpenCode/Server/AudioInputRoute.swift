import Foundation

/// Which server protocol carries audio input for a model's provider package
/// (`AUDIO_APIS` in `packages/core/src/session/model-request.ts`, as desktop's
/// `AudioRoute` lists it). Chat Completions rejects audio even on models that
/// advertise it, so any other package reads as no route.
nonisolated enum AudioInputRoute: Equatable, Sendable {
  case google
  case responses

  private static let packagePrefixes = ["@opencode/ai/providers/", "@opencode-ai/ai/providers/"]

  private static let googleRoutes: Set<String> = [
    "google", "google/interactions", "google-vertex", "google-vertex/gemini",
    "google-vertex/interactions", "google-vertex-interactions",
  ]

  private static let responsesRoutes: Set<String> = [
    "openai", "openai/responses", "openai-compatible/responses", "openai-compatible-responses",
    "azure", "azure/responses", "google-vertex/responses", "google-vertex-responses",
    "alibaba/responses", "amazon-bedrock/mantle", "amazon-bedrock/mantle/responses",
    "digitalocean/responses", "meta", "meta/responses", "minimax/responses", "moonshot/responses",
    "openrouter/responses", "venice/responses", "vercel-ai-gateway/responses", "xai",
    "zai-coding-plan/responses",
  ]

  init?(package: String?) {
    guard let package, let prefix = Self.packagePrefixes.first(where: { package.hasPrefix($0) }) else { return nil }
    let route = String(package.dropFirst(prefix.count))
    if Self.googleRoutes.contains(route) {
      self = .google
    } else if Self.responsesRoutes.contains(route) {
      self = .responses
    } else {
      return nil
    }
  }

  /// Whether one `capabilities.input` entry names audio: `"audio"` or an `audio/*` MIME type.
  static func isAudioInput(_ input: String) -> Bool {
    input == "audio" || input.hasPrefix("audio/")
  }

  /// Google's route shipped in 2.5.1; Responses landed afterwards (#70188).
  /// 1437 is a verified dev build. Unknown builds fall back to text.
  func isSupported(on version: String) -> Bool {
    let devPrefix = "0.0.0-dev-"
    if version.hasPrefix(devPrefix) {
      return (Int(version.dropFirst(devPrefix.count)) ?? 0) >= 1437
    }
    let parts = version.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3, let major = Int(parts[0]), let minor = Int(parts[1]), let patch = Int(parts[2]) else { return false }
    let minimumPatch = switch self {
    case .google: 1
    case .responses: 2
    }
    return (major, minor, patch) >= (2, 5, minimumPatch)
  }
}
