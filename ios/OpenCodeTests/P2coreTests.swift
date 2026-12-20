import ComposableArchitecture
import Foundation
import Security
import Sharing
import Synchronization
import Testing
import UIKit
@testable import OpenCode

@MainActor
struct P2coreTests {
  private nonisolated struct EncodeFailure: Error, Equatable {}

  private nonisolated struct UnencodableValue: Codable, Sendable {
    init() {}
    init(from _: any Decoder) throws { throw EncodeFailure() }
    func encode(to _: any Encoder) throws { throw EncodeFailure() }
  }

  // MARK: - KeychainStorage status & adopt

  @Test func inMemoryKeychainReadSetAndAdoptStatuses() {
    let store = KeychainStorage.inMemory()
    let other = KeychainStorage.inMemory()

    #expect(store.read(for: "missing") == .success(nil))
    #expect(store.data(for: "missing") == nil)

    let first = Data("first".utf8)
    let updated = Data("updated".utf8)
    #expect(store.set(first, for: "existing") == errSecSuccess)
    #expect(store.read(for: "existing") == .success(first))
    #expect(store.data(for: "existing") == first)

    #expect(store.set(updated, for: "existing") == errSecSuccess)
    #expect(store.read(for: "existing") == .success(updated))

    #expect(other.set(Data("older".utf8), for: "existing") == errSecSuccess)
    #expect(other.set(Data("carried".utf8), for: "copied") == errSecSuccess)

    store.adopt(["existing", "copied", "absent"], from: other)
    #expect(store.read(for: "existing") == .success(updated))
    #expect(store.read(for: "copied") == .success(Data("carried".utf8)))
    #expect(store.read(for: "absent") == .success(nil))
    #expect(other.read(for: "existing") == .success(Data("older".utf8)))

    store.remove("copied")
    #expect(store.read(for: "copied") == .success(nil))
  }

  @Test func keychainStorageSurfacesStatusErrorsAndKeychainKeyReportsThem() {
    let service = "ai.opencode.test.p2core.\(UUID().uuidString)"
    let key = "item"
    let failing = KeychainStorage.live(
      service: service,
      accessGroup: "0000000000.ai.opencode.test.unentitled"
    )
    defer { failing.remove(key) }

    let readResult = failing.read(for: key)
    switch readResult {
    case let .failure(.status(status)):
      #expect(status != errSecSuccess)
      #expect(status != errSecItemNotFound)
    case .success:
      Issue.record("Expected failing read status for unentitled access group, got success")
    }
    #expect(failing.data(for: key) == nil)

    let writeStatus = failing.set(Data("value".utf8), for: key)
    #expect(writeStatus != errSecSuccess)

    let keychainKey = withDependencies { $0.keychainStorage = failing } operation: {
      KeychainKey<String>(key)
    }

    let saveError = Mutex<(any Error)?>(nil)
    keychainKey.save("value", context: .userInitiated, continuation: SaveContinuation("P2coreTests.save") { result in
      if case let .failure(error) = result { saveError.withLock { $0 = error } }
    })
    let reported = saveError.withLock { $0 } as? KeychainStorageError
    #expect(reported == .status(writeStatus))

    let initialLoaded = loadValue(keychainKey, context: .initialValue("fallback"))
    #expect(initialLoaded == "fallback")
    let explicitLoaded = loadValue(keychainKey, context: .userInitiated)
    #expect(explicitLoaded == nil)
  }

  @Test func keychainKeyThrowsOnUnencodableValueAndFallsBackOnCorruptData() {
    let store = KeychainStorage.inMemory()
    let badKey = withDependencies { $0.keychainStorage = store } operation: {
      KeychainKey<UnencodableValue>("bad")
    }

    let encodeError = Mutex<(any Error)?>(nil)
    badKey.save(UnencodableValue(), context: .userInitiated, continuation: SaveContinuation("P2coreTests.encode") { result in
      if case let .failure(error) = result { encodeError.withLock { $0 = error } }
    })
    let caught = encodeError.withLock { $0 } as? EncodeFailure
    #expect(caught == EncodeFailure())
    #expect(store.read(for: "bad") == .success(nil))

    let stringKey = withDependencies { $0.keychainStorage = store } operation: {
      KeychainKey<String>("corrupt")
    }
    #expect(store.set(Data("not-json".utf8), for: "corrupt") == errSecSuccess)
    #expect(loadValue(stringKey, context: .initialValue("fallback")) == "fallback")
    #expect(loadValue(stringKey, context: .userInitiated) == nil)
  }

  // MARK: - KeychainStorage equality & KeychainKeyID

