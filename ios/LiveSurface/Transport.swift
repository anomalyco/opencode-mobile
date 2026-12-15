import CryptoKit
import Foundation
import Security

struct Offer: Codable, Identifiable {
  let id: String
  let label: String
}

struct Pairing: Codable {
  let origin: String
  let fingerprint: String
  let password: String
}

// The bootstrap file arrives over the paired USB device channel, never via the network being authenticated.
nonisolated final class PinnedServer: NSObject, URLSessionTaskDelegate {
  let pin: String
  init(_ pin: String) { self.pin = pin }

  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler:
      @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
      let trust = challenge.protectionSpace.serverTrust,
      let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
      Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)).base64EncodedString() == pin
    else {
      completionHandler(.cancelAuthenticationChallenge, nil)
      return
    }
    completionHandler(.useCredential, URLCredential(trust: trust))
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

extension Pairing {
  func connect() throws -> (URLSession, URL) {
    guard let url = URL(string: origin), url.scheme == "https", url.host != nil,
      url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
      url.path.isEmpty
    else { throw URLError(.badURL) }
    let config = URLSessionConfiguration.ephemeral
    config.urlCredentialStorage = nil
    config.httpCookieStorage = nil
    config.urlCache = nil
    config.timeoutIntervalForRequest = 12
    let session = URLSession(
      configuration: config, delegate: PinnedServer(fingerprint), delegateQueue: nil)
    return (session, url)
  }

  func request(_ url: URL, id: String?) -> URLRequest {
    var req = URLRequest(
      url: url.appending(path: "api/experimental/surface/" + (id == nil ? "list" : "ticket")))
    req.httpMethod = "POST"
    req.setValue(
      "Basic " + Data(("opencode:" + password).utf8).base64EncodedString(),
      forHTTPHeaderField: "Authorization")
    req.setValue(id, forHTTPHeaderField: "x-surface-id")
    req.setValue("pointer,keyboard,wheel,resize", forHTTPHeaderField: "x-surface-input")
    return req
  }

  func stream(_ session: URLSession, request: URLRequest, data: Data) throws
    -> URLSessionWebSocketTask
  {
    let ticket = try JSONDecoder().decode([String: String].self, from: data)
    guard let token = ticket["ticket"] else { throw URLError(.badServerResponse) }
    var req = request
    req.url = URL(string: "wss" + origin.dropFirst(5) + "/api/experimental/surface/connect")
    req.httpMethod = "GET"
    req.setValue("surface.v1, " + token, forHTTPHeaderField: "Sec-WebSocket-Protocol")
    let ws = session.webSocketTask(with: req)
    ws.maximumMessageSize = 4 * 1024 * 1024 + 8
    return ws
  }
}
