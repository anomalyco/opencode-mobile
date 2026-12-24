import CryptoKit
import Dependencies
import Foundation
import Synchronization

/// An original on its way. What arrived before a cut stays, and the next attempt asks only for the rest.
nonisolated final class BlobDownload: NSObject, URLSessionDataDelegate, Sendable {
  private struct State {
    var held = Data()
    var takesBody = false
    /// The server sent another part than the one asked for.
    var isMisplaced = false
    var response: HTTPURLResponse?
    var continuation: CheckedContinuation<HTTPURLResponse, any Error>?
  }
  private let state = Mutex(State())

  var held: Data { state.withLock { $0.held } }

  /// One connection. Returns the answer once its body is in `held`.
  private func attempt(_ request: URLRequest, hash: String, in session: URLSession) async throws -> HTTPURLResponse {
    var request = request
    let count = held.count
    if count > 0 {
      request.setValue("bytes=\(count)-", forHTTPHeaderField: "Range")
      request.setValue("\"\(hash)\"", forHTTPHeaderField: "If-Range")
    }
    let task = session.dataTask(with: request)
    task.delegate = self
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        state.withLock {
          $0.continuation = continuation
          $0.response = nil
          $0.takesBody = false
          $0.isMisplaced = false
        }
        task.resume()
      }
    } onCancel: {
      task.cancel()
    }
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let response = response as? HTTPURLResponse
    state.withLock { state in
      state.response = response
      switch response?.statusCode {
      case 200:
        state.held = Data()
        state.takesBody = true
      case 206:
        state.takesBody = response?.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(state.held.count)-") == true
        state.isMisplaced = !state.takesBody
      default: break
      }
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let isTooLong = state.withLock { state in
      guard state.takesBody else { return false }
      state.held.append(data)
      return state.held.count > MediaReferenceLoader.maxBlobBytes
    }
    if isTooLong { dataTask.cancel() }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    let (continuation, response) = state.withLock { state in
      defer { state.continuation = nil }
      return (state.continuation, state.response)
    }
    if let error { continuation?.resume(throwing: error) }
    else if let response { continuation?.resume(returning: response) }
    else { continuation?.resume(throwing: URLError(.badServerResponse)) }
  }

  /// All of the blob. Its name says what its bytes must be.
  func bytes(server: OpenCodeServer, hash: String) async throws(OpenCodeClientError) -> Data {
    @Dependency(\.serverLink) var link
    @Dependency(\.openCodeTransport) var sessions
    let contact = server.persistenceID
    guard let request = MediaReferenceResolver.originalRequest(server: link.resolve(server), hash: hash), let url = request.url else {
      throw OpenCodeClientError(message: "Enter a valid HTTP or HTTPS server URL.")
    }
    return try await NetworkRetry.run(
      NetworkRetry.currentPolicy, idempotency: .idempotent, label: "GET /api/experimental/media/\(hash.prefix(12))",
      reachable: { await ServerContact.shared.next(from: contact) }
    ) { _ throws(OpenCodeClientError) in
      do {
        var response = try await attempt(request, hash: hash, in: sessions.media)
        if response.statusCode == 416 || state.withLock({ $0.isMisplaced }) {
          state.withLock { $0.held = Data() }
          response = try await attempt(request, hash: hash, in: sessions.media)
        }
        ServerContact.shared.heard(from: contact, at: response.url)
        guard response.statusCode == 200 || response.statusCode == 206 else {
          throw OpenCodeClientError(
            message: "The server returned HTTP \(response.statusCode).", statusCode: response.statusCode,
            retryAfter: OpenCodeClientError.retryAfter(response.value(forHTTPHeaderField: "Retry-After")))
        }
      } catch let error as OpenCodeClientError {
        throw error
      } catch {
        var failure = TransportFailure(error, requestURL: url, contact: .shared).map(OpenCodeClientError.unreachable)
          ?? OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
        failure.urlErrorCode = (error as? URLError)?.errorCode
        throw failure
      }
      let data = held
      guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == hash else {
        state.withLock { $0.held = Data() }
        throw OpenCodeClientError(message: "The image arrived damaged.")
      }
      return data
    }
  }
}
