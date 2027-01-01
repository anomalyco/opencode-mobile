import ComposableArchitecture
import Dispatch
import Foundation
import Testing
@testable import OpenCode

/// Keeping API responses in memory only: what the pools keep, what earlier
/// builds' caches are removed, and when cached responses stop being valid.
@MainActor
struct ResponseCacheLifecycleTests {
  @Test func theSharedURLCacheKeepsNothing() {
    #expect(URLCache.shared.memoryCapacity == 0)
    #expect(URLCache.shared.diskCapacity == 0)
  }

  @Test func removingTheLegacyResponseCacheLeavesOtherCaches() throws {
    let files = FileManager.default
    let caches = files.temporaryDirectory
      .appending(component: "ResponseCacheLifecycleTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? files.removeItem(at: caches) }
    let bundleID = "com.example.app"
    let legacy = caches.appending(component: "http-cache", directoryHint: .isDirectory)
    let bodies = legacy.appending(component: "fsCachedData", directoryHint: .isDirectory)
    let shared = caches.appending(component: bundleID, directoryHint: .isDirectory)
    let sharedBodies = shared.appending(component: "fsCachedData", directoryHint: .isDirectory)
    let databases = ["Cache.db", "Cache.db-shm", "Cache.db-wal"].map { shared.appending(component: $0) }
    let metal = shared.appending(component: "com.apple.metal", directoryHint: .isDirectory)
    let other = caches.appending(component: "home-snapshots.json")
    for directory in [bodies, sharedBodies, metal] {
      try files.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    for file in databases + [bodies.appending(component: "body"), sharedBodies.appending(component: "body"), other] {
      try Data("{}".utf8).write(to: file)
    }

    // The first pass removes them; every later launch finds nothing to remove.
    for _ in 0..<2 {
      LegacyResponseCache.remove(in: caches, bundleID: bundleID)
      for removed in [legacy, sharedBodies] + databases {
        #expect(!files.fileExists(atPath: removed.path))
      }
      #expect(files.fileExists(atPath: metal.path))
      #expect(files.fileExists(atPath: other.path))
    }
  }

  @Test(arguments: ["password", "headers"])
  func editingOnlyAuthorizationInputsClearsResponseCacheBeforeConnecting(field: String) async throws {
    let original = OpenCodeServer(url: "https://edit-cache.example", username: "opencode", password: "old")
    let edited = OpenCodeServer(
      url: original.url,
      username: original.username,
      password: field == "password" ? "new" : original.password,
      headers: field == "headers" ? [.init(name: "X-Custom", value: "1")] : []
    )
    #expect(edited.persistenceID == original.persistenceID)
    #expect(!edited.authorizesLike(original))
    #expect(original.authorizesLike(original))

    var state = AppFeature.State()
    state.$savedServer.withLock { $0 = original }
    state.$savedServers.withLock { $0 = [original] }
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { _ in .init(projects: [], sessions: [], activeSessionIDs: []) }
    }
    store.exhaustivity = .off

    await store.send(.editServerTapped(original))
    if field == "password" {
      await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.password.embed(edited.password)))
    } else {
      await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.headers.embed(edited.headers)))
    }

    let url = try #require(URL(string: original.url + "/api/session"))
    let request = URLRequest(url: url)
    let response = try #require(HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "max-age=60"]
    ))
    RotatingPools.prepareResponseCache(for: original)
    let staleCache = RotatingPools.responseCache
    staleCache.storeCachedResponse(
      CachedURLResponse(response: response, data: Data("cached".utf8)), for: request
    )
    defer { RotatingPools.clearResponseCache() }
    #expect(staleCache.cachedResponse(for: request) != nil)

    await store.send(.connectButtonTapped)
    #expect(RotatingPools.responseCache !== staleCache)
    #expect(RotatingPools.responseCache.cachedResponse(for: request) == nil)
    #expect(staleCache.cachedResponse(for: request) == nil)
    #expect(store.state.connectionAttempt?.server == edited)
    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse)
    await store.finish()
  }

  @Test
  func switchingToAnotherSavedServerAtTheSameOriginClearsResponseCache() async throws {
    let first = OpenCodeServer(url: "https://same-origin.example/one", username: "opencode", password: "one")
    let second = OpenCodeServer(url: "https://same-origin.example/two", username: "opencode", password: "two")
    #expect(first.sharesOrigin(with: second))
    #expect(!first.authorizesLike(second))

    var state = AppFeature.State()
    state.$savedServer.withLock { $0 = first }
    state.$savedServers.withLock { $0 = [first, second] }
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { _ in .init(projects: [], sessions: [], activeSessionIDs: []) }
    }
    store.exhaustivity = .off

    let url = try #require(URL(string: "https://same-origin.example/api/session"))
    let request = URLRequest(url: url)
    let response = try #require(HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "max-age=60"]
    ))
    RotatingPools.prepareResponseCache(for: first)
    let staleCache = RotatingPools.responseCache
    staleCache.storeCachedResponse(
      CachedURLResponse(response: response, data: Data("cached".utf8)), for: request
    )
    defer { RotatingPools.clearResponseCache() }
    #expect(staleCache.cachedResponse(for: request) != nil)

    await store.send(.serverTapped(second))
    #expect(RotatingPools.responseCache !== staleCache)
    #expect(RotatingPools.responseCache.cachedResponse(for: request) == nil)
    #expect(staleCache.cachedResponse(for: request) == nil)
    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse)
    await store.finish()
  }

  @Test
  func failedEditThenReturningToTheSavedServerDoesNotSeeEditedResponses() async throws {
    let original = OpenCodeServer(
      url: "https://edit-failure.example", username: "opencode", password: "secret",
      headers: [.init(name: "X-Custom", value: "A")]
    )
    let edited = OpenCodeServer(
      url: original.url, username: original.username, password: original.password,
      headers: [.init(name: "X-Custom", value: "B")]
    )
    #expect(edited.persistenceID == original.persistenceID)
    #expect(!edited.authorizesLike(original))

    defer { RotatingPools.clearResponseCache() }
    let url = try #require(URL(string: original.url + "/api/session"))
    let request = URLRequest(url: url)
    let editedCache = LockIsolated<URLCache?>(nil)
    var state = AppFeature.State()
    state.$savedServer.withLock { $0 = original }
    state.$savedServers.withLock { $0 = [original] }
    let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
      $0.openCodeClient.health = { _ in }
      $0.openCodeClient.homeSnapshot = { server throws(OpenCodeClientError) in
        if !server.authorizesLike(original) {
          // The edited server's session list arrives and is cached before the
          // home load fails.
          RotatingPools.prepareResponseCache(for: server)
          let cache = RotatingPools.responseCache
          editedCache.setValue(cache)
          let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Cache-Control": "max-age=60"]
          )!
          cache.storeCachedResponse(
            CachedURLResponse(response: response, data: Data(#"{"sessions":["from-edited"]}"#.utf8)),
            for: request
          )
        }
        throw OpenCodeClientError(message: "Sessions unavailable")
      }
    }
    store.exhaustivity = .off

    await store.send(.editServerTapped(original))
    await store.send(.binding(BindingAction<AppFeature.State>.allCasePaths.headers.embed(edited.headers)))

    await store.send(.connectButtonTapped)
    #expect(RotatingPools.responseCache.cachedResponse(for: request) == nil)

    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse)
    let failedEditCache = try #require(editedCache.value)
    #expect(failedEditCache.cachedResponse(for: request) == nil)
    #expect(RotatingPools.responseCache !== failedEditCache)
    #expect(RotatingPools.responseCache.cachedResponse(for: request) == nil)

    await store.send(.serverTapped(original))
    #expect(store.state.connectionAttempt?.server == original)
    #expect(RotatingPools.responseCache.cachedResponse(for: request) == nil)
    await store.receive(\.healthResponse)
    await store.receive(\.homeResponse)
    await store.finish()
  }
}

