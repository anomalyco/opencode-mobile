import CryptoKit
import Dependencies
import Foundation
import Synchronization

/// An original on its way. What arrived before a cut stays, and the next attempt asks only for the rest.
nonisolated final class BlobDownload: NSObject, URLSessionDataDelegate, Sendable {
  private struct State {
    var held = Data()
    var takesBody = false
    /// The bounded body of a 404, to tell the server's own missing error from another 404.
    var errorBody = Data()
    var takesErrorBody = false
    /// More than `limit`: none of it is kept.
    var isTooLong = false
    /// The server sent another part than the one asked for.
    var isMisplaced = false
    var response: HTTPURLResponse?
    var activeTask: URLSessionDataTask?
    var continuation: CheckedContinuation<HTTPURLResponse, any Error>?

    mutating func refuse() {
      held = Data()
      takesBody = false
      isTooLong = true
    }
  }
  private let state = Mutex(State())
  private let limit: Int

  init(limit: Int = MediaReferenceLoader.maxBlobBytes) { self.limit = limit }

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
        // Claim the attempt under the lock, then touch URLSession outside it so a synchronous delegate call can't deadlock.
        let shouldResume = state.withLock {
          guard !Task.isCancelled else { return false }
          $0.continuation = continuation
          $0.activeTask = task
          $0.response = nil
          $0.takesBody = false
          $0.takesErrorBody = false
          $0.errorBody = Data()
          $0.isTooLong = false
          $0.isMisplaced = false
          return true
        }
        if shouldResume {
          task.resume()
        } else {
          task.cancel()
          continuation.resume(throwing: CancellationError())
        }
      }
    } onCancel: {
      // Resume here rather than waiting on URLSession: a task cancelled before it starts may never say that it ended.
      let continuation = state.withLock { state -> CheckedContinuation<HTTPURLResponse, any Error>? in
        guard state.activeTask === task else { return nil }
        defer {
          state.activeTask = nil
          state.continuation = nil
          state.takesBody = false
          state.takesErrorBody = false
        }
        return state.continuation
      }
      task.cancel()
      continuation?.resume(throwing: CancellationError())
    }
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let response = response as? HTTPURLResponse
    let shouldCancel = state.withLock { state in
      guard state.activeTask === dataTask else { return true }
      state.response = response
      switch response?.statusCode {
      case 200:
        state.held = Data()
        state.takesBody = true
      case 206:
        state.takesBody = response?.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(state.held.count)-") == true
        state.isMisplaced = !state.takesBody
      case 404:
        state.errorBody = Data()
        state.takesErrorBody = true
      default: break
      }
      let expected = max(0, response?.expectedContentLength ?? 0)
      if state.takesBody, Int64(state.held.count) > Int64(limit) || expected > Int64(limit) - Int64(state.held.count) {
        state.refuse()
      }
      return state.isTooLong
    }
    completionHandler(shouldCancel ? .cancel : .allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let shouldCancel = state.withLock { state -> Bool in
      guard state.activeTask === dataTask else { return false }
      if state.takesErrorBody {
        state.errorBody.append(data.prefix(max(0, AgentFileError.maxErrorBodyBytes - state.errorBody.count)))
        return state.errorBody.count >= AgentFileError.maxErrorBodyBytes
      }
      guard state.takesBody else { return false }
      if data.count > limit - state.held.count {
        state.refuse()
      } else {
        state.held.append(data)
      }
      return state.isTooLong
    }
    if shouldCancel { dataTask.cancel() }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    let (continuation, response, isTooLong) = state.withLock { state -> (CheckedContinuation<HTTPURLResponse, any Error>?, HTTPURLResponse?, Bool) in
      guard state.activeTask === task else { return (nil, nil, false) }
      defer {
        state.activeTask = nil
        state.continuation = nil
      }
      return (state.continuation, state.response, state.isTooLong)
    }
    if isTooLong { continuation?.resume(throwing: OpenCodeClientError(message: "The image is too large.")) }
    else if let response, response.statusCode == 404 { continuation?.resume(returning: response) }
    else if let error { continuation?.resume(throwing: error) }
    else if let response { continuation?.resume(returning: response) }
    else { continuation?.resume(throwing: URLError(.badServerResponse)) }
  }

  /// All of the blob, or nil when the server itself says it is gone. Its name says what its bytes must be.
  func bytes(server: OpenCodeServer, hash: String) async throws(OpenCodeClientError) -> Data? {
    @Dependency(\.serverLink) var link
    @Dependency(\.openCodeTransport) var sessions
    let contact = server.persistenceID
    return try await NetworkRetry.run(
      NetworkRetry.currentPolicy, idempotency: .idempotent, label: "GET /api/experimental/media/\(hash.prefix(12))",
      reachable: { await ServerContact.shared.next(from: contact) }
    ) { _ throws(OpenCodeClientError) -> Data? in
      let target = await link.route(server), sentAt = ContinuousClock.now
      guard let request = MediaReferenceResolver.originalRequest(server: target, hash: hash), let url = request.url else {
        throw OpenCodeClientError(message: "Enter a valid HTTP or HTTPS server URL.")
      }
      do {
        var response = try await attempt(request, hash: hash, in: sessions.media)
        if response.statusCode == 416 || state.withLock({ $0.isMisplaced }) {
          state.withLock { $0.held = Data() }
          response = try await attempt(request, hash: hash, in: sessions.media)
        }
        guard response.statusCode == 200 || response.statusCode == 206 else {
          if response.statusCode == 404,
             AgentFileError.isAuthoritativeNotFound(status: 404, body: state.withLock({ $0.errorBody })) {
            return nil
          }
          throw OpenCodeClientError(
            message: "The server returned HTTP \(response.statusCode).", statusCode: response.statusCode,
            retryAfter: OpenCodeClientError.retryAfter(response.value(forHTTPHeaderField: "Retry-After")))
        }
        ServerContact.shared.heard(from: contact, at: response.url)
      } catch let error as OpenCodeClientError {
        throw error
      } catch {
        throw link.unanswered(error, by: target, for: server, at: url, sentAt: sentAt)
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

nonisolated extension ServerLinkClient {
  /// A request to `target` that got no answer. The next try may find the server at another address.
  func unanswered(_ error: any Error, by target: OpenCodeServer, for server: OpenCodeServer, at url: URL, sentAt: ContinuousClock.Instant) -> OpenCodeClientError {
    let transport = TransportFailure(error, requestURL: url, contact: .shared)
    switch transport {
    case .notSent?: invalidate(server, target.url)
    case .interrupted?, .timedOut?: requestFailed(server, target.url, sentAt)
    case nil: break
    }
    var failure = transport.map(OpenCodeClientError.unreachable) ?? OpenCodeClientError(message: OpenCodeClientError.unreachableMessage)
    failure.urlErrorCode = (error as? URLError)?.errorCode
    return failure
  }
}
