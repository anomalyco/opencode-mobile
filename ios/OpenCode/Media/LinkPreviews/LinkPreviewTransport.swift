import Foundation
import Synchronization

/// Preview services cannot redirect a request to a page an agent supplied.
/// No cookie jar or app/server credentials are attached, and byte limits
/// apply while receiving (not after an unbounded download has finished).
nonisolated final class LinkPreviewTransport: NSObject, URLSessionTaskDelegate, Sendable {
  static let delegate = LinkPreviewTransport()
  static let live: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.allowsConstrainedNetworkAccess = false
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCache = nil
    P2pURLProtocol.install(on: config)
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 6
    config.timeoutIntervalForResource = 10
    config.httpMaximumConnectionsPerHost = 2
    return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
  }()

  func urlSession(_ session: URLSession, task: URLSessionTask,
                  willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest,
                  completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
    completionHandler(nil)
  }

  static func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
    try await fetch(request, session: live)
  }

  static func fetch(_ request: URLRequest, session: URLSession, limit: Int? = nil) async throws -> (Data, URLResponse) {
    try Task.checkCancellation()
    var request = request
    request.allowsConstrainedNetworkAccess = false
    let resolvedLimit = limit ?? (request.value(forHTTPHeaderField: "Accept")?.hasPrefix("image/") == true ? 2 << 20 : 1 << 20)
    let loader = BoundedLoader(limit: resolvedLimit)
    return try await loader.gate.run(session.dataTask(with: request), delegate: loader)
  }
}

nonisolated private final class BoundedLoader: NSObject, URLSessionDataDelegate, Sendable {
  private struct State {
    var response: URLResponse?
    var data = Data()
  }

  let gate = CancellableTaskGate<(Data, URLResponse)>()
  private let limit: Int
  private let state = Mutex(State())

  init(limit: Int) {
    self.limit = max(limit, 0)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    if response.expectedContentLength > Int64(limit) {
      completionHandler(.cancel)
      gate.finish(.failure(URLError(.dataLengthExceedsMaximum)))
      return
    }
    state.withLock { state in
      state.response = response
      state.data.reserveCapacity(min(max(Int(response.expectedContentLength), 0), limit))
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let oversized = state.withLock { state -> Bool in
      guard data.count <= limit - state.data.count else { return true }
      state.data.append(data)
      return false
    }
    if oversized {
      gate.finish(.failure(URLError(.dataLengthExceedsMaximum)))
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    if let error {
      gate.finish(.failure(error))
      return
    }
    let (data, response) = state.withLock { ($0.data, $0.response) }
    guard let response else {
      gate.finish(.failure(URLError(.badServerResponse)))
      return
    }
    gate.finish(.success((data, response)))
  }
}
