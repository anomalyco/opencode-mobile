import Darwin
import Foundation

/// Thread-safe one-shot reply box for bridging driver commands and callers.
final class OneShot<T: Sendable>: @unchecked Sendable {
    private let cond = NSCondition()
    private var value: T?

    func send(_ v: T) {
        cond.lock()
        if value == nil {
            value = v
            cond.broadcast()
        }
        cond.unlock()
    }

    func wait(timeout: TimeInterval? = nil) -> T? {
        cond.lock()
        defer { cond.unlock() }
        if let v = value { return v }
        if let timeout {
            let deadline = Date(timeIntervalSinceNow: max(0, timeout))
            while value == nil {
                if Date() >= deadline { return nil }
                if !cond.wait(until: deadline), value == nil, Date() >= deadline {
                    return nil
                }
            }
            return value
        }
        while value == nil {
            cond.wait()
        }
        return value
    }
}

enum DriverCmd: Sendable {
    case addRelays([String])
    case refreshNetwork(reconnectRelay: Bool)
    case stunResolved(ip: [UInt8], port: UInt16)
    case wsOpen(relayIdx: UInt32)
    case wsText(relayIdx: UInt32, bytes: [UInt8])
    case wsBin(relayIdx: UInt32, bytes: [UInt8])
    case wsClosed(relayIdx: UInt32, code: UInt16, reason: [UInt8])
    case pairStart(
        code: String,
        role: String,
        name: String,
        platform: String,
        timeoutMs: UInt64,
        reply: OneShot<Result<([UInt8], [UInt8]), P2pError>>
    )
    case pairCancel(reply: OneShot<Result<([UInt8], [UInt8]), P2pError>>)
    case dial(
        peerID: [UInt8],
        protocolName: String,
        timeoutMs: UInt64,
        endpointInner: EndpointInner,
        reply: OneShot<Result<P2pConn, P2pError>>
    )
    case cancelDial(reply: OneShot<Result<P2pConn, P2pError>>)
    case openStream(connID: UInt64, connLife: ConnLifetime, reply: OneShot<Result<P2pStream, P2pError>>)
    case flushTx(connID: UInt64)
    case rxConsumed(connID: UInt64, streamID: UInt16, bytes: UInt64)
    case closeStream(connID: UInt64, streamID: UInt16, evict: Bool)
    case resetStream(connID: UInt64, streamID: UInt16, code: UInt16, evict: Bool)
    case evictStream(connID: UInt64, streamID: UInt16)
    case closeConn(connID: UInt64, abortReason: CloseReason?, done: OneShot<Void>?)
    case describeConn(connID: UInt64, reply: OneShot<PathInfo?>)
    case shutdown(done: OneShot<Void>?)
}

final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ initial: Bool = false) { self.value = initial }

    func load() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func store(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func swap(_ newValue: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let prev = value
        value = newValue
        return prev
    }
}

final class CommandQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [DriverCmd] = []
    private var wakeWriteFD: Int32
    let wakeReadFD: Int32
    private var closed = false

    init() throws {
        var fds: [Int32] = [-1, -1]
        guard Darwin.pipe(&fds) == 0 else {
            throw P2pError.connectFailed("failed to create wake pipe")
        }
        for fd in fds {
            let flags = fcntl(fd, F_GETFL)
            if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        self.wakeReadFD = fds[0]
        self.wakeWriteFD = fds[1]
    }

    @discardableResult
    func send(_ cmd: DriverCmd) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        items.append(cmd)
        if wakeWriteFD >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(wakeWriteFD, &byte, 1)
        }
        return true
    }

    func drain() -> [DriverCmd] {
        var buf = [UInt8](repeating: 0, count: 64)
        while Darwin.read(wakeReadFD, &buf, buf.count) > 0 {}
        lock.lock()
        let out = items
        items.removeAll(keepingCapacity: true)
        lock.unlock()
        return out
    }

    func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        let wfd = wakeWriteFD
        wakeWriteFD = -1
        items.removeAll()
        lock.unlock()
        if wfd >= 0 { Darwin.close(wfd) }
        Darwin.close(wakeReadFD)
    }
}

final class EndpointInner: @unchecked Sendable {
    let queue: CommandQueue
    let publicKey: [UInt8]
    let peerID: [UInt8]
    let stopped: AtomicFlag
    let unusable: AtomicFlag

    init(
        queue: CommandQueue,
        publicKey: [UInt8],
        peerID: [UInt8] = [UInt8](repeating: 0, count: 32),
        stopped: AtomicFlag,
        unusable: AtomicFlag
    ) {
        self.queue = queue
        self.publicKey = publicKey
        self.peerID = peerID
        self.stopped = stopped
        self.unusable = unusable
    }

    deinit {
        queue.send(.shutdown(done: nil))
    }
}

final class ConnLifetime: @unchecked Sendable {
    let connID: UInt64
    let closed: AtomicFlag
    let queue: CommandQueue
    let endpoint: EndpointInner

    init(connID: UInt64, closed: AtomicFlag, queue: CommandQueue, endpoint: EndpointInner) {
        self.connID = connID
        self.closed = closed
        self.queue = queue
        self.endpoint = endpoint
    }

    deinit {
        if !closed.swap(true) {
            queue.send(.closeConn(connID: connID, abortReason: .localClose, done: nil))
        }
    }
}

/// Handle to an established `blood-p2p` connection.
public final class P2pConn: @unchecked Sendable {
    public let connID: UInt64
    /// Hashed v2 `peer_id` (32 bytes) of the remote server.
    public let serverPub: [UInt8]
    private let closed: AtomicFlag
    private let life: ConnLifetime

    init(connID: UInt64, serverPub: [UInt8], closed: AtomicFlag, life: ConnLifetime) {
        self.connID = connID
        self.serverPub = serverPub
        self.closed = closed
        self.life = life
    }

    public var isClosed: Bool { closed.load() }