/// Cache generations belong to one authorization: switching rotates to a fresh
/// cache and detaches the old one, so a late response from an earlier
/// authorization can never land in the current authorization's cache.
nonisolated struct ResponseCacheAuthorizationTests {
  @Test func authorizationChangeRotatesToAFreshCacheAndKeepsSameAuthorizationWarm() throws {
    let a = OpenCodeServer(url: "https://same-address.example", username: "opencode", password: "a")
    let b = OpenCodeServer(url: "https://same-address.example", username: "opencode", password: "b")
    let pools = RotatingPools()
    let aPools = pools.pools(for: a)
    let aCache = try #require(aPools.request.configuration.urlCache)
    #expect(aCache === aPools.measuredRequest.configuration.urlCache)
    #expect(pools.pools(for: a).request === aPools.request, "Same authorization reuses its generation")

    let url = try #require(URL(string: a.url + "/api/session"))
    let request = URLRequest(url: url)
    let response = try #require(HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "max-age=60"]
    ))
    aCache.storeCachedResponse(CachedURLResponse(response: response, data: Data("a".utf8)), for: request)
    #expect(aCache.cachedResponse(for: request) != nil)

    let bPools = pools.pools(for: b)
    let bCache = try #require(bPools.request.configuration.urlCache)
    #expect(bCache !== aCache)
    #expect(bPools.request !== aPools.request)
    #expect(bPools.measuredRequest.configuration.urlCache === bCache)
    #expect(bCache.cachedResponse(for: request) == nil)
    #expect(aCache.cachedResponse(for: request) == nil, "Detached cache is cleared")
    #expect(pools.current.request === bPools.request)
  }

  @Test func resetKeepsTheAuthorizationsCacheWarm() {
    let a = OpenCodeServer(url: "https://reset-cache.example", username: "opencode", password: "a")
    let pools = RotatingPools()
    let before = pools.pools(for: a)
    pools.reset()
    let after = pools.pools(for: a)
    #expect(before.request !== after.request)
    #expect(before.request.configuration.urlCache === after.request.configuration.urlCache)
  }

  @Test func lateResponseFromAnEarlierAuthorizationNeverEntersTheNewAuthorizationCache() async throws {
    struct SessionList: Decodable, Sendable { var sessions: [String] }
    let aAuthorization = LockIsolated<String?>(nil)
    let bAuthorization = LockIsolated<String?>(nil)
    let bStarted = LockIsolated(false)
    let bDeferred = WireDeferredReply()
    let fixture = WireFixture { request in
      let authorization = request.headers.first {
        $0.key.caseInsensitiveCompare("Authorization") == .orderedSame
      }?.value
      if request.path == "/api/session", authorization == bAuthorization.value {
        let isFirstB = bStarted.withValue { started -> Bool in
          defer { started = true }
          return !started
        }
        if isFirstB {
          return .deferredCacheableJson(
            status: 200, body: #"{"sessions":["from-B"]}"#, headers: ["Cache-Control": "private, max-age=300"],
            deferred: bDeferred
          )
        }
      }
      if request.path == "/api/session", authorization == aAuthorization.value {
        return .cacheableJson(
          status: 200, body: #"{"sessions":["from-A"]}"#, headers: ["Cache-Control": "private, max-age=300"]
        )
      }
      return .status(404)
    }
    defer {
      bDeferred.release()
      fixture.close()
    }
    let a = OpenCodeServer(url: fixture.server.url, username: "opencode", password: "token-a")
    let b = OpenCodeServer(url: fixture.server.url, username: "opencode", password: "token-b")
    aAuthorization.setValue(a.basicAuthorization)
    bAuthorization.setValue(b.basicAuthorization)
    let pools = RotatingPools()
    let transport = OpenCodeTransport(pools)
    let url = try #require(URL(string: a.url + "/api/session"))
    let cachedRequest = URLRequest(url: url)

    let bTask = Task {
      try await withDependencies { $0.openCodeTransport = transport } operation: {
        let response: SessionList = try await OpenCodeClient.request(path: "/api/session", server: b)
        return response
      }
    }
    for _ in 0..<500 where !bStarted.value {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(bStarted.value)
    let bCache = try #require(pools.pools(for: b).request.configuration.urlCache)

    let aResponse: SessionList = try await withDependencies { $0.openCodeTransport = transport } operation: {
      let response: SessionList = try await OpenCodeClient.request(path: "/api/session", server: a)
      return response
    }
    #expect(aResponse.sessions == ["from-A"])
    let aCache = try #require(pools.pools(for: a).request.configuration.urlCache)
    #expect(aCache !== bCache)
    #expect(aCache.cachedResponse(for: cachedRequest) != nil, "A response is cached for revalidation")

    bDeferred.release()
    let bResponse = try await bTask.value
    #expect(bResponse.sessions == ["from-B"])

    let refreshed: SessionList = try await withDependencies { $0.openCodeTransport = transport } operation: {
      let response: SessionList = try await OpenCodeClient.request(path: "/api/session", server: a)
      return response
    }
    #expect(refreshed.sessions == ["from-A"])
    let cachedData = try #require(aCache.cachedResponse(for: cachedRequest)?.data)
    let body = String(decoding: cachedData, as: UTF8.self)
    #expect(body.contains("from-A"))
    #expect(!body.contains("from-B"))
  }
}
