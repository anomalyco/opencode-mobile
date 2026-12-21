import Foundation
import Synchronization

nonisolated extension TranscriptDragPayload {
  /// Shares one in-flight `AgentFileLoader.download` across concurrent item-provider
  /// representations (file, plain text, file URL) so they do not race on the cache path.
  /// Cancels the shared transfer only when the last waiter cancels.
  final class CoalescedAgentDownload: Sendable {
    private struct Waiter {
      let onProgress: @Sendable (Int64, Int64?) -> Void
      let continuation: CheckedContinuation<URL, Error>
    }

    private struct State {
      var taskID = UUID()
      var task: Task<Void, Never>?
      var waiters: [UUID: Waiter] = [:]
    }

    private let state = Mutex(State())
    private let request: URLRequest
    private let destination: URL
    private let server: OpenCodeServer
    private let transfer: FileTransfer?

    init(request: URLRequest, destination: URL, server: OpenCodeServer, transfer: FileTransfer?) {
      self.request = request
      self.destination = destination
      self.server = server
      self.transfer = transfer
    }

    func fetch(onProgress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }) async throws -> URL {
      let id = UUID()
      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          let started = state.withLock { state -> Bool in
            guard !Task.isCancelled else { return false }
            state.waiters[id] = Waiter(onProgress: onProgress, continuation: continuation)
            guard state.task == nil else { return true }
            let token = UUID()
            state.taskID = token
            state.task = Task.detached(priority: .userInitiated) { [self] in
              let result: Result<URL, Error>
              do {
                let url = try await TranscriptDragPayload.downloadAgentFile(
                  self.request,
                  to: self.destination,
                  server: self.server,
                  transfer: self.transfer
                ) { [weak self] received, expected in
                  let callbacks = self?.state.withLock { state -> [@Sendable (Int64, Int64?) -> Void] in
                    guard state.taskID == token else { return [] }
                    return state.waiters.values.map(\.onProgress)
                  } ?? []
                  for callback in callbacks { callback(received, expected) }
                }
                result = .success(url)
              } catch {
                result = .failure(error)
              }
              let finished = self.state.withLock { state -> [CheckedContinuation<URL, Error>] in
                guard state.taskID == token else { return [] }
                state.task = nil
                let continuations = state.waiters.values.map(\.continuation)
                state.waiters.removeAll()
                return continuations
              }
              for waiterContinuation in finished {
                waiterContinuation.resume(with: result)
              }
            }
            return true
          }
          if !started {
            continuation.resume(throwing: CancellationError())
          }
        }
      } onCancel: {
        let (continuation, taskToCancel) = state.withLock { state -> (CheckedContinuation<URL, Error>?, Task<Void, Never>?) in
          let waiter = state.waiters.removeValue(forKey: id)
          guard state.waiters.isEmpty, let task = state.task else { return (waiter?.continuation, nil) }
          state.task = nil
          state.taskID = UUID()
          return (waiter?.continuation, task)
        }
        taskToCancel?.cancel()
        continuation?.resume(throwing: CancellationError())
      }
    }
  }
}
