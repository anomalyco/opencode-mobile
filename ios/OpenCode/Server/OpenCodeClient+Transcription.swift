import Foundation

/// A model from `GET /api/model?types=transcription&types=chat`. Its defaults
/// match the server schema: `status` reads as `"active"` when omitted.
nonisolated private struct TranscriptionModelPayload: Decodable, Sendable {
  struct Capabilities: Decodable, Sendable { var input: [String]? }
  struct Variant: Decodable, Sendable { var id: String }

  var id: String?
  var modelID: String
  var providerID: String
  var canonical: String?
  var name: String
  var type: String?
  var enabled: Bool
  var status: String
  var capabilities: Capabilities?
  var variants: [Variant]?

  private enum CodingKeys: String, CodingKey {
    case id, modelID, providerID, canonical, name, type, enabled, status, capabilities, variants
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(String.self, forKey: .id)
    modelID = try container.decode(String.self, forKey: .modelID)
    providerID = try container.decode(String.self, forKey: .providerID)
    canonical = try container.decodeIfPresent(String.self, forKey: .canonical)
    name = try container.decode(String.self, forKey: .name)
    type = try container.decodeIfPresent(String.self, forKey: .type)
    enabled = try container.decode(Bool.self, forKey: .enabled)
    status = try container.decodeIfPresent(String.self, forKey: .status) ?? "active"
    capabilities = try container.decodeIfPresent(Capabilities.self, forKey: .capabilities)
    variants = try container.decodeIfPresent([Variant].self, forKey: .variants)
  }
}

nonisolated private struct TranscriptionPayload: Decodable, Sendable {
  let text: String
}

