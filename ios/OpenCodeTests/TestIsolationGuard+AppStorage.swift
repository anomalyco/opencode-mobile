import ComposableArchitecture
@_spi(Internals) import Dependencies
import Foundation
import Sharing
import Synchronization

/// Where each Swift Testing test keeps its `@Shared(.appStorage)` values.
///
/// swift-sharing's `UserDefaults.inMemory` names its suite by a path in the
/// temporary directory. On iOS simulators `object(forKey:)` on such a suite
/// can return the value from before a write its domain already holds
/// (pointfreeco/swift-sharing#244), so a test that put a key back failed as
/// having leaked it. A suite with a plain name reads back what was written.
///
/// An emptied named suite still leaves its file in `Library/Preferences`, so
/// tests take turns over a fixed few. Each keeps one `UserDefaults` for the
/// whole process: swift-sharing reports a second object for the same suite.
nonisolated enum TestAppStorage {
  /// Tests between two uses of one suite, so work a finished test left
  /// running doesn't write into the next test's values.
  private static let count = 16

  struct Suite: Sendable {
    let name: String
    private let box: UncheckedSendable<UserDefaults>
    var defaults: UserDefaults { box.wrappedValue }

    fileprivate init(index: Int) {
      name = "opencode-tests.app-storage.\(index)"
      box = UncheckedSendable(UserDefaults(suiteName: name)!)
    }

    func clear() {
      defaults.removePersistentDomain(forName: name)
    }

    /// Fills the cache slot swift-sharing would fill for the current test,
    /// so a scope in the live context still reads the app's own defaults.
    func install() {
      // `prepareDependencies` refuses a slot that is already filled.
      DependencyValues._current.cachedValues.resetCache()
      prepareDependencies { $0.defaultAppStorage = defaults }
    }
  }

  private static let suites = (0..<count).map { Suite(index: $0) }
  private static let next = Mutex(0)

  /// The next suite in turn, emptied.
  static func take() -> Suite {
    let index = next.withLock { next in
      defer { next = (next + 1) % count }
      return next
    }
    let suite = suites[index]
    suite.clear()
    return suite
  }

  /// Whether `defaults` is one of these suites.
  static func owns(_ defaults: UserDefaults) -> Bool {
    suites.contains { $0.defaults === defaults }
  }
}
