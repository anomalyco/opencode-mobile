import CryptoKit
import Foundation

/// Remote server coordinates + client identity seed for an `opencode-http/1` P2P connection.
public struct P2pTarget: Sendable, Equatable, Hashable {
    public let serverPub: [UInt8]
    public let relays: [String]
    public let clientSeed: [UInt8]

    public init(serverPub: [UInt8], relays: [String], clientSeed: [UInt8]) {
        self.serverPub = serverPub
        self.relays = relays
        self.clientSeed = clientSeed
    }

    public var serverPubHex: String { P2pCrypto.hexEncode(serverPub) }
}

/// Connection pool managing shared `P2pEndpoint` instances per `clientSeed`:
/// - Overlapping relay sets share one `P2pEndpoint` so pairing and HTTP never trigger `duplicate_login`.
/// - Disjoint custom relay sets bind separate `P2pEndpoint` instances.
/// - Concurrent `opencode-http/1` dials to the same `(clientSeed, serverPub)` are coalesced.
/// - Also stores a `serverPubHex -> [String]` relay registry for `URLProtocol` lookups.
public final class P2pPool: @unchecked Sendable {
    private struct ConnKey: Hashable {
        let clientPubHex: String
        let serverPubHex: String
    }

    private func clientKey(for seed: [UInt8]) throws -> String {
        let digest = Array(SHA256.hash(data: seed))
        lock.lock()
        if let cached = cachedClientKey, cached.seedHash == digest {
            lock.unlock()
            return cached.pubHex
        }
        lock.unlock()
        let pubHex = P2pCrypto.hexEncode(try P2pCrypto.ed25519PublicKey(seed: seed))
        lock.lock()
        cachedClientKey = (seedHash: digest, pubHex: pubHex)
        lock.unlock()
        return pubHex
    }

    private final class Gate<T: Sendable>: @unchecked Sendable {
        private let cond = NSCondition()
        private var result: Result<T, P2pError>?

        func resolve(_ res: Result<T, P2pError>) {
            cond.lock()
            result = res
            cond.broadcast()
            cond.unlock()
        }

        func wait(until deadline: Date?) -> Result<T, P2pError>? {
            cond.lock()
            defer { cond.unlock() }
            while result == nil {
                if let deadline {
                    if Date() >= deadline { return nil }
                    _ = cond.wait(until: deadline)
                } else {
                    cond.wait()
                }
            }
            return result
        }
    }

    private enum EndpointSlot {
        case binding(Gate<P2pEndpoint>)
        case ready(P2pEndpoint)
    }

    private struct EndpointEntry {
        var relays: [String]
        var slot: EndpointSlot
    }

    private enum ConnSlot {
        case connecting(Gate<P2pConn>)
        case connected(conn: P2pConn, endpoint: P2pEndpoint)
    }

    private let lock = NSLock()
    private var endpoints: [String: [EndpointEntry]] = [:]
    private var conns: [ConnKey: ConnSlot] = [:]
    private var relayRegistry: [String: [String]] = [:]
    private var cachedClientKey: (seedHash: [UInt8], pubHex: String)?

    public init() {}

    deinit {
        closeAll()
    }

    public static func normalizeRelays(_ relays: [String]) -> [String] {
        var out = [String]()
        for raw in relays {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !out.contains(trimmed) {
                out.append(trimmed)
            }
        }
        if out.isEmpty {
            out.append(P2pConstants.defaultRelayURL)
        }
        return out
    }

    public func registerRelays(serverPubHex: String, relays: [String]) {
        let key = serverPubHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (try? P2pCrypto.hexDecodeExact(key, count: 32)) != nil else { return }
        let cleaned = relays
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        lock.lock()
        if cleaned.isEmpty {
            if relayRegistry[key] == nil {
                relayRegistry[key] = [P2pConstants.defaultRelayURL]
            }
        } else {
            var existing = relayRegistry[key] ?? []
            for url in cleaned where !existing.contains(url) {
                existing.append(url)
            }
            relayRegistry[key] = existing
        }
        lock.unlock()
    }

