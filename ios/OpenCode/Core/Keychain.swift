import Dependencies
import Foundation
import Security
import Sharing

// Server credentials are secrets, so they live in the keychain rather than a
// JSON file in Documents. Implementing `SharedKey` (instead of hand-rolling a
// store) keeps every call site as a plain `@Shared` property.

extension SharedKey {
  static func keychain<Value: Codable & Sendable>(_ key: String) -> Self
  where Self == KeychainKey<Value> {
    KeychainKey(key)
  }
}

nonisolated struct KeychainKey<Value: Codable & Sendable>: SharedKey {
  private let key: String
  private let store: KeychainStorage

  init(_ key: String) {
    @Dependency(\.keychainStorage) var keychainStorage
    self.key = key
    store = keychainStorage
  }

  var id: KeychainKeyID { KeychainKeyID(key: key, store: store) }

  func load(context: LoadContext<Value>, continuation: LoadContinuation<Value>) {
    let data: Data?
    switch store.read(for: key) {
    case let .success(stored):
      data = stored
    case let .failure(.status(status)):
      AppLog.app.error("Couldn’t read keychain item key=\(key) status=\(status)")
      data = nil
    }
    let decoded: Value?
    if let data {
      do {
        decoded = try JSONDecoder().decode(Value.self, from: data)
      } catch {
        let nsError = error as NSError
        AppLog.app.error("Couldn’t decode keychain item key=\(key) error=\(nsError.domain) \(nsError.code)")
        decoded = nil
      }
    } else {
      decoded = nil
    }
    continuation.resume(with: decoded, context: context)
  }

  func subscribe(
    context _: LoadContext<Value>,
    subscriber _: SharedSubscriber<Value>
  ) -> SharedSubscription {
    // Nothing else writes this keychain item, so there is nothing to observe.
    SharedSubscription {}
  }

  func save(_ value: Value, context _: SaveContext, continuation: SaveContinuation) {
    let data: Data
    do {
      data = try JSONEncoder().encode(value)
    } catch {
      let nsError = error as NSError
      AppLog.app.error("Couldn’t encode keychain item key=\(key) error=\(nsError.domain) \(nsError.code)")
      continuation.resume(throwing: error)
      return
    }
    let status = store.set(data, for: key)
    guard status == errSecSuccess else {
      AppLog.app.error("Couldn’t save keychain item key=\(key) status=\(status)")
      continuation.resume(throwing: KeychainStorageError.status(status))
      return
    }
    continuation.resume()
  }
}

nonisolated extension LoadContinuation {
  func resume(with decoded: Value?, context: LoadContext<Value>) {
    switch context {
    case let .initialValue(initialValue):
      resume(returning: decoded ?? initialValue)
    case .userInitiated:
      if let decoded {
        resume(returning: decoded)
      } else {
        resumeReturningInitialValue()
      }
    }
  }
}

nonisolated struct KeychainKeyID: Hashable, Sendable {
  let key: String
  let store: KeychainStorage
}

nonisolated private enum KeychainStorageKey: DependencyKey {
#if APP_STORE
  /// The App Store build's own item (docs/releasing.md#app-store-build). On first
  /// use it copies the servers and notification callbacks a TestFlight install
  /// saved under the earlier item, so installing over TestFlight keeps them
  /// paired. The earlier item stays where it is, for TestFlight builds.
  static let liveValue: KeychainStorage = {
    let store = KeychainStorage.live(service: "ai.opencode.mobilecode.servers")
    store.adopt(KeychainStorage.carriedFromTestFlight, from: .live(service: "dev.kitlangton.opencode.servers"))
    return store
  }()
#else
  static var liveValue: KeychainStorage { .live(service: "dev.kitlangton.opencode.servers") }
#endif
  static var testValue: KeychainStorage { .inMemory() }
}

nonisolated extension DependencyValues {
  var keychainStorage: KeychainStorage {
    get { self[KeychainStorageKey.self] }
    set { self[KeychainStorageKey.self] = newValue }
  }
}