    public func openStream(timeout: TimeInterval = 10) throws -> P2pStream {
        if closed.load() {
            throw P2pError.closed(reason: .localClose, retryable: true)
        }
        let reply = OneShot<Result<P2pStream, P2pError>>()
        guard life.queue.send(.openStream(connID: connID, connLife: life, reply: reply)) else {
            throw P2pError.closed(reason: .shutdown, retryable: true)
        }
        guard let res = reply.wait(timeout: timeout) else {
            throw P2pError.timeout("p2p open_stream")
        }
        return try res.get()
    }

    public func pathInfo(timeout: TimeInterval = 2) -> PathInfo? {
        if closed.load() { return nil }
        let reply = OneShot<PathInfo?>()
        guard life.queue.send(.describeConn(connID: connID, reply: reply)) else { return nil }
        return reply.wait(timeout: timeout) ?? nil
    }

    public func abort(reason: CloseReason) {
        if !closed.swap(true) {
            life.queue.send(.closeConn(connID: connID, abortReason: reason, done: nil))
        }
    }

    public func abortAndWait(reason: CloseReason, timeout: TimeInterval) {
        closed.store(true)
        let done = OneShot<Void>()
        if life.queue.send(.closeConn(connID: connID, abortReason: reason, done: done)) {
            _ = done.wait(timeout: timeout)
        }
    }
}

/// Thin Swift I/O driver over `libblood_p2p`'s sans-I/O `bp_ep_*` endpoint:
/// owns one dedicated 1 MB OS thread, UDPv4/v6 sockets, `URLSessionWebSocketTask`s,
/// non-blocking STUN DNS, local interface discovery, and a `CLOCK_MONOTONIC` timer.
public final class P2pEndpoint: @unchecked Sendable {
    private static let driverStackBytes = 1024 * 1024
    private let inner: EndpointInner

    private init(inner: EndpointInner) {
        self.inner = inner
    }

    /// Validates a `ws://` or `wss://` URL with a non-empty host before passing to
    /// `URLSession.webSocketTask(with:)` (which throws an ObjC exception otherwise).
    public static func validatedWebSocketURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss",
              let host = url.host,
              !host.isEmpty
        else { return nil }
        return url
    }

    public static func bind(
        clientSeed: [UInt8],
        relays: [String],
        stunAddr: String? = nil
    ) throws -> P2pEndpoint {
        try P2pFFI.verifyABI()
        guard clientSeed.count == 32 else {
            throw P2pError.invalidArgument("invalid Ed25519 seed length")
        }
        let queue = try CommandQueue()
        let stopped = AtomicFlag(false)
        let unusable = AtomicFlag(false)
        let boot = OneShot<Result<(publicKey: [UInt8], peerID: [UInt8]), P2pError>>()
        let effectiveStun = stunAddr ?? (relays.isEmpty ? nil : P2pConstants.defaultStunAddr)
        let seedCopy = clientSeed

        let thread = Thread {
            var seed = seedCopy
            defer { P2pCrypto.wipeBytes(&seed) }
            runDriver(
                seed: seed,
                relays: relays,
                stunAddr: effectiveStun,
                queue: queue,
                boot: boot,
                unusable: unusable
            )
            stopped.store(true)
            queue.close()
        }
        thread.name = "opencode-p2p-driver"
        thread.stackSize = driverStackBytes
        thread.start()

        guard let res = boot.wait(timeout: 10) else {
            queue.send(.shutdown(done: nil))
            throw P2pError.connectFailed("p2p driver timed out during startup")
        }
        let id = try res.get()
        return P2pEndpoint(inner: EndpointInner(
            queue: queue,
            publicKey: id.publicKey,
            peerID: id.peerID,
            stopped: stopped,
            unusable: unusable
        ))
    }

    public var publicKey: [UInt8] { inner.publicKey }
    public var peerID: [UInt8] { inner.peerID }
    public var isStopped: Bool { inner.stopped.load() }
    public var isUsable: Bool { !inner.stopped.load() && !inner.unusable.load() }

    func sameEndpoint(_ other: P2pEndpoint) -> Bool {
        inner === other.inner
    }

    public func addRelays(_ relays: [String]) {
        guard !relays.isEmpty, isUsable else { return }
        inner.queue.send(.addRelays(relays))
    }

    /// Re-discovers local addresses, re-probes STUN, restarts ICE on live connections,
    /// and resumes relay backoff (or bounces the active WS when `reconnectRelay` is true).
    public func refreshNetwork(reconnectRelay: Bool = false) {
        guard isUsable else { return }
        inner.queue.send(.refreshNetwork(reconnectRelay: reconnectRelay))
    }

    public func shutdownWait(timeout: TimeInterval) {
        let done = OneShot<Void>()
        if inner.queue.send(.shutdown(done: done)) {
            _ = done.wait(timeout: timeout)
        }
    }

    /// Runs `bp_ep_pair_start` and returns `(hostPeerID, enrollRespBody)`.
    public func pairWithToken(
        code: String,
        role: String,
        name: String,
        platform: String,
        timeout: TimeInterval = P2pPairing.defaultTimeout
    ) throws -> (hostPeerID: [UInt8], enrollRespBody: [UInt8]) {
        let timeoutMs = UInt64(max(1, ceil(timeout * 1000.0)))
        let reply = OneShot<Result<([UInt8], [UInt8]), P2pError>>()
        guard inner.queue.send(.pairStart(
            code: code,
            role: role,
            name: name,
            platform: platform,
            timeoutMs: timeoutMs,
            reply: reply
        )) else {
            throw P2pError.connectFailed("p2p driver stopped")
        }
        guard let res = reply.wait(timeout: timeout + 1.0) else {
            inner.queue.send(.pairCancel(reply: reply))
            throw P2pError.timeout("pairing")
        }
        return try res.get()
    }

    /// Dials or reuses a connection to the 32-byte hashed v2 `peer_id`.
    public func connect(serverPub peerID: [UInt8], protocolName: String, timeout: TimeInterval) throws -> P2pConn {
        guard peerID.count == 32 else {
            throw P2pError.invalidArgument("peerID must be 32 bytes")
        }
        let timeoutMs = UInt64(max(1, ceil(timeout * 1000.0)))
        let reply = OneShot<Result<P2pConn, P2pError>>()
        guard inner.queue.send(.dial(
            peerID: peerID,
            protocolName: protocolName,
            timeoutMs: timeoutMs,
            endpointInner: inner,
            reply: reply
        )) else {
            throw P2pError.connectFailed("p2p driver stopped")
        }
        guard let res = reply.wait(timeout: timeout + 0.5) else {
            inner.queue.send(.cancelDial(reply: reply))
            throw P2pError.timeout("p2p connect")
        }
        return try res.get()
    }
}