    /// Returns registered relay URLs for `serverPubHex`, or `nil` if the peer has not been registered.
    public func relays(forServerPubHex serverPubHex: String) -> [String]? {
        let key = serverPubHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock()
        let stored = relayRegistry[key]
        lock.unlock()
        return stored
    }

    public func pairWithToken(
        code: String,
        relays: [String],
        clientSeed: [UInt8],
        role: String,
        name: String,
        platform: String
    ) throws -> EnrolledServer {
        let normalized = Self.normalizeRelays(relays)
        let clientPubHex = try clientKey(for: clientSeed)
        let (ep, existed) = try getOrBindEndpoint(clientSeed: clientSeed, clientPubHex: clientPubHex, relays: normalized)
        do {
            let enrolled = try P2pPairing.pairOnEndpoint(
                ep,
                code: code,
                relayList: normalized,
                role: role,
                name: name,
                platform: platform
            )
            if !ep.isUsable {
                evictEndpoint(clientPubHex: clientPubHex, target: ep)
            }
            registerRelays(serverPubHex: enrolled.serverPeerIDHex, relays: enrolled.relayURLs)
            return enrolled
        } catch {
            if !ep.isUsable {
                evictEndpoint(clientPubHex: clientPubHex, target: ep)
            } else if !existed {
                dropEndpointIfUnused(clientPubHex: clientPubHex, target: ep)
            }
            throw error
        }
    }

    public func getOrConnect(target: P2pTarget, timeout: TimeInterval = 15) throws -> P2pConn {
        let serverPubHex = target.serverPubHex
        guard relays(forServerPubHex: serverPubHex) != nil else {
            throw P2pError.connectFailed("unregistered p2p peer")
        }
        let clientPubHex = try clientKey(for: target.clientSeed)
        let key = ConnKey(clientPubHex: clientPubHex, serverPubHex: serverPubHex)
        let deadline = Date(timeIntervalSinceNow: max(0, timeout))

        while true {
            var waiter: Gate<P2pConn>?
            lock.lock()
            switch conns[key] {
            case let .connected(conn, _) where !conn.isClosed:
                lock.unlock()
                return conn
            case let .connecting(gate):
                waiter = gate
                lock.unlock()
            default:
                let gate = Gate<P2pConn>()
                conns[key] = .connecting(gate)
                lock.unlock()
                return try dialAndStore(key: key, target: target, gate: gate, deadline: deadline)
            }

            if let gate = waiter {
                guard let res = gate.wait(until: deadline) else {
                    throw P2pError.timeout("p2p connect")
                }
                switch res {
                case let .success(conn) where !conn.isClosed:
                    return conn
                case .success:
                    continue
                case let .failure(err):
                    throw err
                }
            }
        }
    }

    public func openHTTPStream(target: P2pTarget, timeout: TimeInterval = 15) throws -> P2pStream {
        let deadline = Date(timeIntervalSinceNow: max(0, timeout))
        let conn = try getOrConnect(target: target, timeout: timeout)
        do {
            return try conn.openStream()
        } catch let P2pError.closed(reason, retryable) {
            let clientPubHex = try clientKey(for: target.clientSeed)
            invalidateIfSame(key: ConnKey(clientPubHex: clientPubHex, serverPubHex: target.serverPubHex), stale: conn)
            switch reason {
            case .revoked, .policyDenied, .identityMismatch:
                throw P2pError.closed(reason: reason, retryable: retryable)
            default:
                break
            }
            let rem = deadline.timeIntervalSinceNow
            guard rem > 0 else { throw P2pError.timeout("p2p open_stream") }
            let fresh = try getOrConnect(target: target, timeout: rem)
            return try fresh.openStream()
        }
    }

