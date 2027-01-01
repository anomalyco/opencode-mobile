import Foundation
import Testing
@testable import OpenCode

/// Serves scripted replies for one test's unique host. Requests to any other
/// host are never intercepted.
nonisolated final class WireFixture: @unchecked Sendable {
  enum Reply: Sendable, CustomTestStringConvertible {
    case json(status: Int, body: String, headers: [String: String] = [:])
    /// A JSON reply the session may store in its URLCache (subject to the
    /// response's Cache-Control headers).
    case cacheableJson(status: Int, body: String, headers: [String: String] = [:])
    /// No HTTP response: the connection failed this way.
    case failure(URLError.Code)
    /// Sends `status` and `body`, then holds the connection open without
    /// another byte: a stream stranded on a route that went away.
    case open(status: Int, body: String, headers: [String: String] = [:])
    /// A cacheable JSON reply sent only when `deferred.release()` is called.
    case deferredCacheableJson(status: Int, body: String, headers: [String: String] = [:], deferred: WireDeferredReply)
    /// Never answers at all: a blackholed address.
    case silent

    /// A bodiless reply, such as 204 or 404.
    static func status(_ status: Int) -> Self { .json(status: status, body: "") }

    var testDescription: String {
      switch self {
      case let .json(status, body, _): "\(status) \(body)"
      case let .cacheableJson(status, body, _): "\(status) \(body) (cacheable)"
      case let .failure(code): "URLError \(code.rawValue)"
      case let .open(status, body, _): "\(status) \(body) (held open)"
      case let .deferredCacheableJson(status, body, _, _): "\(status) \(body) (deferred)"
      case .silent: "no answer"
      }
    }
  }

  struct Request: Sendable {
    var method: String?
    var path: String
    var query: String?
    var headers: [String: String]
    var body: Data
    var timeoutInterval: TimeInterval = 0
    var cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy

    /// `"GET /api/info"`: the method and path, for matching and assertions.
    var route: String { "\(method ?? "GET") \(path)" }

    var queryItems: [URLQueryItem] {
      var components = URLComponents()
      components.percentEncodedQuery = query
      return components.queryItems ?? []
    }

    func queryValue(_ name: String) -> String? {
      queryItems.first { $0.name == name }?.value
    }

    func json() throws -> NSDictionary {
      try #require(JSONSerialization.jsonObject(with: body) as? NSDictionary)
    }
  }

  let host = "wire-\(UUID().uuidString.lowercased()).invalid"
  private let scheme: String
  /// Models a final response URL that differs after redirect handling.
  private let responseURL: URL?
  var server: OpenCodeServer { OpenCodeServer(url: "\(scheme)://\(host)", username: "user", password: "secret") }

  private let reply: @Sendable (Request) -> Reply
  fileprivate let shouldHandle: @Sendable (URLRequest) -> Bool
  private let lock = NSLock()
  private var captured: [Request] = []

  init(
    scheme: String = "https",
    responseURL: URL? = nil,
    handles: @escaping @Sendable (URLRequest) -> Bool = { _ in true },
    reply: @escaping @Sendable (Request) -> Reply
  ) {
    self.scheme = scheme
    self.responseURL = responseURL
    shouldHandle = handles
    self.reply = reply
    WireURLProtocol.register(self)
  }

  var requests: [Request] { lock.withLock { captured } }

  func close() { WireURLProtocol.unregister(host) }

  fileprivate func respond(to urlRequest: URLRequest, via connection: WireURLProtocol) {
    guard let url = urlRequest.url else { return }
    let request = Request(
      method: urlRequest.httpMethod,
      path: url.path,
      query: url.query,
      headers: urlRequest.allHTTPHeaderFields ?? [:],
      body: urlRequest.httpBody ?? urlRequest.httpBodyStream.map(Self.read) ?? Data(),
      timeoutInterval: urlRequest.timeoutInterval,
      cachePolicy: urlRequest.cachePolicy
    )
    lock.withLock { captured.append(request) }
    switch reply(request) {
    case let .json(status, body, headers):
      connection.finish(url: responseURL ?? url, status: status, headers: headers.merging(["Content-Type": "application/json"]) { a, _ in a }, body: Data(body.utf8))
    case let .cacheableJson(status, body, headers):
      connection.finish(url: responseURL ?? url, status: status, headers: headers.merging(["Content-Type": "application/json"]) { a, _ in a }, body: Data(body.utf8), cacheStoragePolicy: .allowed)
    case let .failure(code):
      connection.fail(URLError(code))
    case let .open(status, body, headers):
      connection.hold(url: url, status: status, headers: headers, body: Data(body.utf8))
    case let .deferredCacheableJson(status, body, headers, deferred):
      let responseURL = self.responseURL
      let payload = Data(body.utf8)
      deferred.complete {
        connection.finish(
          url: responseURL ?? url, status: status,
          headers: headers.merging(["Content-Type": "application/json"]) { a, _ in a },
          body: payload, cacheStoragePolicy: .allowed
        )
      }
    case .silent:
      break
    }
  }

  private static func read(_ stream: InputStream) -> Data {
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while stream.hasBytesAvailable {
      let count = stream.read(&buffer, maxLength: buffer.count)
      guard count > 0 else { break }
      data.append(buffer, count: count)
    }
    return data
  }
}