// MARK: - WebSocket delegate

private final class RelayWSDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let queue: CommandQueue
    private let lock = NSLock()
    private var taskToRelay: [Int: UInt32] = [:]

    init(queue: CommandQueue) {
        self.queue = queue
    }

    func register(taskID: Int, relayIdx: UInt32) {
        lock.lock()
        taskToRelay[taskID] = relayIdx
        lock.unlock()
    }

    func unregister(taskID: Int) {
        lock.lock()
        taskToRelay.removeValue(forKey: taskID)
        lock.unlock()
    }

    private func relayIdx(for taskID: Int) -> UInt32? {
        lock.lock()
        defer { lock.unlock() }
        return taskToRelay[taskID]
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        guard let idx = relayIdx(for: webSocketTask.taskIdentifier) else { return }
        queue.send(.wsOpen(relayIdx: idx))
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        guard let idx = relayIdx(for: webSocketTask.taskIdentifier) else { return }
        let raw = closeCode.rawValue
        let code = (raw >= 0 && raw <= 65535) ? UInt16(raw) : 1000
        queue.send(.wsClosed(relayIdx: idx, code: code, reason: reason.map { Array($0) } ?? []))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let idx = relayIdx(for: task.taskIdentifier) else { return }
        let msg = error?.localizedDescription ?? ""
        queue.send(.wsClosed(relayIdx: idx, code: error == nil ? 1000 : 1006, reason: Array(msg.utf8)))
    }
}

// MARK: - Driver

private final class ActiveConn {
    let connID: UInt64
    let peerID: [UInt8]
    let closed = AtomicFlag(false)
    var connected = false
    weak var activeLife: ConnLifetime?
    var pendingLife: ConnLifetime?
    var connectReplies: [OneShot<Result<P2pConn, P2pError>>] = []
    var streams: [UInt16: StreamShared] = [:]

    init(connID: UInt64, peerID: [UInt8], pendingLife: ConnLifetime?) {
        self.connID = connID
        self.peerID = peerID
        self.pendingLife = pendingLife
        self.activeLife = pendingLife
    }
}

private struct PendingPair {
    let reply: OneShot<Result<([UInt8], [UInt8]), P2pError>>
    var sawRelayAuthed: Bool
}

private let maxEngineConns: UInt32 = 64
private let defaultRxHighWaterBytes: UInt64 = 4 * 1024 * 1024
private let maxPollBufBytes = 16 * 1024 * 1024
private let dnsQueue = DispatchQueue(label: "ai.opencode.p2p.stun-dns", qos: .utility, attributes: .concurrent)

private func runDriver(
    seed: [UInt8],
    relays: [String],
    stunAddr: String?,
    queue: CommandQueue,
    boot: OneShot<Result<(publicKey: [UInt8], peerID: [UInt8]), P2pError>>,
    unusable: AtomicFlag
) {
    guard P2pFFI.ensureThreadEntered() else {
        boot.send(.failure(.libraryUnavailable("blood_p2p_thread_enter failed")))
        return
    }
    let udp4: (fd: Int32, port: UInt16)
    do {
        udp4 = try bindUdp4()
    } catch let err as P2pError {
        boot.send(.failure(err))
        return
    } catch {
        boot.send(.failure(.connectFailed(error.localizedDescription)))
        return
    }
    let udp6 = bindUdp6()

    var randSeed: [UInt8]
    do {
        randSeed = try P2pCrypto.randomBytes(count: 32)
    } catch {
        Darwin.close(udp4.fd)
        if let udp6 { Darwin.close(udp6.fd) }
        boot.send(.failure(.connectFailed("failed to obtain OS entropy")))
        return
    }
    let cfgTLV = (try? P2pCodec.encodeEndpointConfig(EndpointConfig(maxConns: maxEngineConns))) ?? []
    let nowNs = P2pFFI.nowMonoNs()
    let ep = P2pFFI.epNew(
        ed25519Seed: seed,
        randSeed: randSeed,
        cfgTLV: cfgTLV,
        nowSecs: P2pFFI.nowUnixSecs(),
        nowNs: nowNs
    )
    P2pCrypto.wipeBytes(&randSeed)
    guard ep != 0 else {
        Darwin.close(udp4.fd)
        if let udp6 { Darwin.close(udp6.fd) }
        boot.send(.failure(.connectFailed("bp_ep_new failed")))
        return
    }

    var idBuf = [UInt8](repeating: 0, count: P2pFFI.identityLen)
    guard P2pFFI.epIdentity(ep, out: &idBuf) == Int32(P2pFFI.identityLen) else {
        P2pFFI.epFree(ep)
        Darwin.close(udp4.fd)
        if let udp6 { Darwin.close(udp6.fd) }
        boot.send(.failure(.connectFailed("bp_ep_identity failed")))
        return
    }

    let driver = EndpointDriver(
        ep: ep,
        udp4FD: udp4.fd,
        udp4Port: udp4.port,
        udp6FD: udp6?.fd ?? -1,
        udp6Port: udp6?.port ?? 0,
        stunHostPort: stunAddr,
        queue: queue,
        unusable: unusable
    )
    driver.configureInitial(relays: relays)
    boot.send(.success((Array(idBuf[0..<32]), Array(idBuf[32..<64]))))
    driver.run()
}