    /// Refreshes local addresses, STUN, ICE, and relay backoff on all active endpoints.
    public func refreshNetwork(reconnectRelay: Bool = false) {
        lock.lock()
        let active = endpoints.values.flatMap { $0 }.compactMap { entry -> P2pEndpoint? in
            if case let .ready(ep) = entry.slot { return ep }
            return nil
        }
        lock.unlock()
        for ep in active { ep.refreshNetwork(reconnectRelay: reconnectRelay) }
    }

    public func closeAll() {
        lock.lock()
        let allConns = Array(conns.values)
        conns.removeAll()
        let allEntries = endpoints.values.flatMap { $0 }
        endpoints.removeAll()
        lock.unlock()

        for slot in allConns {
            if case let .connected(conn, _) = slot {
                conn.abort(reason: .shutdown)
            }
        }
        for entry in allEntries {
            if case let .ready(ep) = entry.slot {
                ep.shutdownWait(timeout: 0.2)
            }
        }
    }

    // MARK: - Private

    private static func relaysOverlap(_ a: [String], _ b: [String]) -> Bool {
        a.contains { b.contains($0) }
    }

    private func getOrBindEndpoint(clientSeed: [UInt8], clientPubHex: String, relays: [String]) throws -> (P2pEndpoint, Bool) {
        while true {
            var dead = [P2pEndpoint]()
            var waiter: (Gate<P2pEndpoint>, [String])?

            lock.lock()
            var entries = endpoints[clientPubHex] ?? []
            entries.removeAll { entry in
                if case let .ready(ep) = entry.slot, !ep.isUsable {
                    dead.append(ep)
                    return true
                }
                return false
            }

            if let idx = entries.firstIndex(where: { Self.relaysOverlap($0.relays, relays) }) {
                let safeRelays = relays.filter { url in
                    !entries.enumerated().contains { j, other in j != idx && other.relays.contains(url) }
                }
                for url in safeRelays where !entries[idx].relays.contains(url) {
                    entries[idx].relays.append(url)
                }
                let slot = entries[idx].slot
                endpoints[clientPubHex] = entries
                lock.unlock()

                for ep in dead { ep.shutdownWait(timeout: 0.2) }
                switch slot {
                case let .ready(ep):
                    ep.addRelays(safeRelays)
                    return (ep, true)
                case let .binding(gate):
                    waiter = (gate, safeRelays)
                }
            } else {
                let gate = Gate<P2pEndpoint>()
                entries.append(EndpointEntry(relays: relays, slot: .binding(gate)))
                endpoints[clientPubHex] = entries
                lock.unlock()

                for ep in dead { ep.shutdownWait(timeout: 0.2) }
                let ep = try bindAndStore(clientSeed: clientSeed, clientPubHex: clientPubHex, relays: relays, gate: gate)
                return (ep, false)
            }

            if let (gate, safeRelays) = waiter, let res = gate.wait(until: nil) {
                switch res {
                case let .success(ep) where ep.isUsable:
                    ep.addRelays(safeRelays)
                    return (ep, true)
                case .success:
                    continue
                case let .failure(err):
                    throw err
                }
            }
        }
    }

    private func bindAndStore(
        clientSeed: [UInt8],
        clientPubHex: String,
        relays: [String],
        gate: Gate<P2pEndpoint>
    ) throws -> P2pEndpoint {
        do {
            let ep = try P2pEndpoint.bind(clientSeed: clientSeed, relays: relays)
            var merged: [String]?
            lock.lock()
            if var entries = endpoints[clientPubHex],
               let idx = entries.firstIndex(where: {
                   if case let .binding(g) = $0.slot { return g === gate }
                   return false
               })
            {
                entries[idx].slot = .ready(ep)
                merged = entries[idx].relays
                endpoints[clientPubHex] = entries
            }
            lock.unlock()
            if let merged { ep.addRelays(merged) }
            gate.resolve(.success(ep))
            return ep
        } catch let err as P2pError {
            removeBindingGate(clientPubHex: clientPubHex, gate: gate)
            gate.resolve(.failure(err))
            throw err
        } catch {
            let wrapped = P2pError.connectFailed(error.localizedDescription)
            removeBindingGate(clientPubHex: clientPubHex, gate: gate)
            gate.resolve(.failure(wrapped))
            throw wrapped
        }
    }