  @Test func keychainStorageAndKeyIDDistinguishAccessGroupAndThisDeviceOnly() {
    let service = "ai.opencode.test.equality"
    let base = KeychainStorage.live(service: service)
    let baseDuplicate = KeychainStorage.live(service: service, accessGroup: nil, thisDeviceOnly: false)
    let groupA = KeychainStorage.live(service: service, accessGroup: "group.a")
    let groupB = KeychainStorage.live(service: service, accessGroup: "group.b")
    let deviceOnly = KeychainStorage.live(service: service, thisDeviceOnly: true)
    let groupADeviceOnly = KeychainStorage.deviceOnly(service: service, accessGroup: "group.a")
    let groupADeviceOnlyLive = KeychainStorage.live(service: service, accessGroup: "group.a", thisDeviceOnly: true)
    let memoryA = KeychainStorage.inMemory()
    let memoryB = KeychainStorage.inMemory()

    #expect(base == baseDuplicate)
    #expect(base.hashValue == baseDuplicate.hashValue)
    #expect(groupADeviceOnly == groupADeviceOnlyLive)
    #expect(groupADeviceOnly.hashValue == groupADeviceOnlyLive.hashValue)

    let distinct = [base, groupA, groupB, deviceOnly, groupADeviceOnly, memoryA, memoryB]
    #expect(Set(distinct).count == distinct.count)

    let ids = distinct.map { store in
      withDependencies { $0.keychainStorage = store } operation: {
        KeychainKey<String>("shared-key").id
      }
    }
    #expect(Set(ids).count == distinct.count)
    #expect(KeychainKeyID(key: "shared-key", store: base) == KeychainKeyID(key: "shared-key", store: baseDuplicate))
    #expect(KeychainKeyID(key: "shared-key", store: base) != KeychainKeyID(key: "shared-key", store: groupA))
    #expect(KeychainKeyID(key: "shared-key", store: base) != KeychainKeyID(key: "shared-key", store: deviceOnly))
  }

  // MARK: - BackgroundTaskAssertion

  @Test func backgroundTaskAssertionReleaseAndDeinitAreSafeAndIdempotent() async {
    var assertion: BackgroundTaskAssertion? = BackgroundTaskAssertion(name: "P2coreTests.manual")
    assertion?.release()
    assertion?.release()
    assertion?.end()
    assertion = nil

    withDependencies { _ in } operation: {
      var scoped: BackgroundTaskAssertion? = BackgroundTaskAssertion(name: "P2coreTests.scoped")
      _ = scoped
      scoped = nil
    }

    let end = await BackgroundTaskClient.liveValue.begin("P2coreTests.live")
    end()
    end()
  }

  @Test func backgroundTaskAssertionExpirationEndsTaskBeforeQueuedOffMainRelease() async throws {
    let ended = LockIsolated<[UIBackgroundTaskIdentifier]>([])
    let taskID = UIBackgroundTaskIdentifier(rawValue: 7)
    var expiration: (@MainActor @Sendable () -> Void)?
    let assertion = BackgroundTaskAssertion(
      name: "P2coreTests.expireBeforeRelease",
      begin: { _, handler in
        expiration = handler
        return taskID
      },
      end: { id in ended.withValue { $0.append(id) } }
    )
    let expire = try #require(expiration)

    // Enqueue release from a background thread while the main thread stays busy.
    runOffMainSync { assertion.release() }
    #expect(ended.value.isEmpty)

    // Expiration runs before the queued block and must end the task synchronously.
    expire()
    #expect(ended.value == [taskID])

    // Draining the queued release block and calling end() must be no-ops.
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      DispatchQueue.main.async { continuation.resume() }
    }
    assertion.end()
    #expect(ended.value == [taskID])

    // Off-main deinit also ends on the main actor exactly once.
    let deinitID = UIBackgroundTaskIdentifier(rawValue: 9)
    let box = LockIsolated<BackgroundTaskAssertion?>(nil)
    do {
      let transient = BackgroundTaskAssertion(
        name: "P2coreTests.deinitOffMain",
        begin: { _, _ in deinitID },
        end: { id in ended.withValue { $0.append(id) } }
      )
      box.setValue(transient)
    }
    runOffMainSync {
      let dropped = box.withValue { current in
        defer { current = nil }
        return current
      }
      _ = dropped
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      DispatchQueue.main.async { continuation.resume() }
    }
    #expect(ended.value == [taskID, deinitID])
  }

  private nonisolated func runOffMainSync(_ body: @escaping @Sendable () -> Void) {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      body()
      done.signal()
    }
    done.wait()
  }

  private func loadValue<Value: Codable & Sendable>(
    _ key: KeychainKey<Value>,
    context: LoadContext<Value>
  ) -> Value? {
    let loaded = Mutex<Value?>(nil)
    key.load(context: context, continuation: LoadContinuation("P2coreTests.load") { result in
      if case let .success(value) = result { loaded.withLock { $0 = value } }
    })
    return loaded.withLock { $0 }
  }
}
