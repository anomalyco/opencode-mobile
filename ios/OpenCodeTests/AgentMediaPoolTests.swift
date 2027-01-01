import ComposableArchitecture
import Foundation
import Synchronization
import Testing
import UIKit
@testable import OpenCode

/// Downloads and image reads share the rotating media pool, retry once at
/// once on a route change, and keep the external web session cookie-less.
nonisolated struct AgentMediaPoolTests {
  /// PNG signature, IHDR and a 1x1 size: enough for a shape probe.
  private static let pngHeader = Data([
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    0x00, 0x00, 0x00, 0x0D,
    0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01,
    0x00, 0x00, 0x00, 0x01,
  ])

  @MainActor @Test func theMediaPoolLeavesRoomAndKeepsServerCookiesPrivate() {
    let configuration = OpenCodeTransport.liveValue.media.configuration
    #expect(configuration.urlCache == nil)
    #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    #expect(configuration.timeoutIntervalForRequest == 20)
    #expect(configuration.httpMaximumConnectionsPerHost == RotatingPools.connectionsPerHost)
    #expect(configuration.httpMaximumConnectionsPerHost >= AgentImagePreviews.concurrentReads + AgentImagePreviews.concurrentProbes + 1)
    #expect(configuration.httpCookieStorage.map { $0 === HTTPCookieStorage.shared } != true)
    #expect(configuration.urlCredentialStorage.map { $0 === URLCredentialStorage.shared } != true)
  }

  @Test func aSharedDownloadReportsProgress() async throws {
    let host = "media-pool-\(UUID().uuidString.lowercased()).invalid"
    let body = Data(repeating: 0x61, count: 4096)
    MediaPoolURLProtocol.register(host: host) { _ in (200, body, ["Content-Type": "application/octet-stream"]) }
    defer { MediaPoolURLProtocol.unregister(host: host) }
    let transport = OpenCodeTransport(OpenCodeTransport.Pools(
      request: .shared, measuredRequest: .shared, media: MediaPoolURLProtocol.session(),
      longPoll: .shared, eventStream: .shared
    ))
    let updates = LockIsolated<[(Int64, Int64?)]>([])
    let (temp, response) = try await withDependencies { $0.openCodeTransport = transport } operation: {
      try await DownloadProgressDelegate.download(
        URLRequest(url: URL(string: "https://\(host)/file.bin")!),
        maxBytes: 10_000,
        progress: { received, expected in updates.withValue { $0.append((received, expected)) } }
      )
    }
    defer { try? FileManager.default.removeItem(at: temp) }
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    #expect(try Data(contentsOf: temp) == body)
    #expect(updates.value.last?.0 == Int64(body.count))
    #expect(updates.value.last?.1 == Int64(body.count))
  }

  @Test func serverMediaRequestsFollowRedirectsAndKeepCookiesOutOfSharedStorage() async throws {
    let host = "media-pool-\(UUID().uuidString.lowercased()).invalid"
    let paths = LockIsolated<[String]>([])
    let cookieName = "media-pool-\(UUID().uuidString.lowercased())"
    MediaPoolURLProtocol.register(host: host) { request in
      let path = request.url?.path ?? ""
      paths.withValue { $0.append(path) }
      if path.hasSuffix("start.png") {
        return (302, Data(), ["Location": "/api/fs/read/end.png", "Set-Cookie": "\(cookieName)=1; Path=/"])
      }
      return (200, Self.pngHeader, ["Content-Type": "image/png", "ETag": "\"v1\""])
    }
    defer { MediaPoolURLProtocol.unregister(host: host) }
    let transport = OpenCodeTransport(OpenCodeTransport.Pools(
      request: .shared, measuredRequest: .shared, media: MediaPoolURLProtocol.session(),
      longPoll: .shared, eventStream: .shared
    ))
    let server = OpenCodeServer(url: "https://\(host)", username: "user", password: "secret")
    let start = URL(string: "https://\(host)/api/fs/read/start.png")!
    try await withDependencies { $0.openCodeTransport = transport } operation: {
      let response = try await AgentImageDownload.load(
        URLRequest(url: start), validators: nil, maxBytes: 1_000, server: server, onSize: { _ in }
      )
      #expect(response == .file(Self.pngHeader, AgentImageValidators(entityTag: "\"v1\"")))
      let probe = try await AgentImageProbe.load(URLRequest(url: start), entityTag: nil, server: server)
      #expect(probe == .size(CGSize(width: 1, height: 1), entityTag: "\"v1\""))
    }
    let (temp, response) = try await withDependencies { $0.openCodeTransport = transport } operation: {
      try await DownloadProgressDelegate.download(URLRequest(url: start), maxBytes: 1_000, progress: { _, _ in })
    }
    defer { try? FileManager.default.removeItem(at: temp) }
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    #expect(try Data(contentsOf: temp) == Self.pngHeader)
    #expect(paths.value.filter { $0.hasSuffix("start.png") }.count == 3)
    #expect(paths.value.filter { $0.hasSuffix("end.png") }.count == 3)
    #expect(!(HTTPCookieStorage.shared.cookies ?? []).contains { $0.name == cookieName },
            "server media cookies stay in the media pool, never shared storage")
  }

  @Test func anImageReadStopsAfterOneLinkChangeRetry() async throws {
    let dead1 = WireFixture(scheme: "http") { _ in .silent }
    let dead2 = WireFixture(scheme: "http") { _ in .silent }
    let dead3 = WireFixture(scheme: "http") { _ in .silent }
    defer { dead1.close(); dead2.close(); dead3.close() }
    let saved = OpenCodeServer(
      url: dead1.server.url, username: "user", password: "secret",
      alternateURLs: [dead2.server.url, dead3.server.url]
    )
    let store = ServerLinkStore(health: { _ throws(OpenCodeClientError) in })
    store.adopt(saved)
    let read = Task {
      try await withDependencies { $0.serverLink = .live(store) } operation: {
        try await AgentImageDownload.load(
          URLRequest(url: URL(string: "\(saved.url)/api/fs/read/sample.png")!),
          validators: nil, maxBytes: 1_000, server: saved, onSize: { _ in }
        )
      }
    }
    for _ in 0..<200 where dead1.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    store.adopt(saved.at(url: dead2.server.url))
    for _ in 0..<200 where dead2.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    #expect(dead2.requests.count == 1)
    store.adopt(saved.at(url: dead3.server.url))
    await #expect(throws: AgentImageDownload.Failure.failed) { _ = try await read.value }
    #expect(dead3.requests.isEmpty, "retried once, not again")
  }

  @Test func anImageProbeStopsAfterOneLinkChangeRetry() async throws {
    let dead1 = WireFixture(scheme: "http") { _ in .silent }
    let dead2 = WireFixture(scheme: "http") { _ in .silent }
    let dead3 = WireFixture(scheme: "http") { _ in .silent }
    defer { dead1.close(); dead2.close(); dead3.close() }
    let saved = OpenCodeServer(
      url: dead1.server.url, username: "user", password: "secret",
      alternateURLs: [dead2.server.url, dead3.server.url]
    )
    let store = ServerLinkStore(health: { _ throws(OpenCodeClientError) in })
    store.adopt(saved)
    let probe = Task {
      try await withDependencies { $0.serverLink = .live(store) } operation: {
        try await AgentImageProbe.load(
          URLRequest(url: URL(string: "\(saved.url)/api/fs/read/sample.png")!), entityTag: nil, server: saved
        )
      }
    }
    for _ in 0..<200 where dead1.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    store.adopt(saved.at(url: dead2.server.url))
    for _ in 0..<200 where dead2.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    #expect(dead2.requests.count == 1)
    store.adopt(saved.at(url: dead3.server.url))
    let result = try await probe.value
    #expect(result == .unknown)
    #expect(dead3.requests.isEmpty, "retried once, not again")
  }

  @Test func anImageReadRetriesAfterAPoolReset() async throws {
    let dead = WireFixture(scheme: "http") { _ in .silent }
    let live = WireFixture(scheme: "http") { _ in .json(status: 200, body: "pixels", headers: ["Content-Length": "6"]) }
    defer { dead.close(); live.close() }
    let (saved, store) = Self.route(dead: dead, live: live)
    let started = ContinuousClock.now
    let read = Task {
      try await withDependencies { $0.serverLink = .live(store) } operation: {
        try await AgentImageDownload.load(
          URLRequest(url: URL(string: "\(saved.url)/api/fs/read/sample.png")!),
          validators: nil, maxBytes: 1_000, server: saved, onSize: { _ in }
        )
      }
    }
    for _ in 0..<200 where dead.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    #expect(dead.requests.count == 1)
    store.reset(.reroute)
    let response = try await read.value
    #expect(response == .file(Data("pixels".utf8), .init()))
    #expect(live.requests.count == 1)
    #expect(ContinuousClock.now - started < .seconds(2))
  }

  @Test func theExternalReadsSessionKeepsNothing() {
    let configuration = AgentImageDownload.externalSession.configuration
    #expect(configuration.urlCache == nil)
    #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    #expect(configuration.httpShouldSetCookies == false)
    #expect(configuration.httpCookieAcceptPolicy == .never)
    #expect(configuration.httpCookieStorage == nil)
    #expect(configuration.timeoutIntervalForRequest == 20)
  }

  @Test func downloadsUseTheSharedMediaSessionWithAnExplicitTimeout() async throws {
    let host = "media-pool-\(UUID().uuidString.lowercased()).invalid"
    let requests = LockIsolated<[URLRequest]>([])
    MediaPoolURLProtocol.register(host: host) { request in
      requests.withValue { $0.append(request) }
      return (200, Data("downloaded".utf8), ["Content-Type": "application/octet-stream"])
    }
    defer { MediaPoolURLProtocol.unregister(host: host) }
    let transport = OpenCodeTransport(OpenCodeTransport.Pools(
      request: .shared, measuredRequest: .shared, media: MediaPoolURLProtocol.session(),
      longPoll: .shared, eventStream: .shared
    ))
    let folder = FileManager.default.temporaryDirectory.appending(path: "agent-media-pool-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let destination = folder.appending(path: "file.bin")
    let url = URL(string: "https://\(host)/api/fs/read/file.bin")!
    let saved = try await withDependencies { $0.openCodeTransport = transport } operation: {
      try await AgentFileLoader.download(URLRequest(url: url), to: destination, progress: { _, _ in })
    }
    #expect(saved == destination)
    #expect(try Data(contentsOf: saved) == Data("downloaded".utf8))
    #expect(requests.value.count == 1)
    #expect(requests.value.first?.timeoutInterval == 20)
  }

  @Test func aDownloadOnTheSharedSessionCancelsPromptly() async throws {
    let fixture = WireFixture { _ in .silent }
    defer { fixture.close() }
    let destination = FileManager.default.temporaryDirectory.appending(path: "agent-media-cancel-\(UUID().uuidString).bin")
    defer { try? FileManager.default.removeItem(at: destination) }
    let task = Task {
      try await AgentFileLoader.download(
        URLRequest(url: URL(string: "https://\(fixture.host)/slow.bin")!), to: destination, progress: { _, _ in }
      )
    }
    for _ in 0..<200 where fixture.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    #expect(fixture.requests.count == 1)
    let started = ContinuousClock.now
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(ContinuousClock.now - started < .seconds(2))
    #expect(!FileManager.default.fileExists(atPath: destination.path))
  }

  @Test func serverImageReadsAndProbesUseTheSharedMediaPool() async throws {
    let host = "media-pool-\(UUID().uuidString.lowercased()).invalid"
    let requests = LockIsolated<[URLRequest]>([])
    MediaPoolURLProtocol.register(host: host) { request in
      requests.withValue { $0.append(request) }
      return (200, Self.pngHeader, ["Content-Type": "image/png", "ETag": "\"v1\""])
    }
    defer { MediaPoolURLProtocol.unregister(host: host) }
    let transport = OpenCodeTransport(OpenCodeTransport.Pools(
      request: .shared, measuredRequest: .shared, media: MediaPoolURLProtocol.session(),
      longPoll: .shared, eventStream: .shared
    ))
    let server = OpenCodeServer(url: "https://\(host)", username: "user", password: "secret")
    let url = URL(string: "https://\(host)/api/fs/read/sample.png")!
    try await withDependencies { $0.openCodeTransport = transport } operation: {
      let response = try await AgentImageDownload.load(
        URLRequest(url: url), validators: nil, maxBytes: 1_000, server: server, onSize: { _ in }
      )
      #expect(response == .file(Self.pngHeader, AgentImageValidators(entityTag: "\"v1\"")))
      let probe = try await AgentImageProbe.load(URLRequest(url: url), entityTag: nil, server: server)
      #expect(probe == .size(CGSize(width: 1, height: 1), entityTag: "\"v1\""))
    }
    #expect(requests.value.count == 2)
    #expect(requests.value.allSatisfy { $0.timeoutInterval == 20 })
    #expect(requests.value.allSatisfy { $0.cachePolicy == .reloadIgnoringLocalCacheData })
    #expect(requests.value.first?.value(forHTTPHeaderField: "Range") == nil)
    #expect(requests.value.last?.value(forHTTPHeaderField: "Range") == "bytes=0-131071")
  }

  @Test func anImageReadRetriesAtOnceOnTheNewRoute() async throws {
    let dead = WireFixture(scheme: "http") { _ in .silent }
    let live = WireFixture(scheme: "http") { _ in .json(status: 200, body: "pixels", headers: ["Content-Length": "6"]) }
    defer { dead.close(); live.close() }
    let (saved, store) = Self.route(dead: dead, live: live)
    let started = ContinuousClock.now
    let read = Task {
      try await withDependencies { $0.serverLink = .live(store) } operation: {
        try await AgentImageDownload.load(
          URLRequest(url: URL(string: "\(saved.url)/api/fs/read/sample.png")!),
          validators: nil, maxBytes: 1_000, server: saved, onSize: { _ in }
        )
      }
    }
    for _ in 0..<200 where dead.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    #expect(dead.requests.count == 1)
    #expect(dead.requests[0].timeoutInterval == 20)
    store.adopt(saved.at(url: live.server.url))
    let response = try await read.value
    #expect(response == .file(Data("pixels".utf8), .init()))
    #expect(live.requests.count == 1)
    #expect(live.requests[0].timeoutInterval == 20)
    #expect(ContinuousClock.now - started < .seconds(2))
  }

  @Test func anImageProbeRetriesAtOnceOnTheNewRoute() async throws {
    let dead = WireFixture(scheme: "http") { _ in .silent }
    let live = WireFixture(scheme: "http") { _ in .json(status: 200, body: "pixels", headers: ["Content-Length": "6"]) }
    defer { dead.close(); live.close() }
    let (saved, store) = Self.route(dead: dead, live: live)
    let started = ContinuousClock.now
    let probe = Task {
      try await withDependencies { $0.serverLink = .live(store) } operation: {
        try await AgentImageProbe.load(
          URLRequest(url: URL(string: "\(saved.url)/api/fs/read/sample.png")!), entityTag: nil, server: saved
        )
      }
    }
    for _ in 0..<200 where dead.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    #expect(dead.requests.count == 1)
    #expect(dead.requests[0].timeoutInterval == 20)
    store.adopt(saved.at(url: live.server.url))
    let result = try await probe.value
    #expect(result == .unknown)
    #expect(live.requests.count == 1)
    #expect(live.requests[0].timeoutInterval == 20)
    #expect(live.requests[0].headers["Range"] == "bytes=0-131071")
    #expect(ContinuousClock.now - started < .seconds(2))
  }

  private static func route(dead: WireFixture, live: WireFixture) -> (OpenCodeServer, ServerLinkStore) {
    let saved = OpenCodeServer(
      url: dead.server.url, username: "user", password: "secret", alternateURLs: [live.server.url]
    )
    let store = ServerLinkStore(health: { server throws(OpenCodeClientError) in
      if server.url == dead.server.url { throw OpenCodeClientError.unreachable(.notSent) }
    })
    store.adopt(saved)
    return (saved, store)
  }
}