    private func removeBindingGate(clientPubHex: String, gate: Gate<P2pEndpoint>) {
        lock.lock()
        if var entries = endpoints[clientPubHex] {
            entries.removeAll {
                if case let .binding(g) = $0.slot { return g === gate }
                return false
            }
            endpoints[clientPubHex] = entries.isEmpty ? nil : entries
        }
        lock.unlock()
    }

    private func evictEndpoint(clientPubHex: String, target: P2pEndpoint) {
        var removed: P2pEndpoint?
        lock.lock()
        if var entries = endpoints[clientPubHex],
           let idx = entries.firstIndex(where: {
               if case let .ready(ep) = $0.slot { return ep.sameEndpoint(target) }
               return false
           })
        {
            if case let .ready(ep) = entries.remove(at: idx).slot { removed = ep }
            endpoints[clientPubHex] = entries.isEmpty ? nil : entries
        }
        lock.unlock()
        removed?.shutdownWait(timeout: 0.2)
    }

    private func dropEndpointIfUnused(clientPubHex: String, target: P2pEndpoint) {
        var removed: P2pEndpoint?
        lock.lock()
        let hasConns = conns.contains { key, slot in
            switch slot {
            case let .connected(_, ep): return ep.sameEndpoint(target)
            case .connecting: return key.clientPubHex == clientPubHex
            }
        }
        if !hasConns,
           var entries = endpoints[clientPubHex],
           let idx = entries.firstIndex(where: {
               if case let .ready(ep) = $0.slot { return ep.sameEndpoint(target) }
               return false
           })
        {
            if case let .ready(ep) = entries.remove(at: idx).slot { removed = ep }
            endpoints[clientPubHex] = entries.isEmpty ? nil : entries
        }
        lock.unlock()
        removed?.shutdownWait(timeout: 0.2)
    }

    private func invalidateIfSame(key: ConnKey, stale: P2pConn) {
        lock.lock()
        if case let .connected(conn, _) = conns[key], conn === stale || conn.isClosed {
            conns.removeValue(forKey: key)
        }
        lock.unlock()
    }

    private func dialAndStore(
        key: ConnKey,
        target: P2pTarget,
        gate: Gate<P2pConn>,
        deadline: Date
    ) throws -> P2pConn {
        let rem = deadline.timeIntervalSinceNow
        guard rem > 0 else {
            let err = P2pError.timeout("p2p connect")
            finishDialError(key: key, gate: gate, error: err)
            throw err
        }
        let relays = Self.normalizeRelays(target.relays)
        let ep: P2pEndpoint
        do {
            ep = try getOrBindEndpoint(clientSeed: target.clientSeed, clientPubHex: key.clientPubHex, relays: relays).0
        } catch let err as P2pError {
            finishDialError(key: key, gate: gate, error: err)
            throw err
        }
        do {
            let conn = try ep.connect(serverPub: target.serverPub, protocolName: P2pConstants.httpALPN, timeout: rem)
            if !ep.isUsable {
                throw P2pError.connectFailed("p2p endpoint became unusable")
            }
            lock.lock()
            conns[key] = .connected(conn: conn, endpoint: ep)
            lock.unlock()
            gate.resolve(.success(conn))
            return conn
        } catch let err as P2pError {
            if !ep.isUsable { evictEndpoint(clientPubHex: key.clientPubHex, target: ep) }
            finishDialError(key: key, gate: gate, error: err)
            throw err
        }
    }

    private func finishDialError(key: ConnKey, gate: Gate<P2pConn>, error: P2pError) {
        lock.lock()
        if case let .connecting(g) = conns[key], g === gate {
            conns.removeValue(forKey: key)
        }
        lock.unlock()
        gate.resolve(.failure(error))
    }
}
