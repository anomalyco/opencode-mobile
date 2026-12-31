import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

/// Exact request bodies and failure handling for the live HTTP transport,
/// captured below URLSession.
struct WireRequestTests {

  @Test func voicePromptsRequireBothAnAudioRouteAndServerSupport() throws {
    let payload = #"{"modelID":"m","providerID":"p","name":"Voice","enabled":true,"status":"active","package":"@opencode/ai/providers/openai/responses","capabilities":{"input":["text","audio"]}}"#
    var model = try JSONDecoder().decode(OpenCodeClient.ModelInfoPayload.self, from: Data(payload.utf8))
    #expect(model.model(on: "0.0.0-dev-1437").inputs.contains("audio"))
    #expect(!model.model(on: "2.5.1").inputs.contains("audio"))
    #expect(!model.model(on: nil).inputs.contains("audio"))
    model.package = "@opencode/ai/providers/openai-compatible"
    #expect(!model.model(on: "0.0.0-dev-1437").inputs.contains("audio"))
    model.package = "@opencode/ai/providers/google/interactions"
    #expect(model.model(on: "2.5.1").inputs.contains("audio"))
  }

  @Test func pushDeviceEndpointsMatchTheBuiltInContract() async throws {
    let info = #"{"data":{"settings":{"paused":false},"sessions":{"ses_shared":{"level":"none"}},"devices":[{"id":"other","sessions":{"ses_other":{"level":"none"}}},{"id":"dev-1","sessions":{"ses_1":{"level":"none"},"ses_2":{"level":"all"}}}]}}"#
    let fixture = WireFixture { request in
      switch request.route {
      case "PUT /api/experimental/push/device/dev-1":
        return .json(status: 200, body: #"{"data":{"publicKey":"server-public"}}"#)
      case "DELETE /api/experimental/push/device/dev-1",
           "PUT /api/experimental/push/device/dev-1/session/ses_3",
           "DELETE /api/experimental/push/device/dev-1/session/ses_1":
        return .status(204)
      case "GET /api/experimental/push":
        return .json(status: 200, body: info)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }
    let client = OpenCodeClient.liveValue
    let url = try #require(URL(string: "https://relay.example/v2/notify/sealed"))

    let key = try await client.registerPushDevice(fixture.server, "dev-1", url, 1_800_000_000_000, "phone-public", "iPhone", "attention")
    #expect(key == "server-public")
    #expect(try fixture.requests[0].json() == [
      "callbackURL": url.absoluteString,
      "expiresAt": 1_800_000_000_000 as Int64,
      "publicKey": "phone-public",
      "platform": "ios",
      "name": "iPhone",
      "settings": ["default": "attention"],
    ] as NSDictionary)

    #expect(try await client.offersPush(fixture.server))
    #expect(try await client.mutedPushSessions(fixture.server, "dev-1") == ["ses_1"])
    #expect(try await client.mutedPushSessions(fixture.server, "missing") == nil)

    try await client.setPushSessionMuted(fixture.server, "dev-1", "ses_3", true)
    try await client.setPushSessionMuted(fixture.server, "dev-1", "ses_1", false)
    try await client.removePushDevice(fixture.server, "dev-1")

    let mutePut = try #require(fixture.requests.first { $0.route == "PUT /api/experimental/push/device/dev-1/session/ses_3" })
    #expect(try mutePut.json() == ["level": "none"] as NSDictionary)
    #expect(fixture.requests.last?.route == "DELETE /api/experimental/push/device/dev-1")
  }

