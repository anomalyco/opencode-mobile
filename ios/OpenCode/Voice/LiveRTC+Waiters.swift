import Foundation

nonisolated extension LiveRTCLocked {
  /// Registers `continuation` at `key` unless `closed` or `ready` is already
  /// true. Returns `true` when the caller should resume immediately without
  /// storing it, so a session finished mid-setup never leaks a waiter.
  func register(
    _ continuation: CheckedContinuation<Void, Never>,
    at key: WritableKeyPath<Value, CheckedContinuation<Void, Never>?>,
    unlessClosed closed: KeyPath<Value, Bool>,
    whenReady ready: KeyPath<Value, Bool>
  ) -> Bool {
    withLock { value in
      guard !value[keyPath: closed], !value[keyPath: ready] else { return true }
      value[keyPath: key] = continuation
      return false
    }
  }

  /// Registers `continuation` at `key` unless `closed` or `ready` is already
  /// true. Checks `closed` before `ready` and returns the immediate `Result`
  /// when the caller should resume without storing it.
  func register(
    _ continuation: CheckedContinuation<Void, any Error>,
    at key: WritableKeyPath<Value, CheckedContinuation<Void, any Error>?>,
    unlessClosed closed: KeyPath<Value, Bool>,
    failure: KeyPath<Value, (any Error)?>,
    whenReady ready: KeyPath<Value, Bool>
  ) -> Swift.Result<Void, any Error>? {
    withLock { value in
      if value[keyPath: closed] { return .failure(value[keyPath: failure] ?? CancellationError()) }
      if value[keyPath: ready] { return .success(()) }
      value[keyPath: key] = continuation
      return nil
    }
  }

  /// Latches `ready` to `true` and removes any waiting continuation in the
  /// same critical section, returning it so the caller resumes it outside the lock.
  func markReady<Waiter>(
    _ ready: WritableKeyPath<Value, Bool>,
    taking key: WritableKeyPath<Value, Waiter?>
  ) -> Waiter? {
    withLock { value in
      value[keyPath: ready] = true
      defer { value[keyPath: key] = nil }
      return value[keyPath: key]
    }
  }
}