private final class EndpointDriver {
    private let ep: UInt64
    private let udp4FD: Int32
    private let udp4Port: UInt16
    private let udp6FD: Int32
    private let udp6Port: UInt16
    private let stunHostPort: String?
    private let queue: CommandQueue
    private let unusable: AtomicFlag

    private let wsDelegate: RelayWSDelegate
    private let wsSession: URLSession
    private var sockets: [UInt32: URLSessionWebSocketTask] = [:]

    private var relays: [String] = []
    private var stunResolved: P2pSocketAddr?
    private var relayState: RelayState = .offline
    private var conns: [UInt64: ActiveConn] = [:]
    private var pairOps: [UInt64: PendingPair] = [:]
    private var nextDeadlineNs: UInt64 = P2pFFI.noDeadline
    private var pollBuf = [UInt8](repeating: 0, count: 256 * 1024)
    private var udpBuf = [UInt8](repeating: 0, count: 65_536)
    private var shouldStop = false
    private var shutdownDone: [OneShot<Void>] = []

    init(
        ep: UInt64,
        udp4FD: Int32,
        udp4Port: UInt16,
        udp6FD: Int32,
        udp6Port: UInt16,
        stunHostPort: String?,
        queue: CommandQueue,
        unusable: AtomicFlag
    ) {
        self.ep = ep
        self.udp4FD = udp4FD
        self.udp4Port = udp4Port
        self.udp6FD = udp6FD
        self.udp6Port = udp6Port
        self.stunHostPort = stunHostPort
        self.queue = queue
        self.unusable = unusable

        let delegate = RelayWSDelegate(queue: queue)
        self.wsDelegate = delegate
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 15
        self.wsSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    func configureInitial(relays initial: [String]) {
        pushLocalAddrs(nowNs: P2pFFI.nowMonoNs())
        kickStunDNS()
        mergeRelays(initial)
        drainPoll()
    }

    func run() {
        defer { teardown() }
        while !shouldStop {
            for cmd in queue.drain() {
                handleCmd(cmd)
                if shouldStop { break }
            }
            if shouldStop { break }

            readUdp4()
            if udp6FD >= 0 { readUdp6() }

            let nowNs = P2pFFI.nowMonoNs()
            if nextDeadlineNs != P2pFFI.noDeadline && nowNs >= nextDeadlineNs {
                P2pFFI.epTick(ep, nowNs: nowNs)
            }

            var rounds = 0
            while rounds < 8 {
                let flushed = flushAllTx()
                let polled = drainPoll()
                if !flushed && !polled { break }
                rounds += 1
            }
            if shouldStop { break }

            waitForIO()
        }
    }

    private func teardown() {
        for (_, task) in sockets {
            wsDelegate.unregister(taskID: task.taskIdentifier)
            task.cancel(with: .normalClosure, reason: nil)
        }
        sockets.removeAll()
        wsSession.invalidateAndCancel()

        for (_, op) in pairOps {
            op.reply.send(.failure(.connectFailed("p2p endpoint closed")))
        }
        pairOps.removeAll()

        for (_, conn) in conns {
            conn.closed.store(true)
            for r in conn.connectReplies {
                r.send(.failure(.closed(reason: .shutdown, retryable: true)))
            }
            for s in conn.streams.values {
                s.markConnClosed(reason: .shutdown, retryable: true)
            }
        }
        conns.removeAll()

        P2pFFI.epFree(ep)
        Darwin.close(udp4FD)
        if udp6FD >= 0 { Darwin.close(udp6FD) }
        for done in shutdownDone { done.send(()) }
        shutdownDone.removeAll()
    }

    private func pushLocalAddrs(nowNs: UInt64) {
        var addrs = [P2pSocketAddr]()
        if udp4Port > 0 {
            for ip in discoverLocalV4() { addrs.append(.v4(ip: ip, port: udp4Port)) }
        }
        if udp6FD >= 0, udp6Port > 0 {
            for ip in discoverLocalV6() { addrs.append(.v6(ip: ip, port: udp6Port)) }
        }
        let packed = P2pCodec.encodeSockAddrs(addrs)
        let stunBytes = stunResolved.map(P2pCodec.encodeSockAddr) ?? []
        P2pFFI.epSetLocalAddrs(ep, addrs: packed, stunAddr: stunBytes, nowNs: nowNs)
    }

    private func kickStunDNS() {
        guard let addr = stunHostPort, !addr.isEmpty else { return }
        let q = queue
        dnsQueue.async {
            if let (ip, port) = resolveStunV4(addr) {
                q.send(.stunResolved(ip: ip, port: port))
            }
        }
    }

    private func mergeRelays(_ incoming: [String]) {
        let prev = relays
        for raw in incoming {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard P2pEndpoint.validatedWebSocketURL(trimmed) != nil else { continue }
            if !relays.contains(trimmed), relays.count < P2pCodec.maxRelayURLs {
                relays.append(trimmed)
            }
        }
        guard relays != prev, let packed = try? P2pCodec.encodeRelayURLs(relays) else {
            relays = prev
            return
        }
        if P2pFFI.epSetRelays(ep, packedURLs: packed, nowNs: P2pFFI.nowMonoNs()) != P2pFFI.ok {
            relays = prev
        }
    }

    private func handleCmd(_ cmd: DriverCmd) {
        let nowNs = P2pFFI.nowMonoNs()
        switch cmd {
        case let .addRelays(urls):
            mergeRelays(urls)
        case let .refreshNetwork(reconnectRelay):
            pushLocalAddrs(nowNs: nowNs)
            kickStunDNS()
            P2pFFI.epRefreshNetwork(ep, reconnectRelay: reconnectRelay, nowNs: nowNs)
        case let .stunResolved(ip, port):
            stunResolved = .v4(ip: ip, port: port)
            pushLocalAddrs(nowNs: nowNs)
        case let .wsOpen(relayIdx):
            P2pFFI.epOnWsOpen(ep, relayIdx: relayIdx, nowNs: nowNs)
        case let .wsText(relayIdx, bytes):
            P2pFFI.epOnWsText(ep, relayIdx: relayIdx, text: bytes, nowNs: nowNs)
        case let .wsBin(relayIdx, bytes):
            P2pFFI.epOnWsBin(ep, relayIdx: relayIdx, data: bytes, nowNs: nowNs)
        case let .wsClosed(relayIdx, code, reason):
            if let task = sockets.removeValue(forKey: relayIdx) {
                wsDelegate.unregister(taskID: task.taskIdentifier)
            }
            P2pFFI.epOnWsClosed(ep, relayIdx: relayIdx, code: code, reason: reason, nowNs: nowNs)
        case let .pairStart(code, role, name, platform, timeoutMs, reply):
            let (rc, opID) = P2pFFI.epPairStart(
                ep,
                token: Array(code.utf8),
                role: Array(role.utf8),
                name: Array(name.utf8),
                platform: Array(platform.utf8),
                timeoutMs: timeoutMs,
                nowSecs: P2pFFI.nowUnixSecs(),
                nowNs: nowNs
            )
            if rc == P2pFFI.ok {
                pairOps[opID] = PendingPair(reply: reply, sawRelayAuthed: relayState == .authed)
            } else if rc == P2pFFI.errInvalidFormat {
                reply.send(.failure(.invalidCode("not a canonical 22-character pairing token")))
            } else if rc == P2pFFI.errBadState {
                reply.send(.failure(.relayUnavailable("relay unavailable")))
            } else {
                reply.send(.failure(.pairFailed("bp_ep_pair_start failed (\(rc))")))
            }
        case let .pairCancel(reply):
            if let (opID, _) = pairOps.first(where: { $0.value.reply === reply }) {
                pairOps.removeValue(forKey: opID)
                P2pFFI.epPairCancel(ep, opID: opID, nowNs: nowNs)
            }
        case let .dial(peerID, protocolName, timeoutMs, endpointInner, reply):
            let cfg = (try? P2pCodec.encodeConnConfig(ConnConfig(
                maxStreamRxBytes: defaultRxHighWaterBytes,
                manualRxCredit: true
            ))) ?? []
            let (rc, connID) = P2pFFI.epConnect(
                ep,
                peerID: peerID,
                protocolName: Array(protocolName.utf8),
                cfgTLV: cfg,
                timeoutMs: timeoutMs,
                nowSecs: P2pFFI.nowUnixSecs(),
                nowNs: nowNs
            )
            if rc == P2pFFI.alreadyConnected {
                let entry = conns[connID] ?? ActiveConn(connID: connID, peerID: peerID, pendingLife: nil)
                entry.connected = true
                conns[connID] = entry
                let life = entry.activeLife ?? ConnLifetime(
                    connID: connID, closed: entry.closed, queue: queue, endpoint: endpointInner
                )
                entry.activeLife = life
                reply.send(.success(P2pConn(connID: connID, serverPub: peerID, closed: entry.closed, life: life)))
            } else if rc == P2pFFI.ok {
                if let existing = conns[connID] {
                    if existing.pendingLife == nil {
                        let life = existing.activeLife ?? ConnLifetime(
                            connID: connID, closed: existing.closed, queue: queue, endpoint: endpointInner
                        )
                        existing.pendingLife = life
                        existing.activeLife = life
                    }
                    existing.connectReplies.append(reply)
                } else {
                    let entry = ActiveConn(connID: connID, peerID: peerID, pendingLife: nil)
                    let life = ConnLifetime(connID: connID, closed: entry.closed, queue: queue, endpoint: endpointInner)
                    entry.pendingLife = life
                    entry.activeLife = life
                    entry.connectReplies.append(reply)
                    conns[connID] = entry
                }
            } else if rc == P2pFFI.errBadState {
                reply.send(.failure(.relayUnavailable("relay unavailable")))
            } else {
                reply.send(.failure(.connectFailed("bp_ep_connect failed (\(rc))")))
            }
        case let .cancelDial(reply):
            guard let (connID, entry) = conns.first(where: { $0.value.connectReplies.contains(where: { $0 === reply }) }) else {
                return
            }
            entry.connectReplies.removeAll { $0 === reply }
            if !entry.connected && entry.connectReplies.isEmpty {
                entry.closed.store(true)
                entry.pendingLife = nil
                conns.removeValue(forKey: connID)
                P2pFFI.epDisconnect(ep, connID: connID, reasonCode: CloseReason.localClose.rawValue, abort: true, nowNs: nowNs)
            }
        case let .openStream(connID, connLife, reply):
            guard let entry = conns[connID], entry.connected, !entry.closed.load() else {
                reply.send(.failure(.closed(reason: .localClose, retryable: true)))
                return
            }
            let rc = P2pFFI.epStreamOpen(ep, connID: connID)
            guard rc >= 0, rc <= Int32(UInt16.max) else {
                if rc == P2pFFI.errClosed || rc == P2pFFI.errNotFound {
                    reply.send(.failure(.closed(reason: .remoteClose, retryable: true)))
                } else {
                    reply.send(.failure(.connectFailed("bp_ep_stream_open failed (\(rc))")))
                }
                return
            }
            let sid = UInt16(rc)
            let shared = StreamShared()
            entry.streams[sid] = shared
            let q = queue
            reply.send(.success(P2pStream(
                connID: connID,
                streamID: sid,
                shared: shared,
                sendCmd: { q.send($0) },
                connLife: connLife
            )))
        case let .flushTx(connID):
            _ = flushConnTx(connID, nowNs: nowNs)
        case let .rxConsumed(connID, streamID, bytes):
            P2pFFI.epStreamCredit(ep, connID: connID, streamID: streamID, bytes: bytes, nowNs: nowNs)
        case let .closeStream(connID, streamID, evict):
            P2pFFI.epStreamClose(ep, connID: connID, streamID: streamID, nowNs: nowNs)
            if evict { conns[connID]?.streams.removeValue(forKey: streamID) }
        case let .resetStream(connID, streamID, code, evict):
            P2pFFI.epStreamReset(ep, connID: connID, streamID: streamID, code: code, nowNs: nowNs)
            if evict { conns[connID]?.streams.removeValue(forKey: streamID) }
        case let .evictStream(connID, streamID):
            conns[connID]?.streams.removeValue(forKey: streamID)
        case let .closeConn(connID, abortReason, done):
            let reason = abortReason ?? .localClose
            P2pFFI.epDisconnect(ep, connID: connID, reasonCode: reason.rawValue, abort: abortReason != nil, nowNs: nowNs)
            if let entry = conns.removeValue(forKey: connID) {
                entry.closed.store(true)
                for r in entry.connectReplies {
                    r.send(.failure(.closed(reason: reason, retryable: reason.isRetryable)))
                }
                for s in entry.streams.values {
                    s.markConnClosed(reason: reason, retryable: reason.isRetryable)
                }
            }
            done?.send(())
        case let .describeConn(connID, reply):
            var out = [UInt8](repeating: 0, count: 97)
            let rc = P2pFFI.epConnDescribe(ep, connID: connID, out: &out)
            reply.send(rc > 0 ? P2pCodec.decodePathInfo(Array(out[0..<Int(rc)])) : nil)
        case let .shutdown(done):
            if let done { shutdownDone.append(done) }
            shouldStop = true
        }
    }

    private func flushAllTx() -> Bool {
        let nowNs = P2pFFI.nowMonoNs()
        var sentAny = false
        for connID in Array(conns.keys) {
            if flushConnTx(connID, nowNs: nowNs) { sentAny = true }
        }
        return sentAny
    }

    private func flushConnTx(_ connID: UInt64, nowNs: UInt64) -> Bool {
        guard let conn = conns[connID] else { return false }
        let entries = conn.streams.filter { $0.value.hasTxWork() }
        guard !entries.isEmpty else { return false }
        var sentAny = false
        for (sid, shared) in entries {
            while let frame = shared.peekTxFront() {
                let rc = P2pFFI.epStreamSend(ep, connID: connID, streamID: sid, data: frame, nowNs: nowNs)
                if rc == P2pFFI.ok {
                    sentAny = true
                    if shared.popTxFront() {
                        P2pFFI.epStreamClose(ep, connID: connID, streamID: sid, nowNs: nowNs)
                    }
                    continue
                }
                if rc == P2pFFI.errFull || rc == P2pFFI.errWouldBlock {
                    break
                }
                if rc == P2pFFI.errClosed || rc == P2pFFI.errNotFound {
                    shared.markConnClosed(reason: .remoteClose, retryable: true)
                } else {
                    shared.markReset(streamID: sid, code: 0)
                    P2pFFI.epStreamReset(ep, connID: connID, streamID: sid, code: 0, nowNs: nowNs)
                    sentAny = true
                }
                break
            }
            if shared.takePendingFinIfEmpty() {
                sentAny = true
                P2pFFI.epStreamClose(ep, connID: connID, streamID: sid, nowNs: nowNs)
            }
            if shared.isEvictable() {
                conn.streams.removeValue(forKey: sid)
            }
        }
        return sentAny
    }

    @discardableResult
    private func drainPoll() -> Bool {
        var any = false
        while true {
            let n = P2pFFI.epPoll(ep, out: &pollBuf)
            if n == 0 { break }
            if n == P2pFFI.errBufTooSmall {
                guard pollBuf.count < maxPollBufBytes else { break }
                pollBuf = [UInt8](repeating: 0, count: min(pollBuf.count * 2, maxPollBufBytes))
                continue
            }
            if n < 0 { break }
            any = true
            let total = Int(n)
            var actions = [EpAction]()
            pollBuf.withUnsafeBufferPointer { ptr in
                let slice = UnsafeBufferPointer(rebasing: ptr[0..<total])
                _ = try? P2pCodec.decodeEpPoll(slice) { actions.append($0) }
            }
            for action in actions {
                dispatch(action)
            }
        }
        nextDeadlineNs = P2pFFI.epNextDeadlineNs(ep)
        return any
    }

    private func dispatch(_ action: EpAction) {
        switch action {
        case let .wsConnect(relayIdx, urlStr):
            guard let url = P2pEndpoint.validatedWebSocketURL(urlStr) else {
                P2pFFI.epOnWsClosed(
                    ep, relayIdx: relayIdx, code: 1002,
                    reason: Array("invalid websocket url".utf8),
                    nowNs: P2pFFI.nowMonoNs()
                )
                return
            }
            let task = wsSession.webSocketTask(with: url)
            task.maximumMessageSize = 1024 * 1024
            wsDelegate.register(taskID: task.taskIdentifier, relayIdx: relayIdx)
            sockets[relayIdx] = task
            task.resume()
            startReceiveLoop(task: task, relayIdx: relayIdx)
        case let .wsSendText(relayIdx, json):
            sockets[relayIdx]?.send(.string(json)) { _ in }
        case let .wsSendBin(relayIdx, bytes):
            sockets[relayIdx]?.send(.data(Data(bytes))) { _ in }
        case let .wsClose(relayIdx, code):
            guard let task = sockets.removeValue(forKey: relayIdx) else { return }
            wsDelegate.unregister(taskID: task.taskIdentifier)
            let safe = (1000...4999).contains(code) && !(1004...1006).contains(code) && !(1015...2999).contains(code)
            let closeCode = safe ? (URLSessionWebSocketTask.CloseCode(rawValue: Int(code)) ?? .normalClosure) : .normalClosure
            task.cancel(with: closeCode, reason: nil)
        case let .udpSend(to, _, bytes):
            switch to {
            case let .v4(ip, port): sendUdpV4(fd: udp4FD, ip: ip, port: port, data: bytes)
            case let .v6(ip, port): if udp6FD >= 0 { sendUdpV6(fd: udp6FD, ip: ip, port: port, data: bytes) }
            }
        case let .nextWake(deadlineNs):
            nextDeadlineNs = deadlineNs
        case let .connected(connID, peerID, _, _, _):
            guard let entry = conns[connID] else { return }
            entry.connected = true
            let life = entry.pendingLife ?? entry.activeLife
            entry.pendingLife = nil
            let replies = entry.connectReplies
            entry.connectReplies.removeAll()
            if let life {
                for r in replies {
                    r.send(.success(P2pConn(connID: connID, serverPub: peerID, closed: entry.closed, life: life)))
                }
            }
        case let .disconnected(connID, _, reason, retryable, timedOut):
            guard let entry = conns.removeValue(forKey: connID) else { return }
            entry.closed.store(true)
            entry.pendingLife = nil
            let err: P2pError = timedOut ? .timeout("p2p connect") : .closed(reason: reason, retryable: retryable)
            for r in entry.connectReplies { r.send(.failure(err)) }
            for s in entry.streams.values { s.markConnClosed(reason: reason, retryable: retryable) }
        case let .streamData(connID, streamID, bytes):
            conns[connID]?.streams[streamID]?.pushRx(bytes)
        case let .streamEOF(connID, streamID):
            if let s = conns[connID]?.streams[streamID] {
                s.markRemoteEOF()
                if s.isEvictable() { conns[connID]?.streams.removeValue(forKey: streamID) }
            }
        case let .streamReset(connID, streamID, code):
            if let s = conns[connID]?.streams[streamID] {
                s.markReset(streamID: streamID, code: code)
                if s.isEvictable() { conns[connID]?.streams.removeValue(forKey: streamID) }
            }
        case let .pairDone(opID, hostPeerID, body):
            pairOps.removeValue(forKey: opID)?.reply.send(.success((hostPeerID, body)))
        case let .pairFailed(opID, errCode, closeReason):
            if let op = pairOps.removeValue(forKey: opID) {
                op.reply.send(.failure(P2pPairing.mapFailure(
                    errCode: errCode, closeReason: closeReason, sawRelayAuthed: op.sawRelayAuthed
                )))
            }
        case let .relayStatus(_, state, _, _):
            relayState = state
            if state == .authed {
                for key in pairOps.keys { pairOps[key]?.sawRelayAuthed = true }
            } else if state == .fatal {
                unusable.store(true)
            }
        case .pathChanged, .streamOpened, .pairFound, .srflxChanged:
            break
        }
    }

    private func startReceiveLoop(task: URLSessionWebSocketTask, relayIdx: UInt32) {
        let q = queue
        @Sendable func step() {
            task.receive { result in
                switch result {
                case let .success(.string(text)):
                    q.send(.wsText(relayIdx: relayIdx, bytes: Array(text.utf8)))
                    step()
                case let .success(.data(data)):
                    q.send(.wsBin(relayIdx: relayIdx, bytes: Array(data)))
                    step()
                case .success:
                    step()
                case let .failure(error):
                    q.send(.wsClosed(relayIdx: relayIdx, code: 1006, reason: Array(error.localizedDescription.utf8)))
                }
            }
        }
        step()
    }

    private func readUdp4() {
        while true {
            var src = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = udpBuf.withUnsafeMutableBytes { raw in
                withUnsafeMutablePointer(to: &src) { sp in
                    sp.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(udp4FD, raw.baseAddress, raw.count, 0, $0, &len)
                    }
                }
            }
            guard n > 0 else { break }
            var ipRaw = src.sin_addr.s_addr
            let ip = withUnsafeBytes(of: &ipRaw) { Array($0) }
            let port = UInt16(bigEndian: src.sin_port)
            let from = P2pCodec.encodeSockAddr(.v4(ip: ip, port: port))
            P2pFFI.epOnUdp(ep, fromAddr: from, data: udpBuf[0..<n], nowNs: P2pFFI.nowMonoNs())
        }
    }

