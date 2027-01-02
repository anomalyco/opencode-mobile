import BloodP2PKit
import ComposableArchitecture
import Foundation
import Synchronization

/// Dependency client for OpenCode Link (`blood-p2p` pairing, relay registration,
/// WebSocket tunneling, and silent HTTP-to-P2P auto-upgrade backoff).
nonisolated struct P2pClient: Sendable {
  var isAvailable: @Sendable () -> Bool
  var publicKeyHex: @Sendable () async throws -> String
  var pair: @Sendable (_ code: String, _ relays: [String], _ deviceName: String) async throws -> EnrolledServer
  var register: @Sendable (_ server: OpenCodeServer) -> Void
  var openWebSocketTunnel: @Sendable (
    _ serverPubHex: String,
    _ relays: [String],
    _ pathAndQuery: String
  ) throws -> P2pWebSocketTunnelHandle
  var shouldAttemptUpgrade: @Sendable (_ serverID: String) -> Bool
  var recordUpgradeInFlight: @Sendable (_ serverID: String) -> Void
  var recordUpgradeFailure: @Sendable (_ serverID: String) -> Void
  var recordUpgradeSuccess: @Sendable (_ serverID: String) -> Void
  var recordUpgradeCancelled: @Sendable (_ serverID: String) -> Void = { _ in }
  var refreshNetwork: @Sendable (_ reconnectRelay: Bool) -> Void = { _ in }
}

/// In-memory auto-upgrade backoff tracker: 5m, 15m, 60m, capped at 6h.
nonisolated final class P2pUpgradeBackoff: Sendable {
  private static let delays: [TimeInterval] = [5 * 60, 15 * 60, 60 * 60, 6 * 60 * 60]

  private struct Entry: Sendable {
    var inFlight = false
    var failures = 0
    var nextAllowed: Date = .distantPast
  }

  private let entries = Mutex<[String: Entry]>([:])
  private let now: @Sendable () -> Date

  init(now: @escaping @Sendable () -> Date = { Date() }) {
    self.now = now
  }

  func shouldAttempt(_ serverID: String) -> Bool {
    let current = now()
    return entries.withLock { map in
      guard let entry = map[serverID] else { return true }
      return !entry.inFlight && current >= entry.nextAllowed
    }
  }

  func recordInFlight(_ serverID: String) {
    entries.withLock { map in
      var entry = map[serverID] ?? Entry()
      entry.inFlight = true
      map[serverID] = entry
    }
  }

  func recordFailure(_ serverID: String) {
    let current = now()
    entries.withLock { map in
      var entry = map[serverID] ?? Entry()
      entry.inFlight = false
      let idx = min(entry.failures, Self.delays.count - 1)
      entry.failures += 1
      entry.nextAllowed = current.addingTimeInterval(Self.delays[idx])
      map[serverID] = entry
    }
  }

  func recordSuccess(_ serverID: String) {
    entries.withLock { map in
      map.removeValue(forKey: serverID)
    }
  }

  func recordCancelled(_ serverID: String) {
    entries.withLock { map in
      guard var entry = map[serverID] else { return }
      entry.inFlight = false
      map[serverID] = entry
    }
  }
}

