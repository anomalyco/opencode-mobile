import Dependencies
import Synchronization
import UIKit

/// Asks for time to finish work started in the foreground once the app
/// leaves it, such as Stop's request, which people tap right before locking
/// the phone.
nonisolated struct BackgroundTaskClient: Sendable {
  /// Begins an assertion named `name`; the returned closure ends it.
  var begin: @Sendable (_ name: String) async -> @Sendable () -> Void
}

nonisolated extension BackgroundTaskClient: DependencyKey {
  static let liveValue = BackgroundTaskClient { name in
    let task = await MainActor.run { BackgroundTaskAssertion(name: name) }
    return { task.release() }
  }
  static let testValue = BackgroundTaskClient { _ in {} }
}

nonisolated extension DependencyValues {
  var backgroundTask: BackgroundTaskClient {
    get { self[BackgroundTaskClient.self] }
    set { self[BackgroundTaskClient.self] = newValue }
  }
}

@MainActor
final class BackgroundTaskAssertion {
  private let token: Token

  nonisolated deinit { release() }  // swiftlang/swift#88036; see ConnectionMonitor

  convenience init(name: String) {
    self.init(
      name: name,
      begin: { name, expiration in
        UIApplication.shared.beginBackgroundTask(withName: name) {
          MainActor.assumeIsolated { expiration() }
        }
      },
      end: { UIApplication.shared.endBackgroundTask($0) }
    )
  }

  init(
    name: String,
    begin: (_ name: String, _ expirationHandler: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier,
    end: @escaping @MainActor @Sendable (UIBackgroundTaskIdentifier) -> Void
  ) {
    let token = Token(end: end)
    self.token = token
    let id = begin(name) {
      token.finish()
    }
    token.set(id)
  }

  func end() {
    token.finish()
  }

  nonisolated func release() {
    let token = self.token
    if Thread.isMainThread {
      MainActor.assumeIsolated { token.finish() }
    } else {
      DispatchQueue.main.async { token.finish() }
    }
  }
}

nonisolated private final class Token: Sendable {
  private let id = Mutex<UIBackgroundTaskIdentifier>(.invalid)
  private let end: @MainActor @Sendable (UIBackgroundTaskIdentifier) -> Void

  init(end: @escaping @MainActor @Sendable (UIBackgroundTaskIdentifier) -> Void) {
    self.end = end
  }

  func set(_ value: UIBackgroundTaskIdentifier) {
    id.withLock { $0 = value }
  }

  @MainActor
  func finish() {
    let current = id.withLock { current in
      defer { current = .invalid }
      return current
    }
    guard current != .invalid else { return }
    end(current)
  }
}