/// Releases one deferred `WireFixture` reply without blocking the shared
/// custom-protocol thread while another request is in flight.
nonisolated final class WireDeferredReply: @unchecked Sendable {
  private let lock = NSLock()
  private var completion: (@Sendable () -> Void)?
  private var released = false

  func release() {
    let completion = lock.withLock { () -> (@Sendable () -> Void)? in
      released = true
      defer { self.completion = nil }
      return self.completion
    }
    completion?()
  }

  fileprivate func complete(_ completion: @escaping @Sendable () -> Void) {
    let ready = lock.withLock { () -> Bool in
      guard !released else { return true }
      self.completion = completion
      return false
    }
    if ready { completion() }
  }
}

nonisolated final class WireURLProtocol: URLProtocol, @unchecked Sendable {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var fixtures: [String: WireFixture] = [:]
  private static let registered = URLProtocol.registerClass(WireURLProtocol.self)

  static func register(_ fixture: WireFixture) {
    _ = registered
    TestNetworkBlock.registerMockHost(fixture.host)
    lock.withLock { fixtures[fixture.host] = fixture }
  }

  static func unregister(_ host: String) {
    TestNetworkBlock.unregisterMockHost(host)
    _ = lock.withLock { fixtures.removeValue(forKey: host) }
  }

  private static func fixture(for request: URLRequest) -> WireFixture? {
    lock.withLock { fixtures[request.url?.host ?? ""] }
  }

  private let stateLock = NSLock()
  private var stopped = false

  override class func canInit(with request: URLRequest) -> Bool {
    fixture(for: request)?.shouldHandle(request) ?? false
  }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() { Self.fixture(for: request)?.respond(to: request, via: self) }
  override func stopLoading() { stateLock.withLock { stopped = true } }

  func hold(url: URL, status: Int, headers: [String: String] = [:], body: Data) {
    let response = HTTPURLResponse(
      url: url,
      statusCode: status,
      httpVersion: "HTTP/1.1",
      headerFields: headers.merging(["Content-Type": "text/event-stream"]) { a, _ in a }
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
  }

  func fail(_ error: URLError) {
    client?.urlProtocol(self, didFailWithError: error)
  }

  func finish(url: URL, status: Int, headers: [String: String], body: Data, cacheStoragePolicy: URLCache.StoragePolicy = .notAllowed) {
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    if (300..<400).contains(status),
       let location = headers.first(where: { $0.key.caseInsensitiveCompare("Location") == .orderedSame })?.value,
       let target = URL(string: location, relativeTo: url)?.absoluteURL {
      var redirected = request
      redirected.url = target
      client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
      DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
        guard let self, self.stateLock.withLock({ !self.stopped }) else { return }
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: body)
        self.client?.urlProtocolDidFinishLoading(self)
      }
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: cacheStoragePolicy)
    client?.urlProtocol(self, didLoad: body)
    client?.urlProtocolDidFinishLoading(self)
  }
}
