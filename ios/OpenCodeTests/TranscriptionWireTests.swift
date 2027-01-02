import Foundation
import Sharing
import Testing
@testable import OpenCode

/// Remote Dictation's wire contract: model listing, OpenAPI probe, request
/// shape, status/tag error mapping, resolution and storage.
@MainActor
struct TranscriptionWireTests {
  private func transcribeError(
    _ fixture: WireFixture,
    _ request: TranscriptionRequest
  ) async -> OpenCodeClientError? {
    do {
      _ = try await OpenCodeClient.liveValue.transcribe(fixture.server, request)
      return nil
    } catch {
      return error
    }
  }

  private let sampleRequest = TranscriptionRequest(
    model: OpenCodeModelRef(id: "whisper-1", providerID: "openai"),
    audio: Data([1, 2, 3, 4])
  )

  @Test func transcriptionPostsBase64AudioOnceAndDecodesText() async throws {
    let fixture = WireFixture { _ in
      .json(status: 200, body: #"{"data":{"text":"hello"}}"#)
    }
    defer { fixture.close() }
    let text = try await OpenCodeClient.liveValue.transcribe(fixture.server, sampleRequest)
    #expect(text == "hello")
    #expect(fixture.requests.count == 1)
    let request = try #require(fixture.requests.first)
    #expect(request.route == "POST /api/experimental/generate/transcription")
    #expect(request.queryItems.isEmpty)
    #expect(request.timeoutInterval == 120)
    let body = try request.json()
    let model = try #require(body["model"] as? NSDictionary)
    #expect(model == ["id": "whisper-1", "providerID": "openai"] as NSDictionary)
    #expect(model["variant"] == nil)
    #expect(body["language"] == nil)
    #expect(body["prompt"] == nil)
    let audio = try #require(body["audio"] as? NSDictionary)
    #expect(audio == ["data": "AQIDBA==", "mime": "audio/wav"] as NSDictionary)

    let withOptions = TranscriptionRequest(
      model: OpenCodeModelRef(id: "whisper-1", providerID: "openai", variant: "low"),
      audio: Data([9]),
      language: " en ",
      prompt: " terms "
    )
    _ = try await OpenCodeClient.liveValue.transcribe(fixture.server, withOptions)
    #expect(fixture.requests.count == 2)
    let second = try #require(fixture.requests.last)
    let secondBody = try second.json()
    let secondModel = try #require(secondBody["model"] as? NSDictionary)
    #expect(secondModel == ["id": "whisper-1", "providerID": "openai", "variant": "low"] as NSDictionary)
    #expect((secondBody["language"] as? String) == "en")
    #expect((secondBody["prompt"] as? String) == "terms")
  }

  @Test func transcriptionErrorsMapByStatusAndTagWithoutRetrying() async throws {
    let request = TranscriptionRequest(model: OpenCodeModelRef(id: "m", providerID: "p"), audio: Data([1]))

    do {
      let fixture = WireFixture { _ in .json(status: 404, body: "<html>not found</html>") }
      defer { fixture.close() }
      let error = try #require(await transcribeError(fixture, request))
      #expect(error.statusCode == 404)
      #expect(error.isUnsupported)
      #expect(error.message == TranscriptionCopy.unsupportedServer)
      #expect(fixture.requests.count == 1)
    }
    do {
      let body = #"{"_tag":"ModelNotFoundError","providerID":"p","modelID":"m","message":"Model is not enabled"}"#
      let fixture = WireFixture { _ in .json(status: 404, body: body) }
      defer { fixture.close() }
      let error = try #require(await transcribeError(fixture, request))
      #expect(error.statusCode == 404)
      #expect(!error.isUnsupported)
      #expect(error.message == TranscriptionCopy.modelNotFound)
      #expect(fixture.requests.count == 1)
    }
    do {
      let body = #"{"_tag":"UnsupportedModelError","providerID":"p","modelID":"m","capability":"transcription","message":"Chat model lacks audio input"}"#
      let fixture = WireFixture { _ in .json(status: 422, body: body) }
      defer { fixture.close() }
      let error = try #require(await transcribeError(fixture, request))
      #expect(error.statusCode == 422)
      #expect(!error.isUnsupported)
      #expect(error.message == TranscriptionCopy.modelUnsupported)
      #expect(fixture.requests.count == 1)
    }
    do {
      let body = #"{"_tag":"ProviderRequestError","providerID":"p","reason":"overloaded","message":"Provider overloaded"}"#
      let fixture = WireFixture { _ in .json(status: 502, body: body, headers: ["Retry-After": "7"]) }
      defer { fixture.close() }
      let error = try #require(await transcribeError(fixture, request))
      #expect(error.statusCode == 502)
      #expect(error.retryAfter == 7)
      #expect(error.message == "Provider overloaded")
      #expect(fixture.requests.count == 1)
    }
    do {
      let fixture = WireFixture { _ in .json(status: 200, body: #"{"data":{"text":"unused"}}"#) }
      defer { fixture.close() }
      let empty = TranscriptionRequest(model: OpenCodeModelRef(id: "m", providerID: "p"), audio: Data())
      let error = try #require(await transcribeError(fixture, empty))
      #expect(error.statusCode == 400)
      #expect(error.message == TranscriptionCopy.emptyAudio)
      #expect(fixture.requests.isEmpty)
    }
  }

  @Test func transcriptionModelsReadsTypesAndDeduplicates() async throws {
    let modelBody = #"""
    {"data":[
      {"id":"beta-asr","modelID":"beta-asr","providerID":"provA","name":"Beta ASR","type":"transcription","enabled":true,"status":"beta","capabilities":{"input":["audio"]}},
      {"id":"whisper-x","modelID":"whisper-x-api","providerID":"provA","name":"Whisper X","type":"transcription","enabled":true,"status":"active","package":"@opencode/ai/providers/openai","capabilities":{"input":["audio"]}},
      {"id":"dual-model","modelID":"dual-model","providerID":"provA","name":"Dual Model","type":"chat","enabled":true,"status":"active","capabilities":{"input":["text","audio"]},"variants":[{"id":"high"}]},
      {"id":"dual-model","modelID":"dual-model","providerID":"provA","name":"Dual Model","type":"transcription","enabled":true,"status":"active","capabilities":{"input":["audio"]}},
      {"modelID":"legacy-asr","providerID":"provA","name":"Legacy ASR","type":"transcription","enabled":true},
      {"id":"old-asr","modelID":"old-asr","providerID":"provA","name":"Old ASR","type":"transcription","enabled":true,"status":"deprecated"},
      {"id":"off-asr","modelID":"off-asr","providerID":"provA","name":"Off ASR","type":"transcription","enabled":false,"status":"active"},
      {"id":"text-chat","modelID":"text-chat","providerID":"provA","name":"Text Chat","type":"chat","enabled":true,"status":"active","capabilities":{"input":["text"]}},
      {"id":"old-chat-audio","modelID":"old-chat-audio","providerID":"provB","name":"Old Audio Chat","type":"chat","enabled":true,"status":"deprecated","capabilities":{"input":["audio"]}},
      {"id":"chat-audio","modelID":"chat-audio","providerID":"provB","name":"Audio Chat","type":"chat","enabled":true,"status":"alpha","capabilities":{"input":["text","audio/webm"]},"variants":[{"id":"high"},{"id":"default"},{"id":"low"}]}
    ]}
    """#
    let providerBody = #"{"data":[{"id":"provA","name":"Alpha Provider"},{"id":"provB","name":"Beta Provider"}]}"#
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/model": return .json(status: 200, body: modelBody)
      case "GET /api/provider": return .json(status: 200, body: providerBody)
      default: return .status(404)
      }
    }
    defer { fixture.close() }
    let models = try await OpenCodeClient.liveValue.transcriptionModels(fixture.server, nil)
    let modelRequest = try #require(fixture.requests.first { $0.path == "/api/model" })
    #expect(modelRequest.queryItems.filter { $0.name == "types" }.compactMap(\.value) == ["transcription", "chat"])
    #expect(modelRequest.queryValue("location[directory]") == nil)
    #expect(models.map(\.id) == ["provA/beta-asr", "provA/dual-model", "provA/legacy-asr", "provA/whisper-x", "provB/chat-audio"])
    let dual = try #require(models.first { $0.model.modelID == "dual-model" })
    #expect(dual.isDedicated)
    let whisper = try #require(models.first { $0.model.modelID == "whisper-x-api" })
    #expect(whisper.model.key == "whisper-x")
    #expect(whisper.model.id == "provA/whisper-x")
    #expect(whisper.model.inputs.contains("audio"))
    #expect(whisper.model.providerTitle == "Alpha Provider")
    #expect(TranscriptionSettings.isRecommendedDefault(heliumModel()))
    let chatAudio = try #require(models.first { $0.model.modelID == "chat-audio" })
    #expect(!chatAudio.isDedicated)
    #expect(chatAudio.model.variants == ["high", "low"])
    #expect(chatAudio.defaultPickedVariant == "low")
    #expect(chatAudio.model.providerTitle == "Beta Provider")
    // A missing status reads as active, and a failed provider read keeps the models.
    let fallbackBody = #"{"data":[{"modelID":"legacy","providerID":"provA","name":"Legacy","type":"transcription","enabled":true}]}"#
    let failingProvider = WireFixture { request in
      switch request.route {
      case "GET /api/model": return .json(status: 200, body: fallbackBody)
      case "GET /api/provider": return .status(500)
      default: return .status(404)
      }
    }
    defer { failingProvider.close() }
    let fallbackModels = try await OpenCodeClient.liveValue.transcriptionModels(failingProvider.server, nil)
    #expect(fallbackModels.map(\.id) == ["provA/legacy"])
    #expect(fallbackModels.first?.isDedicated == true)
    #expect(fallbackModels.first?.model.providerTitle == "provA")
  }

  private func heliumModel() -> OpenCodeModel {
    OpenCodeModel(
      modelID: "gemini-helium-api",
      providerID: "opencode",
      name: "Gemini Helium",
      catalogID: "gemini-helium",
      variants: ["high", "low"]
    )
  }

  @Test func transcriptionResolutionAndStorage() {
    let helium = TranscriptionModel(model: heliumModel(), isDedicated: false)
    let models = [helium]
    #expect(models.findModel(OpenCodeModelRef(id: "gemini-helium-api", providerID: "opencode")) == helium)
    #expect(models.findModel(OpenCodeModelRef(id: "gemini-helium", providerID: "opencode")) == helium)

    let local = resolveTranscription(
      TranscriptionSettings(
        model: OpenCodeModelRef(id: "loc", providerID: "p", variant: "high"),
        language: " fr ",
        prompt: " local "
      ),
      models: models
    )
    #expect(local.source == .local)
    #expect(local.model == OpenCodeModelRef(id: "loc", providerID: "p", variant: "high"))
    #expect(local.language == "fr")
    #expect(local.prompt == "local")

    let fallback = resolveTranscription(TranscriptionSettings(language: "  "), models: models)
    #expect(fallback.source == .fallback)
    #expect(fallback.model == OpenCodeModelRef(id: "gemini-helium", providerID: "opencode", variant: "low"))
    #expect(fallback.language == nil)
    #expect(fallback.prompt == nil)

    let none = resolveTranscription(TranscriptionSettings(), models: [])
    #expect(none.source == .none)
    #expect(none.model == nil)
    #expect(TranscriptionSettings(language: " ").isEmpty)
    #expect(TranscriptionSettings.isRecommendedDefault(helium.model))
    #expect(transcriptionModelDisplayName(OpenCodeModelRef(id: "gemini-helium", providerID: "opencode", variant: "low"), models: models) == "Gemini Helium · Low")
    #expect(transcriptionModelDisplayName(OpenCodeModelRef(id: "missing", providerID: "p"), models: models) == "missing")

    let saved = TranscriptionSettings(
      model: OpenCodeModelRef(id: "m", providerID: "p", variant: "low"),
      language: "en",
      prompt: "vocab"
    )
    #expect(!saved.isEmpty)
    @Shared(.transcriptionSettingsByServer) var store: [String: TranscriptionSettings]
    $store.withLock { $0 = [:] }
    defer { $store.withLock { $0 = [:] } }
    $store.withLock { $0["server-1"] = saved }
    #expect(store["server-1"] == saved)

    let reqA = TranscriptionRequest(
      model: OpenCodeModelRef(id: "m", providerID: "p", variant: "low"),
      audio: Data([1, 2]),
      prompt: "secret terms"
    )
    let reqB = TranscriptionRequest(
      model: OpenCodeModelRef(id: "m", providerID: "p", variant: "low"),
      audio: Data([1, 2]),
      prompt: "secret terms"
    )
    #expect(reqA == reqB)
    #expect(reqA.description == "TranscriptionRequest(model: p/m#low, mime: audio/wav, audioBytes: 2, language: nil, promptLength: 12)")
    #expect(!reqA.description.contains("secret terms"))
  }

  @Test func transcriptionSupportProbesOpenAPIRoute() async throws {
    #expect(OpenCodeClient.parseTranscriptionSupport(Data(#"{"paths":{"/api/experimental/generate/transcription":{"post":{}}}}"#.utf8)) == .supported)
    #expect(OpenCodeClient.parseTranscriptionSupport(Data(#"{"paths":{}}"#.utf8)) == .unsupported)
    #expect(OpenCodeClient.parseTranscriptionSupport(Data(#"{"paths":{"/api/experimental/generate/transcription":{"post":null}}}"#.utf8)) == .unsupported)
    #expect(OpenCodeClient.parseTranscriptionSupport(Data("not-json".utf8)) == .unknown)
    #expect(OpenCodeClient.parseTranscriptionSupport(Data("{}".utf8)) == .unknown)
    #expect(OpenCodeClient.parseTranscriptionSupport(Data(#"{"paths":[]}"#.utf8)) == .unknown)

    do {
      let fixture = WireFixture { _ in
        .json(status: 200, body: #"{"paths":{"/api/experimental/generate/transcription":{"post":{}}}}"#)
      }
      defer { fixture.close() }
      let support = await OpenCodeClient.liveValue.transcriptionSupport(fixture.server)
      #expect(support == .supported)
      let request = try #require(fixture.requests.first)
      #expect(request.route == "GET /openapi.json")
      #expect(request.timeoutInterval == 10)
      #expect(fixture.requests.count == 1)
    }
    do {
      let fixture = WireFixture { _ in .json(status: 200, body: #"{"paths":{}}"#) }
      defer { fixture.close() }
      let support = await OpenCodeClient.liveValue.transcriptionSupport(fixture.server)
      #expect(support == .unsupported)
    }
    do {
      let fixture = WireFixture { _ in .status(404) }
      defer { fixture.close() }
      let support = await OpenCodeClient.liveValue.transcriptionSupport(fixture.server)
      #expect(support == .unsupported)
    }
    do {
      let fixture = WireFixture { _ in .status(500) }
      defer { fixture.close() }
      let support = await OpenCodeClient.liveValue.transcriptionSupport(fixture.server)
      #expect(support == .unknown)
    }
    do {
      let fixture = WireFixture { _ in .status(401) }
      defer { fixture.close() }
      let support = await OpenCodeClient.liveValue.transcriptionSupport(fixture.server)
      #expect(support == .unknown)
    }
  }
}
