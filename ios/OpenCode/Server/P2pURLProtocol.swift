import BloodP2PKit
import Foundation
import Synchronization

/// Intercepts `http://<64-hex>.p2p/...` and `p2p://<64-hex>/...` requests and
/// executes them as HTTP/1.1 over a pooled `blood-p2p` `opencode-http/1` stream.
nonisolated final class P2pURLProtocol: URLProtocol, @unchecked Sendable {
  private static let queue = DispatchQueue(
    label: "ai.opencode.p2p.urlprotocol",
    qos: .userInitiated,
    attributes: .concurrent
  )

  private struct LoadState: Sendable {
    var stopped = false
    var stream: P2pStream?
  }

  private let state = Mutex(LoadState())

  /// Prepends `P2pURLProtocol` to `configuration.protocolClasses` if absent.
  static func install(on configuration: URLSessionConfiguration) {
    var classes = configuration.protocolClasses ?? []
    if !classes.contains(where: { $0 === P2pURLProtocol.self }) {
      classes.insert(P2pURLProtocol.self, at: 0)
      configuration.protocolClasses = classes
    }
  }

  static func serverPubHex(for url: URL) -> String? {
    if let parsed = parseP2pURL(url.absoluteString) {
      return parsed.hex
    }
    if let host = url.host, let parsed = parseP2pVirtualHost(host) {
      return parsed.hex
    }
    return nil
  }

  override class func canInit(with request: URLRequest) -> Bool {
    guard let url = request.url else { return false }
    return serverPubHex(for: url) != nil
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    guard let url = request.url, let pubHex = Self.serverPubHex(for: url) else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let req = request
    let virtualHost = "\(pubHex).p2p"
    let timeout = req.timeoutInterval > 0 ? req.timeoutInterval : 15
    let connectTimeout = min(max(timeout, 1), 30)

    Self.queue.async { [weak self] in
      guard let self else { return }
      if self.state.withLock({ $0.stopped }) { return }
      do {
        let stream = try P2pClient.openLiveHTTPStream(serverPubHex: pubHex, timeout: connectTimeout)
        let shouldRun = self.state.withLock { st -> Bool in
          if st.stopped { return false }
          st.stream = stream
          return true
        }
        guard shouldRun else {
          stream.reset(code: 0)
          return
        }

        try P2pHTTP1.perform(
          request: req,
          virtualHost: virtualHost,
          over: stream,
          readTimeout: timeout,
          onResponse: { [weak self] head in
            guard let self, !self.state.withLock({ $0.stopped }) else { return }
            let response = HTTPURLResponse(
              url: url,
              statusCode: head.statusCode,
              httpVersion: "HTTP/1.1",
              headerFields: head.headerDictionary
            ) ?? URLResponse(url: url, mimeType: nil, expectedContentLength: -1, textEncodingName: nil)
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowedInMemoryOnly)
          },
          onData: { [weak self] chunk in
            guard let self, !self.state.withLock({ $0.stopped }) else { return }
            self.client?.urlProtocol(self, didLoad: chunk)
          }
        )

        self.state.withLock { $0.stream = nil }
        if !self.state.withLock({ $0.stopped }) {
          self.client?.urlProtocolDidFinishLoading(self)
        }
      } catch {
        self.state.withLock { $0.stream = nil }
        if !self.state.withLock({ $0.stopped }) {
          self.client?.urlProtocol(self, didFailWithError: Self.mapError(error))
        }
      }
    }
  }

  override func stopLoading() {
    let active = state.withLock { st -> P2pStream? in
      st.stopped = true
      let s = st.stream
      st.stream = nil
      return s
    }
    active?.reset(code: 0)
  }

  static func mapError(_ error: any Error) -> URLError {
    guard let p2p = error as? P2pError else {
      return (error as? URLError) ?? URLError(.cannotConnectToHost)
    }
    switch p2p {
    case .timeout:
      return URLError(.timedOut)
    case .closed(reason: .revoked, _),
         .closed(reason: .policyDenied, _),
         .closed(reason: .identityMismatch, _):
      return URLError(.userAuthenticationRequired)
    case .closed, .streamReset:
      return URLError(.networkConnectionLost)
    case .libraryUnavailable, .abiMismatch, .invalidCode, .notFound,
         .relayUnavailable, .codeUnavailable, .pairFailed, .signal,
         .connectFailed, .invalidArgument:
      return URLError(.cannotConnectToHost)
    }
  }
}