/// A URL session whose requests only reach the registered host, through this
/// protocol: proves a task used the session the test handed the transport.
private nonisolated final class MediaPoolURLProtocol: URLProtocol, @unchecked Sendable {
  typealias Reply = (status: Int, body: Data, headers: [String: String])
  private static let handlers = Mutex<[String: @Sendable (URLRequest) -> Reply]>([:])

  static func register(host: String, handler: @escaping @Sendable (URLRequest) -> Reply) {
    handlers.withLock { $0[host] = handler }
  }

  static func unregister(host: String) {
    handlers.withLock { _ = $0.removeValue(forKey: host) }
  }

  static func session() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.protocolClasses = [MediaPoolURLProtocol.self]
    return URLSession(configuration: configuration)
  }

  private let stopped = Mutex(false)

  override class func canInit(with request: URLRequest) -> Bool {
    guard let host = request.url?.host else { return false }
    return handlers.withLock { $0[host] != nil }
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() { stopped.withLock { $0 = true } }

  override func startLoading() {
    guard let url = request.url, let host = url.host else { return }
    let handler = Self.handlers.withLock { $0[host] }
    guard let reply = handler?(request) else { return }
    let status = reply.status
    let body = reply.body
    var headers = reply.headers
    if (300..<400).contains(status),
       let location = headers.first(where: { $0.key.caseInsensitiveCompare("Location") == .orderedSame })?.value,
       let target = URL(string: location, relativeTo: url)?.absoluteURL {
      let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
      var redirected = request
      redirected.url = target
      client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
      DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
        guard let self, self.stopped.withLock({ !$0 }) else { return }
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { self.client?.urlProtocol(self, didLoad: body) }
        self.client?.urlProtocolDidFinishLoading(self)
      }
      return
    }
    headers["Content-Length"] = "\(body.count)"
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
    client?.urlProtocolDidFinishLoading(self)
  }
}
