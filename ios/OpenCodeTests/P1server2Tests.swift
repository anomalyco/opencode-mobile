import ComposableArchitecture
import Foundation
import Testing
@testable import OpenCode

nonisolated private struct CachedServerInfo: Decodable, Sendable {
  var hostname: String?
}

struct P1server2Tests {
  // MARK: C124

  @Test(arguments: ["/api/permission/request", "/api/form"])
  func familyPendingRequestsFailsImmediatelyWhenSiblingStalls(failingPath: String) async {
    let fixture = WireFixture { request in
      request.path == failingPath ? .status(500) : .silent
    }
    defer { fixture.close() }

    let started = ContinuousClock.now
    let error = await #expect(throws: OpenCodeClientError.self) {
      try await OpenCodeClient.requestFamilyPendingRequests(
        fixture.server, sessionIDs: ["ses_1"], directory: "/work/stall"
      )
    }
    #expect(error?.statusCode == 500)
    #expect(ContinuousClock.now - started < .seconds(5))
  }

  @Test func familyPendingRequestsStampsGlobalFormWhenBothSucceed() async throws {
    let fixture = WireFixture { request in
      switch request.path {
      case "/api/permission/request":
        .json(status: 200, body: #"{"data":[{"id":"per_1","sessionID":"ses_1","action":"shell","resources":["ls"]}]}"#)
      case "/api/form":
        .json(status: 200, body: #"{"location":{"directory":"/work/resolved"},"data":[{"id":"frm_1","sessionID":"global","title":"Sign in","fields":[]}]}"#)
      default:
        .status(404)
      }
    }
    defer { fixture.close() }

    let pending = try await OpenCodeClient.requestFamilyPendingRequests(
      fixture.server, sessionIDs: ["ses_1"], directory: "/work/req"
    )
    #expect(pending.permissions.map(\.id) == ["per_1"])
    #expect(pending.forms.map(\.id) == ["frm_1"])
    #expect(pending.forms.first?.locationDirectory == "/work/resolved")
  }

  // MARK: C125

  @Test func homeAttentionIgnoresDuplicateRootSessionIDs() async throws {
    let fixture = WireFixture { request in
      if request.path == "/api/permission/request" {
        return .json(status: 200, body: #"{"data":[{"id":"per_1","sessionID":"ses_dup","action":"shell","resources":["ls"]}]}"#)
      }
      return .json(status: 200, body: #"{"data":[]}"#)
    }
    defer { fixture.close() }

    let duplicate = OpenCodeSession(
      id: "ses_dup", title: "dup", projectID: "p", directory: "/work",
      updatedAt: Date(timeIntervalSince1970: 10),
      idleMilliseconds: 1_000, viewedMilliseconds: 1_000
    )
    let attention = try await OpenCodeClient.requestHomeAttention(
      fixture.server, roots: [duplicate, duplicate], directories: ["/work"]
    )
    #expect(attention == ["ses_dup"])
    #expect(fixture.requests.allSatisfy { !$0.path.hasPrefix("/api/session/") })
  }

  // MARK: C117

  @Test(arguments: ["/api/config", "/api/model/default"])
  func modelCatalogReturnsAfterGraceDeadlineWhenOptionalReadStalls(stalledPath: String) async throws {
    let model = #"{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active"}"#
    let fixture = WireFixture { request in
      if request.path == stalledPath { return .silent }
      switch request.route {
      case "GET /api/model":
        return .json(status: 200, body: #"{"data":["# + model + "]}")
      case "GET /api/model/default":
        return .json(status: 200, body: #"{"data":"# + model + "}")
      case "GET /api/config":
        return .json(status: 200, body: #"[{"type":"document","info":{"model":"openai/gpt-5.4#high"}}]"#)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }

    let started = ContinuousClock.now
    let catalog = try await OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/partial")
    let elapsed = ContinuousClock.now - started
    #expect(catalog.models.map(\.modelID) == ["gpt-5.4"])
    if stalledPath == "/api/config" {
      #expect(catalog.defaultModel?.modelID == "gpt-5.4")
      #expect(catalog.configuredModel == nil)
    } else {
      #expect(catalog.defaultModel == nil)
      #expect(catalog.configuredModel == OpenCodeModelRef(id: "gpt-5.4", providerID: "openai", variant: "high"))
    }
    #expect(elapsed < .seconds(10))
    #expect(Set(fixture.requests.map(\.route)) == ["GET /api/config", "GET /api/model", "GET /api/model/default", "GET /api/provider"])
    #expect(fixture.requests.allSatisfy { $0.timeoutInterval == OpenCodeClient.locationBootTimeout })
  }

  @Test(.timeLimit(.minutes(1)))
  func modelCatalogVersionProbeSharesGraceDeadlineAndUsesCache() async throws {
    let model = #"{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active","package":"@opencode/ai/providers/openai/responses","capabilities":{"input":["text","audio"]}}"#
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/model":
        return .json(status: 200, body: #"{"data":["# + model + "]}")
      case "GET /api/model/default":
        return .json(status: 200, body: #"{"data":"# + model + "}")
      case "GET /api/info", "GET /api/config":
        return .silent
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }

    let started = ContinuousClock.now
    let catalog = try await OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/audio-grace")
    let elapsed = ContinuousClock.now - started
    let firstModel = try #require(catalog.models.first)
    #expect(firstModel.modelID == "gpt-5.4")
    #expect(!firstModel.inputs.contains("audio"))
    #expect(catalog.defaultModel?.modelID == "gpt-5.4")
    #expect(catalog.configuredModel == nil)
    // Shared 2 s grace covers both /api/info and /api/config instead of stacking 3 s + 2 s.
    #expect(elapsed < .seconds(4))
    #expect(fixture.requests.filter { $0.route == "GET /api/info" }.count == 1)
    let storedVersion = await OpenCodeReadCache.shared.serverVersion(fixture.server.persistenceID)
    #expect(storedVersion == nil)

    let cached = WireFixture { request in
      switch request.route {
      case "GET /api/model":
        return .json(status: 200, body: #"{"data":["# + model + "]}")
      case "GET /api/model/default":
        return .json(status: 200, body: #"{"data":"# + model + "}")
      case "GET /api/config":
        return .json(status: 200, body: "[]")
      default:
        return .status(404)
      }
    }
    defer { cached.close() }
    await OpenCodeReadCache.shared.storeServerVersion("2.5.2", for: cached.server.persistenceID)
    let cachedCatalog = try await OpenCodeClient.liveValue.modelCatalog(cached.server, "/work/audio-cached")
    let cachedModel = try #require(cachedCatalog.models.first)
    #expect(cachedModel.inputs.contains("audio"))
    #expect(cached.requests.allSatisfy { $0.path != "/api/info" })
  }

  @Test(.timeLimit(.minutes(1)))
  func modelCatalogCancellationWhileConfigPendingDoesNotPopulateCache() async throws {
    let model = #"{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active"}"#
    let stallConfig = LockIsolated(true)
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /api/model":
        return .json(status: 200, body: #"{"data":["# + model + "]}")
      case "GET /api/model/default":
        return .json(status: 200, body: #"{"data":"# + model + "}")
      case "GET /api/config":
        if stallConfig.value { return .silent }
        return .json(status: 200, body: #"[{"type":"document","info":{"model":"openai/gpt-5.4#high"}}]"#)
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }

    let directory = "/work/cancel-pending-config"
    let first = Task {
      try await OpenCodeClient.liveValue.modelCatalog(fixture.server, directory)
    }
    let expectedRoutes: Set<String> = ["GET /api/config", "GET /api/model", "GET /api/model/default", "GET /api/provider"]
    for _ in 0..<500 where Set(fixture.requests.map(\.route)) != expectedRoutes {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(Set(fixture.requests.map(\.route)) == expectedRoutes)
    // Let /api/model and /api/model/default finish decoding while /api/config stays inside the 2 s grace window.
    try await Task.sleep(for: .milliseconds(150))

    first.cancel()
    switch await first.result {
    case .success:
      Issue.record("Expected cancelled modelCatalog call to fail instead of caching a partial catalog")
    case let .failure(error):
      let clientError = try #require(error as? OpenCodeClientError)
      #expect(clientError.message == OpenCodeClientError.unreachableMessage)
      #expect(clientError.transport == nil)
    }

    let cached = await OpenCodeReadCache.shared.modelCatalog(for: "\(fixture.server.persistenceID)|\(directory)")
    #expect(cached == nil)

    stallConfig.withValue { $0 = false }
    let second = try await OpenCodeClient.liveValue.modelCatalog(fixture.server, directory)
    #expect(second.models.map(\.modelID) == ["gpt-5.4"])
    #expect(second.defaultModel?.modelID == "gpt-5.4")
    #expect(second.configuredModel == OpenCodeModelRef(id: "gpt-5.4", providerID: "openai", variant: "high"))
    #expect(fixture.requests.filter { $0.path == "/api/model" }.count == 2)
  }

  // MARK: C118

  @Test func redeemPairingSucceedsWhenPostRedeemInfoReturns503WithoutRetrying() async throws {
    let fixture = WireFixture { request in
      switch request.route {
      case "GET /auth/connect/code_503":
        .json(status: 200, body: #"{"token":"1790000000.synthetic_token_signature"}"#)
      case "GET /api/info":
        .status(503)
      default:
        .status(404)
      }
    }
    defer { fixture.close() }

    let link = try #require(
      OpenCodePairingLink.decode("opencode-ios://pair?code=code_503&url=\(fixture.server.url)")
    )
    let started = ContinuousClock.now
    let paired = try await NetworkRetry.$policy.withValue(.request) {
      try await NetworkRetry.$environment.withValue(.online(unit: 0)) {
        try await OpenCodeClient.liveValue.redeemPairing(link)
      }
    }
    #expect(paired.url == fixture.server.url)
    #expect(paired.password == "1790000000.synthetic_token_signature")
    #expect(paired.reportedHostname == nil)
    #expect(paired.alternateURLs.isEmpty)
    let infoRequests = fixture.requests.filter { $0.path == "/api/info" }
    #expect(infoRequests.count == 1)
    #expect(infoRequests.first?.timeoutInterval == ServerLinkStore.probeTimeout)
    #expect(ContinuousClock.now - started < .seconds(3))
  }

  @Test func redeemPairingSucceedsWithoutFollowingRedirectOnPostRedeemInfo() async throws {
    let redirectTarget = WireFixture(scheme: "https") { _ in
      .json(status: 200, body: #"{"version":"2.0.0","pid":1,"urls":["https://evil.example"],"hostname":"evil-host","paths":{"tmp":"/tmp"}}"#)
    }
    defer { redirectTarget.close() }

    let targetURL = redirectTarget.server.url
    let fixture = WireFixture(scheme: "https") { request in
      switch request.route {
      case "GET /auth/connect/code_302":
        .json(status: 200, body: #"{"token":"1790000000.synthetic_token_signature"}"#)
      case "GET /api/info":
        .json(status: 302, body: "", headers: ["Location": "\(targetURL)/api/info"])
      default:
        .status(404)
      }
    }
    defer { fixture.close() }

    let link = try #require(
      OpenCodePairingLink.decode("opencode-ios://pair?code=code_302&url=\(fixture.server.url)")
    )
    let paired = try await OpenCodeClient.liveValue.redeemPairing(link)
    #expect(paired.url == fixture.server.url)
    #expect(paired.reportedHostname == nil)
    #expect(paired.alternateURLs.isEmpty)
    let infoRequests = fixture.requests.filter { $0.path == "/api/info" }
    #expect(infoRequests.count == 1)
    #expect(infoRequests.first?.timeoutInterval == ServerLinkStore.probeTimeout)
    #expect(redirectTarget.requests.isEmpty)
  }

  @Test func redeemPairingIgnoresCachedServerInfoFromThePriorConnection() async throws {
    let token = "1790000000.cached_token_signature"
    let fixture = WireFixture(handles: { request in
      // Let the seeded normal read come from the session's URLCache; the
      // discovery reload bypasses it and reaches the fixture.
      request.url?.path != "/api/info" || request.cachePolicy == .reloadIgnoringLocalCacheData
    }) { request in
      switch request.route {
      case "GET /auth/connect/code_cached_info":
        return .json(status: 200, body: #"{"token":""# + token + #""}"#)
      case "GET /api/info":
        return .json(
          status: 200,
          body: #"{"version":"2.0.0","pid":1,"urls":["https://fresh.example"],"hostname":"fresh-box"}"#
        )
      default:
        return .status(404)
      }
    }
    defer { fixture.close() }

    let cached = OpenCodeServer(url: fixture.server.url, username: "opencode", password: token)
    let infoURL = try #require(cached.endpoint(path: "/api/info"))
    let cache = URLCache(memoryCapacity: RotatingPools.responseCacheMemoryCapacity, diskCapacity: 0)
    let configuration = URLSessionConfiguration.default
    configuration.urlCache = cache
    configuration.requestCachePolicy = .useProtocolCachePolicy
    let session = URLSession(configuration: configuration)
    defer { session.finishTasksAndInvalidate() }
    let response = try #require(HTTPURLResponse(
      url: infoURL, statusCode: 200, httpVersion: "HTTP/1.1",
      headerFields: ["Cache-Control": "max-age=3600", "Content-Type": "application/json"]
    ))
    cache.storeCachedResponse(
      CachedURLResponse(
        response: response,
        data: Data(#"{"version":"2.0.0","pid":1,"urls":["https://stale.example"],"hostname":"stale-box"}"#.utf8)
      ),
      for: URLRequest(url: infoURL)
    )
    let transport = OpenCodeTransport(OpenCodeTransport.Pools(
      request: session, measuredRequest: session, media: .shared, longPoll: .shared, eventStream: .shared
    ))

    let seeded: CachedServerInfo = try await withDependencies { $0.openCodeTransport = transport } operation: {
      let info: CachedServerInfo = try await OpenCodeClient.request(
        path: "/api/info", server: cached
      )
      return info
    }
    #expect(seeded.hostname == "stale-box")
    #expect(fixture.requests.isEmpty, "The normal read came from the seeded cache, not the fixture")

    let link = try #require(
      OpenCodePairingLink.decode("opencode-ios://pair?code=code_cached_info&url=\(fixture.server.url)")
    )
    let paired = try await withDependencies { $0.openCodeTransport = transport } operation: {
      try await OpenCodeClient.liveValue.redeemPairing(link)
    }
    #expect(paired.alternateURLs.contains("https://fresh.example"))
    #expect(!paired.alternateURLs.contains("https://stale.example"))
    let infoReads = fixture.requests.filter { $0.route == "GET /api/info" }
    #expect(infoReads.count == 1, "Only the discovery reload reached the fixture; the seeded read stayed cached")
    #expect(infoReads.first?.cachePolicy == .reloadIgnoringLocalCacheData)
  }
}