    private func readUdp6() {
        while true {
            var src = sockaddr_in6()
            var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let n = udpBuf.withUnsafeMutableBytes { raw in
                withUnsafeMutablePointer(to: &src) { sp in
                    sp.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(udp6FD, raw.baseAddress, raw.count, 0, $0, &len)
                    }
                }
            }
            guard n > 0 else { break }
            var ipRaw = src.sin6_addr
            let ip = withUnsafeBytes(of: &ipRaw) { Array($0) }
            let port = UInt16(bigEndian: src.sin6_port)
            let from = P2pCodec.encodeSockAddr(.v6(ip: ip, port: port))
            P2pFFI.epOnUdp(ep, fromAddr: from, data: udpBuf[0..<n], nowNs: P2pFFI.nowMonoNs())
        }
    }

    private func waitForIO() {
        var fds = [
            pollfd(fd: queue.wakeReadFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: udp4FD, events: Int16(POLLIN), revents: 0),
        ]
        if udp6FD >= 0 {
            fds.append(pollfd(fd: udp6FD, events: Int16(POLLIN), revents: 0))
        }
        var timeoutMs: Int32 = -1
        if nextDeadlineNs != P2pFFI.noDeadline {
            let nowNs = P2pFFI.nowMonoNs()
            if nextDeadlineNs <= nowNs {
                timeoutMs = 0
            } else {
                let ms = (nextDeadlineNs - nowNs + 999_999) / 1_000_000
                timeoutMs = ms >= UInt64(Int32.max) ? Int32.max : Int32(ms)
            }
        }
        let hasPendingTx = conns.values.contains { $0.streams.values.contains { $0.hasTxWork() } }
        if hasPendingTx {
            timeoutMs = timeoutMs < 0 ? 50 : min(timeoutMs, 50)
        }
        _ = fds.withUnsafeMutableBufferPointer { ptr in
            Darwin.poll(ptr.baseAddress, nfds_t(ptr.count), timeoutMs)
        }
    }
}