private nonisolated final class LiveP2pRuntime: Sendable {
  let pool = P2pPool()
  let identity = P2pIdentityStore.live()
  let backoff = P2pUpgradeBackoff()
  let workQueue = DispatchQueue(label: "ai.opencode.p2p.client", qos: .userInitiated, attributes: .concurrent)

  func register(_ server: OpenCodeServer) {
    guard let pub = server.effectiveP2PServerPub else { return }
    pool.registerRelays(serverPubHex: pub, relays: server.p2pRelays)
  }

  func openHTTPStream(serverPubHex: String, relays: [String] = [], timeout: TimeInterval = 15) throws -> P2pStream {
    let key = try P2pCrypto.hexDecodeExact(serverPubHex, count: 32)
    if !relays.isEmpty {
      pool.registerRelays(serverPubHex: serverPubHex, relays: relays)
    }
    guard let resolvedRelays = pool.relays(forServerPubHex: serverPubHex) else {
      throw P2pError.connectFailed("unregistered p2p peer")
    }
    let seed = try identity.loadOrCreateSeed()
    let target = P2pTarget(serverPub: key, relays: resolvedRelays, clientSeed: seed)
    return try pool.openHTTPStream(target: target, timeout: timeout)
  }

  func publicKeyHex() async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
      workQueue.async {
        do {
          let seed = try self.identity.loadOrCreateSeed()
          continuation.resume(returning: try P2pIdentity(seed: seed).publicKeyHex)
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  func pair(code: String, relays: [String], deviceName: String) async throws -> EnrolledServer {
    try await withCheckedThrowingContinuation { continuation in
      workQueue.async {
        do {
          let seed = try self.identity.loadOrCreateSeed()
          let enrolled = try self.pool.pairWithToken(
            code: code,
            relays: relays,
            clientSeed: seed,
            role: "client",
            name: deviceName,
            platform: "ios"
          )
          continuation.resume(returning: enrolled)
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }
}

nonisolated extension P2pClient: DependencyKey {
  private static let shared = LiveP2pRuntime()

  /// Used by `P2pURLProtocol` (which `URLSession` instantiates outside TCA's dependency graph).
  static func openLiveHTTPStream(serverPubHex: String, timeout: TimeInterval) throws -> P2pStream {
    try shared.openHTTPStream(serverPubHex: serverPubHex, timeout: timeout)
  }

  /// Registers a server's relays with the live pool from `RotatingPools`.
  static func registerLive(_ server: OpenCodeServer) {
    shared.register(server)
  }

  /// Refreshes network state on any already-bound live P2P endpoints.
  static func refreshLiveNetwork(reconnectRelay: Bool = false) {
    shared.pool.refreshNetwork(reconnectRelay: reconnectRelay)
  }

  static let liveValue = Self(
    isAvailable: { P2pFFI.isAvailable() },
    publicKeyHex: { try await shared.publicKeyHex() },
    pair: { code, relays, deviceName in
      try await shared.pair(code: code, relays: relays, deviceName: deviceName)
    },
    register: { server in
      shared.register(server)
    },
    openWebSocketTunnel: { serverPubHex, relays, pathAndQuery in
      if !relays.isEmpty {
        shared.pool.registerRelays(serverPubHex: serverPubHex, relays: relays)
      }
      return try P2pWebSocketTunnel.start(serverPubHex: serverPubHex, pathAndQuery: pathAndQuery) {
        try shared.openHTTPStream(serverPubHex: serverPubHex, relays: relays, timeout: 15)
      }
    },
    shouldAttemptUpgrade: { shared.backoff.shouldAttempt($0) },
    recordUpgradeInFlight: { shared.backoff.recordInFlight($0) },
    recordUpgradeFailure: { shared.backoff.recordFailure($0) },
    recordUpgradeSuccess: { shared.backoff.recordSuccess($0) },
    recordUpgradeCancelled: { shared.backoff.recordCancelled($0) },
    refreshNetwork: { shared.pool.refreshNetwork(reconnectRelay: $0) }
  )

  /// Inert by default so existing exhaustive `TestStore` tests never start P2P
  /// work or emit unexpected background auto-upgrade actions.
  static let testValue = Self(
    isAvailable: { false },
    publicKeyHex: { throw P2pError.libraryUnavailable("disabled in tests") },
    pair: { _, _, _ in throw P2pError.libraryUnavailable("disabled in tests") },
    register: { _ in },
    openWebSocketTunnel: { _, _, _ in throw P2pError.libraryUnavailable("disabled in tests") },
    shouldAttemptUpgrade: { _ in false },
    recordUpgradeInFlight: { _ in },
    recordUpgradeFailure: { _ in },
    recordUpgradeSuccess: { _ in }
  )
}

nonisolated extension DependencyValues {
  var p2pClient: P2pClient {
    get { self[P2pClient.self] }
    set { self[P2pClient.self] = newValue }
  }
}