  @Test func offersPushTreats404AsUnsupportedAndRethrowsOtherErrors() async throws {
    let missing = WireFixture { _ in .status(404) }
    defer { missing.close() }
    #expect(try await OpenCodeClient.liveValue.offersPush(missing.server) == false)

    let broken = WireFixture { _ in .status(500) }
    defer { broken.close() }
    await #expect(throws: OpenCodeClientError.self) {
      try await OpenCodeClient.liveValue.offersPush(broken.server)
    }
  }

  @Test func restoringACallbackWithoutItsDeviceKeyMintsANewCapability() {
    let relay = URL(string: "https://relay.example")!, now = Date(timeIntervalSince1970: 100)
    let cached = SessionNotifications.Callback(url: relay.appending(path: "v2/notify/test"), expiresAt: now.addingTimeInterval(30 * 86400), token: "device", environment: "development", phonePublicKey: "old")
    #expect(cached.isReusable(token: "device", environment: "development", publicKey: "old", relay: relay, now: now))
    #expect(!cached.isReusable(token: "device", environment: "development", publicKey: "new", relay: relay, now: now))
    #expect(!cached.isReusable(token: "other", environment: "development", publicKey: "old", relay: relay, now: now))
    #expect(!cached.isReusable(token: "device", environment: "production", publicKey: "old", relay: relay, now: now))
    #expect(!cached.isReusable(token: "device", environment: "development", publicKey: "old", relay: relay, now: now.addingTimeInterval(27 * 86400)))
    let keyless = SessionNotifications.Callback(url: relay.appending(path: "v2/notify/test"), expiresAt: now.addingTimeInterval(30 * 86400), token: "device", environment: "development", phonePublicKey: nil)
    #expect(!keyless.isReusable(token: "device", environment: "development", publicKey: "old", relay: relay, now: now))
  }

  @Test func oldOrForeignNotificationCapabilitiesAreNotReused() {
    let relay = URL(string: "https://relay.example")!
    #expect(SessionNotifications.isEncryptedCallback(relay.appending(path: "v2/notify/a_B-3"), relay: relay))
    for address in ["https://relay.example/v1/notify/abc", "http://relay.example/v2/notify/abc",
                    "https://relay.example:444/v2/notify/abc", "https://other.example/v2/notify/abc",
                    "https://user@relay.example/v2/notify/abc", "https://relay.example/v2/notify/a%2Fb",
                    "https://relay.example/v2/notify/abc?extra=1", "https://relay.example/v2/notify/abc#extra"] {
      #expect(!SessionNotifications.isEncryptedCallback(URL(string: address)!, relay: relay))
    }
  }

  @Test func transportPoolsAttachDedicatedResponseCacheAndKeepMediaUncached() {
    let pools = RotatingPools()
    let requestCache = pools.current.request.configuration.urlCache
    #expect(requestCache === RotatingPools.responseCache)
    #expect(pools.current.measuredRequest.configuration.urlCache === RotatingPools.responseCache)
    #expect(requestCache?.memoryCapacity == RotatingPools.responseCacheMemoryCapacity)
    #expect(requestCache?.diskCapacity == RotatingPools.responseCacheDiskCapacity)
    #expect(pools.current.media.configuration.urlCache == nil)
    #expect(pools.current.media.configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
  }

  @Test func phoneSendCarriesNoNotificationCallback() async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "{}") }
    defer { fixture.close() }

    try await OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "hello", [], [], "msg_1", .steer)

    let request = try #require(fixture.requests.first)
    #expect(try request.json() == [
      "id": "msg_1", "text": "hello", "delivery": "steer",
    ] as NSDictionary)
  }

  @Test func aSendToAFolderThatIsGoneSaysSo() async throws {
    let fixture = WireFixture { _ in
      .json(status: 404, body: #"{"_tag":"LocationNotFoundError","location":{"directory":"/work/linked"},"message":"Location not found: /work/linked"}"#)
    }
    defer { fixture.close() }

    await #expect {
      try await OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "hello", [], [], "msg_1", .steer)
    } throws: { error in
      guard let error = error as? OpenCodeClientError else { return false }
      return error.isLocationMissing && error.statusCode == 404 && error.message == OpenCodeClientError.folderGoneMessage
    }
    // A bare 404 (a missing route or message) isn't a missing folder.
    #expect(!OpenCodeClientError.isLocationMissing(status: 404, body: Data()))
    #expect(!OpenCodeClientError.isLocationMissing(status: 404, body: Data(#"{"_tag":"NotFoundError"}"#.utf8)))
    #expect(!OpenCodeClientError.isLocationMissing(status: 400, body: Data(#"{"_tag":"LocationNotFoundError"}"#.utf8)))
  }

  @Test func movingASessionPostsItsNewFolderOnce() async throws {
    let fixture = WireFixture { _ in .status(204) }
    defer { fixture.close() }

    try await OpenCodeClient.liveValue.moveSession(fixture.server, "ses_1", "/work/repo")

    let request = try #require(fixture.requests.first)
    #expect(fixture.requests.count == 1)
    #expect(request.route == "POST /api/session/ses_1/move")
    #expect(try request.json() == ["directory": "/work/repo"] as NSDictionary)
  }


  /// Stop asks the server to resume steering messages, as the web app and
  /// the TUI do, and reads whether a run was going.
  @Test(arguments: [true, false])
  func interruptResumesSteeringAndReadsWhetherARunWasGoing(_ interrupted: Bool) async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: #"{"interrupted":\#(interrupted)}"#) }
    defer { fixture.close() }

    let result = try await OpenCodeClient.liveValue.interrupt(fixture.server, "ses_1")

    #expect(result == interrupted)
    let request = try #require(fixture.requests.first)
    #expect(fixture.requests.count == 1)
    #expect(request.method == "POST")
    #expect(request.path == "/api/session/ses_1/interrupt")
    #expect(request.queryItems == [URLQueryItem(name: "resume", value: "true")])
  }

  @Test func interruptWithoutItsAnswerIsAnError() async {
    let fixture = WireFixture { _ in .json(status: 200, body: "{}") }
    defer { fixture.close() }

    await #expect(throws: OpenCodeClientError.self) {
      _ = try await OpenCodeClient.liveValue.interrupt(fixture.server, "ses_1")
    }
  }

  @Test func sendsWithoutACallbackCarryNoNotificationMetadata() async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "{}") }
    defer { fixture.close() }

    _ = try await OpenCodeClient.liveValue.sendDeliveredPrompt(fixture.server, "ses_1", "steer", .steer)

    let body = try #require(fixture.requests.first).json()
    #expect(body["metadata"] == nil)
  }

  @Test(arguments: [OpenCodeDelivery.steer, .queue])
  func composerPromptPostsFilesAndExplicitDelivery(_ delivery: OpenCodeDelivery) async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "{}") }
    defer { fixture.close() }
    let image = OpenCodeOutgoingAttachment(data: Data([1, 2]), mime: "image/png")

    try await OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "hello", [image], [], "msg_1", delivery)

    let request = try #require(fixture.requests.first)
    #expect(fixture.requests.count == 1)
    #expect(request.method == "POST")
    #expect(request.path == "/api/session/ses_1/prompt")
    #expect(try request.json() == [
      "id": "msg_1", "text": "hello", "files": [["uri": image.dataURL]], "delivery": delivery.rawValue,
    ] as NSDictionary)
  }

  @Test func generateSendsFilesAndSkillsOnceAndKeepsAgentNamesInText() async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: #"{"data":{"text":"A typo.","cost":0.001}}"#) }
    defer { fixture.close() }
    let image = OpenCodeOutgoingAttachment(data: Data([1]), mime: "image/png", name: "shot.png")
    let mentions = OpenCodeAutocompleteMentions(agents: [.init(name: "explore")], skills: [.init(id: "review")])
    let prompt = OpenCodeGeneration(text: "@review What did @explore miss?", attachments: [image], mentions: mentions)

    #expect(try await OpenCodeClient.liveValue.generate(fixture.server, "ses_1", prompt) == "A typo.")

    let request = try #require(fixture.requests.first)
    #expect(request.route == "POST /api/session/ses_1/generate")
    #expect(try request.json() == [
      "prompt": "@review What did @explore miss?",
      "files": [["uri": image.dataURL, "name": "shot.png"]],
      "skills": [["id": "review"]],
    ] as NSDictionary)
  }

  @Test func aFailedGenerateIsNotSentAgain() async {
    let fixture = WireFixture { _ in .json(status: 503, body: "{}") }
    defer { fixture.close() }
    await #expect(throws: OpenCodeClientError.self) {
      try await OpenCodeClient.liveValue.generate(fixture.server, "ses_1", OpenCodeGeneration(text: "Why?"))
    }
    #expect(fixture.requests.count == 1)
  }

  @Test func voicePromptPostsDeliveryWithGeneratedID() async throws {
    let fixture = WireFixture { _ in .json(status: 200, body: "{}") }
    defer { fixture.close() }

    let messageID = try await OpenCodeClient.liveValue.sendDeliveredPrompt(fixture.server, "ses_1", "steer", .steer)

    let request = try #require(fixture.requests.first)
    #expect(messageID.hasPrefix("msg_"))
    #expect(request.path == "/api/session/ses_1/prompt")
    #expect(try request.json() == ["id": messageID, "text": "steer", "delivery": "steer"] as NSDictionary)
  }

  @Test func runningShellsReadOnlyTheSessionLocation() async throws {
    let fixture = WireFixture { _ in
      .json(status: 200, body: #"{"location":{"directory":"/a b"},"data":[{"id":"sh_1","status":"running","command":"bun dev","cwd":"/a b","shell":"/bin/zsh","file":"/tmp/o","metadata":{"sessionID":"ses_1"},"time":{"started":1}},{"id":"sh_2","status":"exited","command":"ls","cwd":"/a b","shell":"/bin/zsh","file":"/tmp/p","metadata":{},"time":{"started":1}}]}"#)
    }
    defer { fixture.close() }

    let shells = try await OpenCodeClient.liveValue.runningShells(fixture.server, "/a b")

    #expect(shells == [OpenCodeShell(
      id: "sh_1", command: "bun dev", sessionID: "ses_1", isListed: true, startedAt: Date(timeIntervalSince1970: 0.001)
    )])
    let request = try #require(fixture.requests.first)
    #expect(request.method == "GET")
    #expect(request.path == "/api/shell")
    #expect(request.queryItems == [URLQueryItem(name: "location[directory]", value: "/a b")])
  }

  @Test func shellDetailOutputAndStopUseTheShellRoutes() async throws {
    let fixture = WireFixture { request in
      switch (request.method, request.path) {
      case ("GET", "/api/shell/sh_1"):
        .json(status: 200, body: #"{"location":{"directory":"/a b"},"data":{"id":"sh_1","status":"exited","command":"bun test","cwd":"/a b","shell":"/bin/zsh","file":"/tmp/o","exit":1,"metadata":{"sessionID":"ses_1"},"time":{"started":1000,"completed":4000}}}"#)
      case ("GET", "/api/shell/sh_1/output"):
        .json(status: 200, body: #"{"location":{"directory":"/a b"},"data":{"output":"FAIL\n","cursor":105,"size":105,"truncated":false}}"#)
      default:
        .json(status: 204, body: "")
      }
    }
    defer { fixture.close() }

    let shell = try await OpenCodeClient.liveValue.shell(fixture.server, "/a b", "sh_1")
    #expect(shell.status == .exited)
    #expect(shell.exitCode == 1)
    #expect(shell.startedAt == Date(timeIntervalSince1970: 1))
    #expect(shell.completedAt == Date(timeIntervalSince1970: 4))
    let page = try await OpenCodeClient.liveValue.shellOutput(fixture.server, "/a b", "sh_1", 100, 65_536)
    #expect(page == OpenCodeShellOutputPage(output: "FAIL\n", cursor: 105, size: 105))
    try await OpenCodeClient.liveValue.stopShell(fixture.server, "/a b", "sh_1")
    try await OpenCodeClient.liveValue.moveToBackground(fixture.server, "ses_1")

    let requests = fixture.requests
    #expect(requests.map(\.route) == [
      "GET /api/shell/sh_1", "GET /api/shell/sh_1/output", "DELETE /api/shell/sh_1", "POST /api/session/ses_1/background",
    ])
    #expect(requests[1].queryItems == [
      URLQueryItem(name: "location[directory]", value: "/a b"),
      URLQueryItem(name: "cursor", value: "100"),
      URLQueryItem(name: "limit", value: "65536"),
    ])
    #expect(requests[2].queryItems == [URLQueryItem(name: "location[directory]", value: "/a b")])
  }

  @Test func serverEndpointReplacesPathQueryAndFragment() {
    let server = OpenCodeServer(url: "  https://host.example:4096/base?token=x#part \n", username: "u", password: "p")
    #expect(server.endpoint(path: "/api/event")?.absoluteString == "https://host.example:4096/api/event")
    #expect(server.endpoint(path: "/api/model", query: [URLQueryItem(name: "directory", value: "/a b")])?.absoluteString
      == "https://host.example:4096/api/model?directory=/a%20b")
    #expect(server.basicAuthorization == "Basic " + Data("u:p".utf8).base64EncodedString())
    #expect(OpenCodeServer(url: "https://host.example", username: "u", password: "").basicAuthorization == nil)
    for url in ["ftp://example.invalid", "https://", "not a url"] {
      #expect(OpenCodeServer(url: url, username: "", password: "").endpoint(path: "/api/event") == nil)
    }
  }

  @Test func imageRequestReadsProjectFilesThroughTheServer() {
    let server = OpenCodeServer(url: "https://host.example:4096", username: "u", password: "p")
    let file = server.imageRequest(for: "/work/proj/shots/a b/ü 100%.png", in: "/work/proj")
    #expect(file?.url?.absoluteString
      == "https://host.example:4096/api/fs/read/shots/a%20b/%C3%BC%20100%25.png?location%5Bdirectory%5D=/work/proj")
    #expect(file?.value(forHTTPHeaderField: "Authorization") == server.basicAuthorization)
    #expect(server.imageRequest(for: "file:///work/proj/a%20b.png", in: "/work/proj")?.url?.path == "/api/fs/read/a b.png")
    #expect(server.imageRequest(for: "sandbox:docs/x.png", in: "/work/proj")?.url?.path == "/api/fs/read/docs/x.png")
    #expect(server.imageRequest(for: "/elsewhere/x.png", in: "/work/proj") == nil)
    #expect(server.imageRequest(for: "x.png", in: nil) == nil)

    let remote = server.imageRequest(for: "https://cdn.example/x.png", in: nil)
    #expect(remote?.url?.absoluteString == "https://cdn.example/x.png")
    #expect(remote?.value(forHTTPHeaderField: "Authorization") == nil)
  }

  @Test func assistantReplyStopsAtNextUserMessageSoSteersDoNotDuplicateFinalAnswer() async throws {
    let voice1 = VoiceHandoff.format(instruction: "First voice request", transcriptDelta: [])
    let voice2 = VoiceHandoff.format(instruction: "Second voice request", transcriptDelta: [])
    let voice3 = VoiceHandoff.format(instruction: "Third voice request", transcriptDelta: [])
    struct Message: Encodable {
      struct Part: Encodable {
        var type: String
        var text: String?
      }
      var id: String
      var type: String
      var time = ["created": 1]
      var content: [Part]
    }
    struct Payload: Encodable { var data: [Message] }
    let payload = Payload(data: [
      Message(id: "msg_a4", type: "assistant", content: [.init(type: "text", text: "Final answer after typed steer.")]),
      Message(id: "msg_typed", type: "user", content: [.init(type: "text", text: "Typed composer steer mid-run")]),
      Message(id: "msg_a3", type: "assistant", content: [.init(type: "text", text: nil)]),
      Message(id: "msg_3", type: "user", content: [.init(type: "text", text: voice3)]),
      Message(id: "msg_a2", type: "assistant", content: [.init(type: "text", text: "Interim answer for second request.")]),
      Message(id: "msg_2", type: "user", content: [.init(type: "text", text: voice2)]),
      Message(id: "msg_a1", type: "assistant", content: [.init(type: "text", text: nil)]),
      Message(id: "msg_1", type: "user", content: [.init(type: "text", text: voice1)]),
    ])
    let body = String(data: try JSONEncoder().encode(payload), encoding: .utf8)!
    let fixture = WireFixture { _ in .json(status: 200, body: body) }
    defer { fixture.close() }

    let first = try await OpenCodeClient.liveValue.assistantReply(fixture.server, "ses_1", "msg_1")
    let second = try await OpenCodeClient.liveValue.assistantReply(fixture.server, "ses_1", "msg_2")
    let third = try await OpenCodeClient.liveValue.assistantReply(fixture.server, "ses_1", "msg_3")

    #expect(first == nil, "msg_1 had no text before the next voice delegation msg_2; must not steal msg_2's reply")
    #expect(second == "Interim answer for second request.")
    #expect(third == "Final answer after typed steer.", "A typed composer steer mid-run must still return the final assistant reply for msg_3")
  }

  @Test func waitForIdleRewaitsWhenWaitTimesOutWhileSessionRemainsActive() async throws {
    let waitAttempts = LockIsolated(0)
    let fixture = WireFixture { request in
      switch (request.method, request.path) {
      case ("POST", "/api/experimental/session/ses_1/wait"):
        let attempt = waitAttempts.withValue { $0 += 1; return $0 }
        return attempt < 3 ? .json(status: 500, body: "{}") : .json(status: 204, body: "")
      case ("GET", "/api/session/active"):
        return .json(status: 200, body: #"{"data":{"ses_1":{"type":"busy"}}}"#)
      default:
        return .json(status: 404, body: "{}")
      }
    }
    defer { fixture.close() }

    try await withDependencies {
      $0.continuousClock = ImmediateClock()
    } operation: {
      try await OpenCodeClient.liveValue.waitForIdle(fixture.server, "ses_1")
    }
    #expect(waitAttempts.value == 3)
  }

  @Test func waitForIdleDoesNotRetryClientErrorsAndBoundsFastActiveRetries() async throws {
    let fourXXAttempts = LockIsolated(0)
    let activeChecks = LockIsolated(0)
    let nonRetryable = WireFixture { request in
      switch (request.method, request.path) {
      case ("POST", "/api/experimental/session/ses_1/wait"):
        fourXXAttempts.withValue { $0 += 1 }
        return .json(status: 404, body: "{}")
      case ("GET", "/api/session/active"):
        activeChecks.withValue { $0 += 1 }
        return .json(status: 200, body: #"{"data":{"ses_1":{"type":"busy"}}}"#)
      default:
        return .json(status: 404, body: "{}")
      }
    }
    defer { nonRetryable.close() }

    await #expect(throws: OpenCodeClientError.self) {
      try await OpenCodeClient.liveValue.waitForIdle(nonRetryable.server, "ses_1")
    }
    #expect(fourXXAttempts.value == 1, "4xx (other than 408/429) must not retry")
    #expect(activeChecks.value == 0)

    let fastFailAttempts = LockIsolated(0)
    let wedgedActiveChecks = LockIsolated(0)
    let wedged = WireFixture { request in
      switch (request.method, request.path) {
      case ("POST", "/api/experimental/session/ses_1/wait"):
        fastFailAttempts.withValue { $0 += 1 }
        return .json(status: 500, body: "{}")
      case ("GET", "/api/session/active"):
        wedgedActiveChecks.withValue { $0 += 1 }
        return .json(status: 200, body: #"{"data":{"ses_1":{"type":"busy"}}}"#)
      default:
        return .json(status: 404, body: "{}")
      }
    }
    defer { wedged.close() }

    await #expect(throws: OpenCodeClientError.self) {
      try await withDependencies {
        $0.continuousClock = ImmediateClock()
      } operation: {
        try await OpenCodeClient.liveValue.waitForIdle(wedged.server, "ses_1")
      }
    }
    #expect(fastFailAttempts.value == 12, "Fast-failing /wait with active=true must terminate at the pass bound")
    #expect(wedgedActiveChecks.value == 11)
  }

  @Test func waitForIdleReturnsImmediatelyWhenWaitFailsAndSessionIsNoLongerActive() async throws {
    #expect(OpenCodeClient.waitPollTimeout == 25)
    let waitAttempts = LockIsolated(0)
    let activeChecks = LockIsolated(0)
    let fixture = WireFixture { request in
      switch (request.method, request.path) {
      case ("POST", "/api/experimental/session/ses_1/wait"):
        waitAttempts.withValue { $0 += 1 }
        return .json(status: 502, body: "{}")
      case ("GET", "/api/session/active"):
        activeChecks.withValue { $0 += 1 }
        return .json(status: 200, body: #"{"data":{}}"#)
      case ("GET", "/api/session/ses_1/message"):
        return .json(status: 200, body: #"""
        {"data":[
          {"id":"msg_a1","type":"assistant","time":{"created":2},"content":[{"type":"text","text":"Finished during the network blip."}]},
          {"id":"msg_1","type":"user","time":{"created":1},"content":[{"type":"text","text":"Run the tests"}]}
        ]}
        """#)
      default:
        return .json(status: 404, body: "{}")
      }
    }
    defer { fixture.close() }

    try await withDependencies {
      $0.continuousClock = ImmediateClock()
    } operation: {
      try await OpenCodeClient.liveValue.waitForIdle(fixture.server, "ses_1")
      let reply = try await OpenCodeClient.liveValue.assistantReply(fixture.server, "ses_1", "msg_1")
      #expect(reply == "Finished during the network blip.")
    }
    #expect(waitAttempts.value == 1)
    #expect(activeChecks.value == 1)
  }

  @Test func modelCatalogUsesServerProviderNames() async throws {
    let model = #"{"modelID":"gemini-4-neon","providerID":"opencode","name":"Gemini 4 Neon","enabled":true,"status":"active"}"#
    for (name, expected) in [("Anomaly / OpenCode", "Anomaly / OpenCode"), ("OpenCode Zen", "OpenCode Zen"), ("opencode", "opencode")] {
      let fixture = WireFixture { request in
        switch request.route {
        case "GET /api/model": .json(status: 200, body: #"{"data":["# + model + "]}")
        case "GET /api/model/default": .json(status: 200, body: #"{"data":"# + model + "}")
        case "GET /api/provider": .json(status: 200, body: #"{"data":[{"id":"google","name":"Google"},{"id":"opencode","name":"\#(name)"}]}"#)
        default: .status(404)
        }
      }
      defer { fixture.close() }
      let catalog = try await OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/app")
      #expect(catalog.models.map(\.providerTitle) == [expected])
      #expect(catalog.defaultModel?.providerTitle == expected)
      #expect(catalog.models.first?.id == "opencode/gemini-4-neon")
    }
  }

  @Test func modelCatalogUsesLocationBootTimeout() async throws {
    let fixture = WireFixture { request in
      switch (request.method, request.path) {
      case ("GET", "/api/model"):
        return .json(status: 200, body: #"""
        {"data":[{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active"}]}
        """#)
      case ("GET", "/api/model/default"):
        return .json(status: 200, body: #"""
        {"data":{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active"}}
        """#)
      case ("GET", "/api/config"):
        return .json(status: 200, body: "[]")
      default:
        return .json(status: 404, body: "{}")
      }
    }
    defer { fixture.close() }

    let catalog = try await OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/cold-boot")
    #expect(catalog.models.map(\.modelID) == ["gpt-5.4"])
    #expect(catalog.defaultModel?.modelID == "gpt-5.4")
    #expect(catalog.configuredModel == nil, "No config sets `model`: the default is the server's fallback")
    #expect(fixture.requests.map(\.route).sorted() == ["GET /api/config", "GET /api/model", "GET /api/model/default", "GET /api/provider"])
    #expect(fixture.requests.allSatisfy { $0.queryValue("location[directory]") == "/work/cold-boot" })
    #expect(fixture.requests.allSatisfy { $0.timeoutInterval == OpenCodeClient.locationBootTimeout })
  }

  /// A cold catalog costs one round trip: the default is asked for while the
  /// list is still loading, and failing it leaves the list.
  @Test func modelCatalogReadsTheListAndDefaultTogether() async throws {
    let fixture = WireFixture { request in
      // Held open: the list never finishes, so only a concurrent read asks for the default.
      request.route == "GET /api/model" ? .open(status: 200, body: "") : .json(status: 200, body: "{}")
    }
    defer { fixture.close() }
    let held = Task { try await OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/held") }
    defer { held.cancel() }
    for _ in 0..<500 where fixture.requests.count < 4 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(Set(fixture.requests.map(\.route)) == ["GET /api/config", "GET /api/model", "GET /api/model/default", "GET /api/provider"])

    let failing = WireFixture { request in
      request.route == "GET /api/model"
        ? .json(status: 200, body: #"{"data":[{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active"}]}"#)
        : .status(404)
    }
    defer { failing.close() }
    let catalog = try await OpenCodeClient.liveValue.modelCatalog(failing.server, "/work/no-default")
    #expect(catalog.models.map(\.modelID) == ["gpt-5.4"])
    #expect(catalog.models.first?.providerTitle == "openai")
    #expect(catalog.defaultModel == nil)
    #expect(catalog.configuredModel == nil)
  }

  /// The highest-priority document naming `model` is the configured one, in
  /// either spelling; an unread config names none (the server's default is
  /// its newest model unless a config sets one).
  @Test func modelCatalogReadsTheConfiguredModel() async throws {
    let model = #"{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active"}"#
    func catalog(config: WireFixture.Reply) async throws -> OpenCodeModelCatalog {
      let fixture = WireFixture { request in
        switch request.route {
        case "GET /api/model": .json(status: 200, body: #"{"data":["# + model + "]}")
        case "GET /api/model/default": .json(status: 200, body: #"{"data":"# + model + "}")
        case "GET /api/config": config
        default: .status(404)
        }
      }
      defer { fixture.close() }
      return try await OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/configured")
    }

    let explicit = try await catalog(config: .json(status: 200, body: #"""
    [{"type":"document","info":{"model":"openai/gpt-4.1"}},
     {"type":"directory","path":"/home/kit/.opencode"},
     {"type":"document","path":"/home/kit/.config/opencode/opencode.json","info":{"model":{"providerID":"anthropic","model":"claude-opus-5-5","variant":"max"}}},
     {"type":"document","info":{}}]
    """#))
    #expect(explicit.configuredModel == OpenCodeModelRef(id: "claude-opus-5-5", providerID: "anthropic", variant: "max"))

    let short = try await catalog(config: .json(status: 200, body: #"[{"type":"document","info":{"model":"openai/gpt-5.4#high"}}]"#))
    #expect(short.configuredModel == OpenCodeModelRef(id: "gpt-5.4", providerID: "openai", variant: "high"))

    let unread = try await catalog(config: .status(404))
    #expect(unread.configuredModel == nil)
    #expect(unread.defaultModel?.modelID == "gpt-5.4")
  }

  @Test(arguments: [
    "not json",
    "[]",
    #"{"data":"ses_1"}"#,
    #"{"id":"ses_1","metadata":{"keep":true}}"#,
    #"{"data":{"id":"ses_1","metadata":"keep"}}"#,
    #"{"data":{"id":"ses_1","metadata":["keep"]}}"#,
  ])
  func clearLegacyAlwaysNotifyRefusesToOverwriteUnreadableMetadata(_ body: String) async {
    let fixture = WireFixture { request in
      request.method == "PATCH" ? .status(204) : .json(status: 200, body: body)
    }
    defer { fixture.close() }

    await #expect(throws: OpenCodeClientError.self) {
      try await OpenCodeClient.liveValue.clearLegacyAlwaysNotify(fixture.server, "ses_1", ["https://relay.example/v2/notify/ours"])
    }
    #expect(fixture.requests.map(\.route) == ["GET /api/session/ses_1"])
  }

  @Test func clearLegacyAlwaysNotifyOnlyRemovesMatchingCallbackAndKeepsOtherMetadata() async throws {
    let current = #"{"data":{"id":"ses_1","metadata":{"keep":true,"notification":{"always":true,"callbackURL":"https://relay.example/v2/notify/ours"}}}}"#
    let fixture = WireFixture { request in
      request.method == "PATCH" ? .status(204) : .json(status: 200, body: current)
    }
    defer { fixture.close() }
    let client = OpenCodeClient.liveValue

    // Another phone's callback is left untouched.
    try await client.clearLegacyAlwaysNotify(fixture.server, "ses_1", ["https://relay.example/v2/notify/other"])
    #expect(fixture.requests.map(\.route) == ["GET /api/session/ses_1"])

    try await client.clearLegacyAlwaysNotify(fixture.server, "ses_1", ["https://relay.example/v2/notify/ours"])
    let patch = try #require(fixture.requests.last)
    #expect(patch.route == "PATCH /api/session/ses_1")
    #expect(try patch.json() == ["metadata": ["keep": true]] as NSDictionary)
  }

  private static func catalogEntry(_ id: String, status: String, enabled: Bool = true) -> String {
    #"{"id":"\#(id)","modelID":"\#(id)","providerID":"example","name":"Model \#(id)","enabled":\#(enabled),"status":"\#(status)"}"#
  }

  /// `status` is maturity, not an enable switch: enabled alpha and beta
  /// models are listed, while disabled and deprecated ones are not.
  @Test func modelCatalogOffersEnabledModelsUnlessDeprecated() async throws {
    let entries = [
      Self.catalogEntry("stable", status: "active"),
      Self.catalogEntry("preview", status: "beta"),
      Self.catalogEntry("early", status: "alpha"),
      Self.catalogEntry("retired", status: "deprecated"),
      Self.catalogEntry("off-stable", status: "active", enabled: false),
      Self.catalogEntry("off-preview", status: "beta", enabled: false),
      Self.catalogEntry("off-early", status: "alpha", enabled: false),
    ].joined(separator: ",")
    let fixture = WireFixture { request in
      request.route == "GET /api/model" ? .json(status: 200, body: #"{"data":["# + entries + "]}") : .status(404)
    }
    defer { fixture.close() }

    let catalog = try await OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/status")
    #expect(catalog.models.map(\.modelID) == ["stable", "preview", "early"])
  }

  /// A beta model the config sets is listed and wins over a recent pick.
  @Test func modelCatalogKeepsAConfiguredBetaDefault() async throws {
    let stable = Self.catalogEntry("stable", status: "active")
    let preview = Self.catalogEntry("preview", status: "beta")
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/model": .json(status: 200, body: #"{"data":["# + stable + "," + preview + "]}")
      case "GET /api/model/default": .json(status: 200, body: #"{"data":"# + preview + "}")
      case "GET /api/config": .json(status: 200, body: #"[{"type":"document","info":{"model":"example/preview"}}]"#)
      default: .status(404)
      }
    }
    defer { fixture.close() }

    let catalog = try await OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/beta-default")
    let expected = OpenCodeModelRef(id: "preview", providerID: "example")
    #expect(catalog.defaultModel?.ref == expected)
    #expect(catalog.models.model(for: expected) != nil)
    #expect(catalog.newSessionModel(levels: [:], recents: ["example/stable"]) == expected)
  }

  @Test func forkWaitsForLongHistories() async throws {
    let info = #"{"id":"ses_fork","projectID":"prj","time":{"created":1,"updated":2},"location":{"directory":"/work/app"}}"#
    let fixture = WireFixture { _ in .json(status: 200, body: #"{"data":\#(info)}"#) }
    defer { fixture.close() }

    let forked = try await OpenCodeClient.liveValue.forkSession(fixture.server, "ses_1")

    #expect(forked.id == "ses_fork")
    let requests = fixture.requests
    try #require(requests.count == 1)
    #expect(requests[0].route == "POST /api/session/ses_1/fork")
    #expect(try requests[0].json() == [:] as NSDictionary)
    #expect(requests[0].timeoutInterval == 600)
  }

  @Test func revertRequestsWaitThirtySeconds() async throws {
    let fixture = WireFixture { _ in .status(204) }
    defer { fixture.close() }

    try await OpenCodeClient.liveValue.stageRevert(fixture.server, "ses_1", "msg_7")
    try await OpenCodeClient.liveValue.clearRevert(fixture.server, "ses_1")

    let requests = fixture.requests
    #expect(requests.map(\.route) == ["POST /api/session/ses_1/revert/stage", "DELETE /api/session/ses_1/revert"])
    #expect(requests.map(\.timeoutInterval) == [30, 30] as [TimeInterval])
  }
}
