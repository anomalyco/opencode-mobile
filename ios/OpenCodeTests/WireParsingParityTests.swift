import Foundation
import Testing
@testable import OpenCode

/// Wire values parsed once at the boundary: audio routes, provider names,
/// timestamps, and mentioned attachments.
struct WireParsingParityTests {
  private func decode<Value: Decodable>(_ type: Value.Type, _ json: String) throws -> Value {
    try JSONDecoder().decode(type, from: Data(json.utf8))
  }

  private func model(package: String, input: String = "audio") throws -> OpenCodeClient.ModelInfoPayload {
    try decode(OpenCodeClient.ModelInfoPayload.self, #"""
    {"modelID":"demo","providerID":"acme","name":"Demo","enabled":true,"status":"active",
     "package":"\#(package)","capabilities":{"input":["text","\#(input)"]}}
    """#)
  }

  private func session(_ time: String) throws -> OpenCodeSession {
    let payload = try decode(OpenCodeClient.SessionsPayload.self, #"""
    {"data":[{"id":"ses_1","projectID":"p","location":{"directory":"/work"},"time":{\#(time)}}]}
    """#)
    let first = try #require(payload.data.first)
    return OpenCodeClient.session(from: first)
  }

  // MARK: Audio input

  @Test(arguments: ["@opencode/ai/providers/", "@opencode-ai/ai/providers/"])
  func everyDesktopAudioRouteAcceptsAudio(prefix: String) throws {
    let google = [
      "google", "google/interactions", "google-vertex", "google-vertex/gemini",
      "google-vertex/interactions", "google-vertex-interactions",
    ]
    let responses = [
      "openai", "openai/responses", "openai-compatible/responses", "openai-compatible-responses",
      "azure", "azure/responses", "google-vertex/responses", "google-vertex-responses",
      "alibaba/responses", "amazon-bedrock/mantle", "amazon-bedrock/mantle/responses",
      "digitalocean/responses", "meta", "meta/responses", "minimax/responses", "moonshot/responses",
      "openrouter/responses", "venice/responses", "vercel-ai-gateway/responses", "xai",
      "zai-coding-plan/responses",
    ]
    for route in google {
      let payload = try model(package: prefix + route)
      #expect(payload.acceptsAudio(on: "2.5.1"), "\(route)")
      #expect(!payload.acceptsAudio(on: "2.5.0"), "\(route)")
    }
    for route in responses {
      let payload = try model(package: prefix + route)
      #expect(payload.acceptsAudio(on: "2.5.2"), "\(route)")
      #expect(!payload.acceptsAudio(on: "2.5.1"), "\(route)")
    }
  }

  @Test(arguments: [
    "@opencode/ai/providers/openai/chat", "@opencode-ai/ai/providers/openrouter",
    "@acme/ai/providers/openai", "openai", "",
  ])
  func otherPackagesHaveNoAudioRoute(package: String) throws {
    #expect(AudioInputRoute(package: package) == nil)
    let payload = try model(package: package)
    #expect(payload.model(on: "9.0.0").inputs == ["text"])
  }

  @Test func audioMimeTypesCountAsAudioInput() throws {
    let payload = try model(package: "@opencode/ai/providers/xai", input: "audio/mpeg")
    #expect(payload.advertisesAudio)
    #expect(payload.model(on: "2.5.2").inputs == ["text", "audio"])
    #expect(payload.model(on: "2.5.1").inputs == ["text"])
    #expect(payload.model(on: nil).inputs == ["text"])
    let other = try model(package: "@opencode/ai/providers/xai", input: "audiobook")
    #expect(!other.advertisesAudio)
  }

  // MARK: Provider names

  @Test func providerTitlesComeFromTheServerOrAreTheRawID() throws {
    let payload = try model(package: "")
    let named = OpenCodeClient.ProviderInfoPayload(id: "acme", name: "  Acme Labs ")
    #expect(named.displayName == "Acme Labs")
    #expect(payload.model(on: nil, providerNames: ["acme": "Acme Labs"]).providerTitle == "Acme Labs")
    #expect(OpenCodeClient.ProviderInfoPayload(id: "opencode", name: "OpenCode Zen").displayName == "OpenCode Zen")
    #expect(OpenCodeClient.ProviderInfoPayload(id: "acme", name: " ").displayName == nil)
    #expect(OpenCodeClient.ProviderInfoPayload(id: "acme", name: nil).displayName == nil)
    for id in ["acme-labs", "openai", "opencode-go"] {
      #expect(OpenCodeModel(modelID: "demo", providerID: id, name: "Demo").providerTitle == id)
      #expect(ModelPickerSection(kind: .provider(id), models: []).title == id)
    }
  }

  @Test(arguments: [
    ("opencode", "OpenCode"), ("opencode-go", "OpenCode Go"), ("openai", "OpenAI"),
    ("openrouter", "OpenRouter"), ("github-copilot", "GitHub Copilot"), ("xai", "xAI"),
    ("deepseek", "DeepSeek"), ("console-openai", "OpenAI"), ("acme-labs", "Acme Labs"),
  ])
  func vendorTitlesKeepTheirCasing(id: String, title: String) {
    #expect(ModelProviderGroup.canonicalVendorTitle(for: id) == title)
  }

  // MARK: Timestamps

  @Test func epochMillisAcceptsOnlyFiniteInRangeValues() {
    #expect(EpochMillis(0)?.value == 0)
    #expect(EpochMillis(1_800_000_000_123.9)?.value == 1_800_000_000_123)
    #expect(EpochMillis(Double(EpochMillis.maximum))?.value == EpochMillis.maximum)
    #expect(EpochMillis(1_500)?.date == Date(timeIntervalSince1970: 1.5))
    for raw in [Double.nan, .infinity, -.infinity, 1e20, -1e20, -1, -0.5, Double(EpochMillis.maximum) + 0.5, Double(EpochMillis.maximum) + 1] {
      #expect(EpochMillis(raw) == nil, "\(raw)")
    }
  }

  @Test(arguments: ["1e20", "1e400", "-5", "10000000000000000000", "300000000000000", #""soon""#, "null"])
  func offSchemaSessionTimesAreDropped(value: String) throws {
    let decoded = try session(#""updated":2000,"idle":\#(value),"viewed":\#(value),"archived":\#(value),"busy":\#(value)"#)
    #expect(decoded.updatedAt == Date(timeIntervalSince1970: 2))
    #expect(decoded.idleMilliseconds == nil)
    #expect(decoded.viewedMilliseconds == nil)
    #expect(decoded.archivedMilliseconds == nil)
    #expect(decoded.busyMilliseconds == nil)
  }

  @Test func validSessionTimesSurviveABadNeighbour() throws {
    let decoded = try session(#""updated":2000,"idle":1e20,"viewed":1500,"archived":1800.5,"busy":1200"#)
    #expect(decoded.idleMilliseconds == nil)
    #expect(decoded.viewedMilliseconds == 1_500)
    #expect(decoded.archivedMilliseconds == 1_800)
    #expect(decoded.busyMilliseconds == 1_200)
  }

  @Test(arguments: [#""updated":-5"#, #""updated":1e20"#, #""updated":"soon""#, #""updated":null"#, #""created":1000"#])
  func offSchemaUpdatedTimeKeepsTheSessionList(updated: String) throws {
    let payload = try decode(OpenCodeClient.SessionsPayload.self, #"""
    {"data":[{"id":"ses_1","projectID":"p","location":{"directory":"/work"},"time":{\#(updated)}},
             {"id":"ses_2","projectID":"p","location":{"directory":"/work"},"time":{"updated":2000}}]}
    """#)
    #expect(payload.data.map { OpenCodeClient.session(from: $0).updatedAt.timeIntervalSince1970 } == [0, 2])
    let dated = try session(#"\#(updated),"idle":3000,"busy":1000"#)
    #expect(dated.updatedAt == Date(timeIntervalSince1970: 3))
  }

  @Test func offSchemaViewedEventIsDropped() throws {
    func event(_ idle: String) throws -> OpenCodeServerEvent? {
      let frame = #"{"type":"session.viewed","data":{"sessionID":"ses_1","idle":\#(idle)}}"#
      return try OpenCodeClient.decodeStreamFrame(Data(frame.utf8), decoder: JSONDecoder())
    }
    #expect(try event("1e20") == nil)
    #expect(try event("1500") == .sessionViewChanged(sessionID: "ses_1", idle: 1_500))
  }

  @Test func offSchemaWorkAndMessageTimesAreDropped() throws {
    let shell = try decode(OpenCodeClient.ShellInfo.self, #"{"id":"sh_1","status":"running","command":"ls","time":{"started":1e20,"completed":3000}}"#)
      .shell(isListed: true)
    #expect(shell.startedAt == nil)
    #expect(shell.completedAt == Date(timeIntervalSince1970: 3))
    let job = try decode(OpenCodeClient.JobInfo.self, #"{"id":"job_1","kind":"shell","sessionID":"ses_1","status":"running","time":{"started":1e20}}"#)
    #expect(job.job.startedAt == nil)

    let items = try OpenCodeClient.decodeTranscript(Data(#"""
    {"data":[{"id":"msg_a","type":"assistant",
      "content":[{"type":"tool","id":"t1","name":"read","state":{"status":"completed"},"time":{"created":1000,"ran":1e20,"completed":-1}}],
      "retry":{"attempt":2,"at":1e20,"error":{"type":"provider.timeout","message":"Slow"}}}]}
    """#.utf8))
    #expect(items.count == 1)
    guard case let .tool(_, call)? = items.first else {
      Issue.record("Expected the tool call")
      return
    }
    #expect(call.startedAt == Date(timeIntervalSince1970: 1))
    #expect(call.completedAt == nil)
  }

  // MARK: Mentioned attachments

  private func files(_ file: String) throws -> [OpenCodeTranscriptFile] {
    let items = try OpenCodeClient.decodeTranscript(Data(#"""
    {"data":[{"id":"msg_1","type":"user","text":"See @f","files":[\#(file)]}]}
    """#.utf8))
    return items.flatMap { item -> [OpenCodeTranscriptFile] in
      if case let .userFiles(_, files) = item { return files }
      return []
    }
  }

  private let mention = #""mention":{"start":4,"end":6,"text":"@f"}"#

  @Test(arguments: ["application/pdf", "audio/mpeg"])
  func mentionedInlineMediaStaysAttached(mime: String) throws {
    let plain = try files(#"{"data":"aGk=","mime":"\#(mime)","source":{"type":"inline"},"name":"f"}"#)
    let mentioned = try files(#"{"data":"aGk=","mime":"\#(mime)","source":{"type":"inline"},"name":"f",\#(mention)}"#)
    #expect(plain.count == 1)
    #expect(mentioned == plain)

    let hash = String(repeating: "a", count: 64)
    let stored = try files(#"{"uri":"media:\#(hash)","mime":"\#(mime)","name":"f",\#(mention)}"#)
    #expect(stored.map(\.mediaHash) == [hash])

    let onDisk = try files(#"{"data":"","mime":"\#(mime)","source":{"type":"uri","uri":"file:///work/f"},"name":"f",\#(mention)}"#)
    #expect(onDisk.isEmpty)
  }

  @Test(arguments: ["text/plain", "video/mp4"])
  func otherMentionedFilesStayHidden(mime: String) throws {
    #expect(try files(#"{"data":"aGk=","mime":"\#(mime)","source":{"type":"inline"},"name":"f",\#(mention)}"#).isEmpty)
  }
}