nonisolated extension OpenCodeClient {
  static let transcriptionRoute = "/api/experimental/generate/transcription"

  /// The models Settings › Sessions › Remote Dictation offers: enabled
  /// dedicated transcription models and audio-capable chat models, with
  /// dedicated entries preferred when both name the same catalogue key.
  @concurrent
  static func requestTranscriptionModels(
    _ server: OpenCodeServer,
    directory: String?
  ) async throws(OpenCodeClientError) -> [TranscriptionModel] {
    let location = locationQuery(directory)
    let query = location + [
      URLQueryItem(name: "types", value: "transcription"),
      URLQueryItem(name: "types", value: "chat"),
    ]
    let providersTask = Task<[String: String], Never> {
      do {
        let payload: DataPayload<[ProviderInfoPayload]> = try await request(
          path: "/api/provider",
          query: location,
          timeout: locationBootTimeout,
          retry: .once,
          server: server
        )
        var names: [String: String] = [:]
        for provider in payload.data {
          if let displayName = provider.displayName { names[provider.id] = displayName }
        }
        return names
      } catch {
        return [:]
      }
    }
    defer { providersTask.cancel() }
    let payload: DataPayload<[TranscriptionModelPayload]> = try await request(
      path: "/api/model",
      query: query,
      timeout: locationBootTimeout,
      server: server
    )
    let providerNames = await providersTask.value
    var entries: [TranscriptionModel] = []
    for item in payload.data {
      guard item.enabled else { continue }
      let inputs = item.capabilities?.input ?? []
      let isDedicated = item.type == "transcription" && item.status != "deprecated"
      let isChatAudio = item.type != "transcription" && item.status != "deprecated"
        && inputs.contains { $0 == "audio" || $0.hasPrefix("audio/") }
      guard isDedicated || isChatAudio else { continue }
      let model = OpenCodeModel(
        modelID: item.modelID,
        providerID: item.providerID,
        name: item.name,
        inputs: Set(inputs),
        catalogID: item.id.flatMap { $0 == item.modelID ? nil : $0 },
        variants: (item.variants ?? []).map(\.id).filter { $0 != "default" },
        canonicalProviderID: item.canonical,
        providerName: providerNames[item.providerID]
      )
      entries.append(TranscriptionModel(model: model, isDedicated: isDedicated))
    }
    var deduped: [String: TranscriptionModel] = [:]
    var order: [String] = []
    for entry in entries {
      if let existing = deduped[entry.model.id] {
        if entry.isDedicated && !existing.isDedicated { deduped[entry.model.id] = entry }
      } else {
        order.append(entry.model.id)
        deduped[entry.model.id] = entry
      }
    }
    return order.compactMap { deduped[$0] }.sorted { lhs, rhs in
      let leftProvider = lhs.model.providerTitle.lowercased()
      let rightProvider = rhs.model.providerTitle.lowercased()
      if leftProvider != rightProvider { return leftProvider < rightProvider }
      if lhs.isDedicated != rhs.isDedicated { return lhs.isDedicated }
      return lhs.model.name.lowercased() < rhs.model.name.lowercased()
    }
  }

  /// Whether an OpenAPI document lists `POST /api/experimental/generate/transcription`.
  static func parseTranscriptionSupport(_ data: Data) -> TranscriptionSupport {
    let object: Any
    do {
      object = try JSONSerialization.jsonObject(with: data)
    } catch {
      return .unknown
    }
    guard let root = object as? [String: Any] else { return .unknown }
    guard let paths = root["paths"] as? [String: Any] else { return .unknown }
    guard let operations = paths[transcriptionRoute] as? [String: Any],
          let post = operations["post"], !(post is NSNull) else {
      return .unsupported
    }
    return .supported
  }

  /// Probes `GET /openapi.json`. A missing document (404) means an older
  /// server; any other failure leaves support unknown.
  @concurrent
  static func requestTranscriptionSupport(_ server: OpenCodeServer) async -> TranscriptionSupport {
    do {
      let response = try await perform(path: "/openapi.json", timeout: 10, retry: .once, server: server)
      return parseTranscriptionSupport(response.data)
    } catch {
      if !Task.isCancelled, error.statusCode == 404 { return .unsupported }
      return .unknown
    }
  }

  /// Maps a transcription route's HTTP failure to Remote Dictation's copy,
  /// keeping the original error's status, `Retry-After` and attempt data.
  static func mapTranscriptionStatusError(_ error: OpenCodeClientError, body: Data) -> OpenCodeClientError {
    let dictionary = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    let tag = dictionary?["_tag"] as? String
    let rawMessage = (dictionary?["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let serverMessage = (rawMessage?.isEmpty ?? true) ? nil : rawMessage
    if error.statusCode == 404 && tag == nil {
      var mapped = error
      mapped.message = TranscriptionCopy.unsupportedServer
      mapped.statusCode = 404
      mapped.isUnsupported = true
      return mapped
    }
    if error.statusCode == 404 && tag == "ModelNotFoundError" {
      var mapped = error
      mapped.message = TranscriptionCopy.modelNotFound
      mapped.isUnsupported = false
      return mapped
    }
    if error.statusCode == 422 && tag == "UnsupportedModelError" {
      var mapped = error
      mapped.message = TranscriptionCopy.modelUnsupported
      mapped.isUnsupported = false
      return mapped
    }
    if let status = error.statusCode, [400, 502, 503].contains(status), let serverMessage {
      var mapped = error
      mapped.message = serverMessage
      return mapped
    }
    return error
  }

  /// Sends one recording to the server for transcription. Sent once with a
  /// 120 s timeout; the caller owns retrying.
  @concurrent
  static func requestTranscription(
    _ server: OpenCodeServer,
    _ transcription: TranscriptionRequest
  ) async throws(OpenCodeClientError) -> String {
    guard !transcription.audio.isEmpty else {
      throw OpenCodeClientError(message: TranscriptionCopy.emptyAudio, statusCode: 400)
    }
    struct Body: Encodable, Sendable {
      struct Audio: Encodable, Sendable {
        var data: String
        var mime: String
      }
      var model: OpenCodeModelRef
      var audio: Audio
      var language: String?
      var prompt: String?
    }
    let language = transcription.language?.trimmingCharacters(in: .whitespacesAndNewlines)
    let prompt = transcription.prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
    let body = try encodedBody(Body(
      model: transcription.model,
      audio: Body.Audio(data: transcription.audio.base64EncodedString(), mime: transcription.mime),
      language: (language?.isEmpty ?? true) ? nil : language,
      prompt: (prompt?.isEmpty ?? true) ? nil : prompt
    ), describing: "transcription request")
    let payload: DataPayload<TranscriptionPayload> = try await request(
      path: transcriptionRoute,
      method: "POST",
      body: body,
      timeout: 120,
      retry: .once,
      mapStatusError: mapTranscriptionStatusError,
      server: server
    )
    return payload.data.text
  }
}
