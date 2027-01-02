import BloodP2PKit
import Foundation
import Security
import Synchronization

/// Persistent, device-only 32-byte Ed25519 identity seed for OpenCode Link (`blood-p2p`).
nonisolated final class P2pIdentityStore: Sendable {
  static let key = "p2p-identity-seed"

  private let storage: KeychainStorage
  private let cached = Mutex<[UInt8]?>(nil)
  private let ioLock = NSLock()

  init(storage: KeychainStorage) {
    self.storage = storage
  }

  static func live() -> P2pIdentityStore {
    #if APP_STORE
    let store = KeychainStorage.deviceOnly(service: "ai.opencode.mobilecode.servers", accessGroup: nil)
    store.adopt([key], from: .deviceOnly(service: "dev.kitlangton.opencode.servers", accessGroup: nil))
    return P2pIdentityStore(storage: store)
    #else
    return P2pIdentityStore(
      storage: .deviceOnly(service: "dev.kitlangton.opencode.servers", accessGroup: nil)
    )
    #endif
  }

  static func inMemory() -> P2pIdentityStore {
    P2pIdentityStore(storage: .inMemory())
  }

  func loadOrCreateSeed() throws -> [UInt8] {
    if let existing = cached.withLock({ $0 }) {
      return existing
    }
    ioLock.lock()
    defer { ioLock.unlock() }
    if let existing = cached.withLock({ $0 }) {
      return existing
    }
    switch storage.read(for: Self.key) {
    case let .success(data?):
      if data.count == 32 {
        let bytes = Array(data)
        cached.withLock { $0 = bytes }
        return bytes
      }
      AppLog.network.error("p2p identity: unexpected stored seed length \(data.count)")
      throw P2pError.invalidArgument("invalid stored P2P identity seed")
    case .success(nil):
      let fresh = try P2pCrypto.randomBytes(count: 32)
      let status = storage.set(Data(fresh), for: Self.key)
      guard status == errSecSuccess else {
        AppLog.network.error("p2p identity: keychain save failed status=\(status)")
        throw P2pError.connectFailed("Couldn’t save device identity")
      }
      cached.withLock { $0 = fresh }
      return fresh
    case let .failure(error):
      AppLog.network.error("p2p identity: keychain read failed \(String(describing: error))")
      throw P2pError.connectFailed("Couldn’t read device identity")
    }
  }
}