// MARK: - UDP sockets, local interface IPs, and STUN DNS

private func bindUdp4() throws -> (fd: Int32, port: UInt16) {
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else { throw P2pError.connectFailed("failed to create UDPv4 socket") }
    let flags = fcntl(fd, F_GETFL)
    if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr.s_addr = INADDR_ANY
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard rc == 0 else {
        Darwin.close(fd)
        throw P2pError.connectFailed("failed to bind UDPv4 socket")
    }
    var local = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let ok = withUnsafeMutablePointer(to: &local) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
    }
    guard ok == 0 else {
        Darwin.close(fd)
        throw P2pError.connectFailed("failed to inspect UDPv4 port")
    }
    return (fd, UInt16(bigEndian: local.sin_port))
}

private func bindUdp6() -> (fd: Int32, port: UInt16)? {
    let fd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else { return nil }
    var one: Int32 = 1
    guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
        Darwin.close(fd)
        return nil
    }
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    let flags = fcntl(fd, F_GETFL)
    if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

    var addr = sockaddr_in6()
    addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    addr.sin6_family = sa_family_t(AF_INET6)
    addr.sin6_port = 0
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
        }
    }
    guard rc == 0 else { Darwin.close(fd); return nil }
    var local = sockaddr_in6()
    var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
    let ok = withUnsafeMutablePointer(to: &local) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
    }
    guard ok == 0 else { Darwin.close(fd); return nil }
    return (fd, UInt16(bigEndian: local.sin6_port))
}

private func sendUdpV4(fd: Int32, ip: [UInt8], port: UInt16, data: [UInt8]) {
    guard fd >= 0, ip.count == 4, !data.isEmpty else { return }
    var dst = sockaddr_in()
    dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    dst.sin_family = sa_family_t(AF_INET)
    dst.sin_port = port.bigEndian
    withUnsafeMutableBytes(of: &dst.sin_addr.s_addr) { $0.copyBytes(from: ip) }
    _ = data.withUnsafeBytes { raw in
        withUnsafePointer(to: &dst) { dp in
            dp.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}

private func sendUdpV6(fd: Int32, ip: [UInt8], port: UInt16, data: [UInt8]) {
    guard fd >= 0, ip.count == 16, !data.isEmpty else { return }
    var dst = sockaddr_in6()
    dst.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    dst.sin6_family = sa_family_t(AF_INET6)
    dst.sin6_port = port.bigEndian
    withUnsafeMutableBytes(of: &dst.sin6_addr) { $0.copyBytes(from: ip) }
    _ = data.withUnsafeBytes { raw in
        withUnsafePointer(to: &dst) { dp in
            dp.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
    }
}

private func resolveStunV4(_ addr: String) -> (ip: [UInt8], port: UInt16)? {
    let trimmed = addr.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let colon = trimmed.lastIndex(of: ":") else { return nil }
    let host = String(trimmed[..<colon])
    guard let port = UInt16(trimmed[trimmed.index(after: colon)...]), port > 0, !host.isEmpty else { return nil }
    var in4 = in_addr()
    if host.withCString({ inet_pton(AF_INET, $0, &in4) }) == 1 {
        return (withUnsafeBytes(of: &in4.s_addr) { Array($0) }, port)
    }
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_DGRAM
    var res: UnsafeMutablePointer<addrinfo>?
    let rc = host.withCString { h in String(port).withCString { p in getaddrinfo(h, p, &hints, &res) } }
    guard rc == 0, let head = res else { return nil }
    defer { freeaddrinfo(head) }
    var cur: UnsafeMutablePointer<addrinfo>? = head
    while let node = cur {
        if node.pointee.ai_family == AF_INET, let sa = node.pointee.ai_addr {
            let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var raw = sin.sin_addr.s_addr
            return (withUnsafeBytes(of: &raw) { Array($0) }, port)
        }
        cur = node.pointee.ai_next
    }
    return nil
}

private func discoverLocalV4() -> [[UInt8]] {
    var out = [[UInt8]]()
    for probe in ["1.1.1.1", "10.255.255.254", "192.168.0.1"] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { continue }
        defer { Darwin.close(fd) }
        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = UInt16(80).bigEndian
        guard probe.withCString({ inet_pton(AF_INET, $0, &dst.sin_addr) }) == 1 else { continue }
        let ok = withUnsafePointer(to: &dst) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0 else { continue }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafeMutablePointer(to: &local, { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }) == 0 else { continue }
        var raw = local.sin_addr.s_addr
        let ip = withUnsafeBytes(of: &raw) { Array($0) }
        if ip != [0, 0, 0, 0] && !out.contains(ip) { out.append(ip) }
    }
    let loopback: [UInt8] = [127, 0, 0, 1]
    if !out.contains(loopback) { out.append(loopback) }
    return out
}

private func discoverLocalV6() -> [[UInt8]] {
    var out = [[UInt8]]()
    let fd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
    if fd >= 0 {
        defer { Darwin.close(fd) }
        var dst = sockaddr_in6()
        dst.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        dst.sin6_family = sa_family_t(AF_INET6)
        dst.sin6_port = UInt16(80).bigEndian
        if "2606:4700:4700::1111".withCString({ inet_pton(AF_INET6, $0, &dst.sin6_addr) }) == 1 {
            let ok = withUnsafePointer(to: &dst) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            if ok == 0 {
                var local = sockaddr_in6()
                var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
                if withUnsafeMutablePointer(to: &local, { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
                }) == 0 {
                    var raw = local.sin6_addr
                    let ip = withUnsafeBytes(of: &raw) { Array($0) }
                    let isUnspecified = ip.allSatisfy { $0 == 0 }
                    let isLinkLocal = ip.count == 16 && ip[0] == 0xfe && (ip[1] & 0xc0) == 0x80
                    if !isUnspecified && !isLinkLocal && !out.contains(ip) { out.append(ip) }
                }
            }
        }
    }
    let loopback: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]
    if !out.contains(loopback) { out.append(loopback) }
    return out
}
