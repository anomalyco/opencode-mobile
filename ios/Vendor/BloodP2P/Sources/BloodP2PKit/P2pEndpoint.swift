import Darwin
import Foundation

enum DriverCmd: Sendable {
    case addRelays([String])
    case waitSignalReady(OneShot<Result<Void, P2pError>>)
    case pairLookup(lookupPub: [UInt8], reply: OneShot<Result<PairFound?, P2pError>>)
    case dial(
        serverPub: [UInt8],
        protocolName: String,
        endpointInner: EndpointInner,
        reply: OneShot<Result<P2pConn, P2pError>>
    )
    case cancelDial(reply: OneShot<Result<P2pConn, P2pError>>)
    case stunResolved(ip: [UInt8], port: UInt16)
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

    func wake() {
        lock.lock()
        defer { lock.unlock() }
        if !closed, wakeWriteFD >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(wakeWriteFD, &byte, 1)
        }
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
    let stopped: AtomicFlag
    let unusable: AtomicFlag

    init(queue: CommandQueue, publicKey: [UInt8], stopped: AtomicFlag, unusable: AtomicFlag) {
        self.queue = queue
        self.publicKey = publicKey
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

/// Handle to a running `blood-p2p` endpoint (one dedicated 1 MB OS driver thread + UDP + relay WS).
public final class P2pEndpoint: @unchecked Sendable {
    private static let driverStackBytes = 1024 * 1024
    private let inner: EndpointInner

    private init(inner: EndpointInner) {
        self.inner = inner
    }

    public static func bind(
        clientSeed: [UInt8],
        relays: [String],
        stunAddr: String? = nil
    ) throws -> P2pEndpoint {
        try P2pFFI.verifyABI()
        let identity = try P2pIdentity(seed: clientSeed)
        let publicKey = identity.publicKey
        let queue = try CommandQueue()
        let stopped = AtomicFlag(false)
        let unusable = AtomicFlag(false)
        let boot = OneShot<Result<Void, P2pError>>()
        let effectiveStun = stunAddr ?? (relays.isEmpty ? nil : P2pConstants.defaultStunAddr)

        let thread = Thread {
            runDriver(
                identity: identity,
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
        try res.get()
        return P2pEndpoint(inner: EndpointInner(queue: queue, publicKey: publicKey, stopped: stopped, unusable: unusable))
    }

    public var publicKey: [UInt8] { inner.publicKey }
    public var isStopped: Bool { inner.stopped.load() }
    public var isUsable: Bool { !inner.stopped.load() && !inner.unusable.load() }

    func sameEndpoint(_ other: P2pEndpoint) -> Bool {
        inner === other.inner
    }

    public func addRelays(_ relays: [String]) {
        guard !relays.isEmpty, isUsable else { return }
        inner.queue.send(.addRelays(relays))
    }

    public func shutdownWait(timeout: TimeInterval) {
        let done = OneShot<Void>()
        if inner.queue.send(.shutdown(done: done)) {
            _ = done.wait(timeout: timeout)
        }
    }

    public func waitSignalReady(timeout: TimeInterval) throws {
        let reply = OneShot<Result<Void, P2pError>>()
        guard inner.queue.send(.waitSignalReady(reply)) else {
            throw P2pError.connectFailed("p2p driver stopped")
        }
        guard let res = reply.wait(timeout: timeout) else {
            throw P2pError.timeout("relay signal auth")
        }
        try res.get()
    }

    public func pairLookup(lookupPub: [UInt8], timeout: TimeInterval) throws -> PairFound? {
        let reply = OneShot<Result<PairFound?, P2pError>>()
        guard inner.queue.send(.pairLookup(lookupPub: lookupPub, reply: reply)) else {
            throw P2pError.connectFailed("p2p driver stopped")
        }
        guard let res = reply.wait(timeout: timeout) else {
            throw P2pError.timeout("pair_lookup")
        }
        return try res.get()
    }

    public func connect(serverPub: [UInt8], protocolName: String, timeout: TimeInterval) throws -> P2pConn {
        guard serverPub.count == 32 else {
            throw P2pError.invalidArgument("serverPub must be 32 bytes")
        }
        let deadline = Date(timeIntervalSinceNow: max(0, timeout))
        try waitSignalReady(timeout: timeout)
        let rem = deadline.timeIntervalSinceNow
        guard rem > 0 else {
            throw P2pError.timeout("p2p connect")
        }
        let reply = OneShot<Result<P2pConn, P2pError>>()
        guard inner.queue.send(.dial(
            serverPub: serverPub,
            protocolName: protocolName,
            endpointInner: inner,
            reply: reply
        )) else {
            throw P2pError.connectFailed("p2p driver stopped")
        }
        guard let res = reply.wait(timeout: rem) else {
            inner.queue.send(.cancelDial(reply: reply))
            throw P2pError.timeout("p2p connect")
        }
        return try res.get()
    }
}

// MARK: - Driver

private final class ActiveConn {
    let connID: UInt64
    let handle: UInt64
    let serverPub: [UInt8]
    let peerHex: String
    let protocolName: String
    var connected = false
    let closed: AtomicFlag
    var life: ConnLifetime?
    var connectReply: OneShot<Result<P2pConn, P2pError>>?
    var streams: [UInt16: StreamShared] = [:]

    init(
        connID: UInt64,
        handle: UInt64,
        serverPub: [UInt8],
        peerHex: String,
        protocolName: String,
        closed: AtomicFlag,
        life: ConnLifetime,
        connectReply: OneShot<Result<P2pConn, P2pError>>
    ) {
        self.connID = connID
        self.handle = handle
        self.serverPub = serverPub
        self.peerHex = peerHex
        self.protocolName = protocolName
        self.closed = closed
        self.life = life
        self.connectReply = connectReply
    }
}

private func bindUdp4() throws -> (fd: Int32, port: UInt16) {
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else {
        throw P2pError.connectFailed("failed to create UDPv4 socket")
    }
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
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &len)
        }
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
    guard rc == 0 else {
        Darwin.close(fd)
        return nil
    }
    var local = sockaddr_in6()
    var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
    let ok = withUnsafeMutablePointer(to: &local) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &len)
        }
    }
    guard ok == 0 else {
        Darwin.close(fd)
        return nil
    }
    return (fd, UInt16(bigEndian: local.sin6_port))
}

private func sendUdpV4(fd: Int32, ip: [UInt8], port: UInt16, data: [UInt8]) {
    guard fd >= 0, ip.count == 4, !data.isEmpty else { return }
    var dst = sockaddr_in()
    dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    dst.sin_family = sa_family_t(AF_INET)
    dst.sin_port = port.bigEndian
    withUnsafeMutableBytes(of: &dst.sin_addr.s_addr) { raw in
        for i in 0..<4 { raw[i] = ip[i] }
    }
    data.withUnsafeBytes { buf in
        guard let base = buf.baseAddress else { return }
        withUnsafePointer(to: &dst) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = Darwin.sendto(fd, base, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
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
    withUnsafeMutableBytes(of: &dst.sin6_addr) { raw in
        for i in 0..<16 { raw[i] = ip[i] }
    }
    data.withUnsafeBytes { buf in
        guard let base = buf.baseAddress else { return }
        withUnsafePointer(to: &dst) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = Darwin.sendto(fd, base, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
    }
}

private func runDriver(
    identity: P2pIdentity,
    relays: [String],
    stunAddr: String?,
    queue: CommandQueue,
    boot: OneShot<Result<Void, P2pError>>,
    unusable: AtomicFlag
) {
    let maxEngineConns: UInt32 = 64
    let engine = P2pFFI.engineNew(maxConns: maxEngineConns)
    guard engine != 0 else {
        boot.send(.failure(.connectFailed("bp_engine_new failed")))
        return
    }
    let udp4: (fd: Int32, port: UInt16)
    do {
        udp4 = try bindUdp4()
    } catch let err as P2pError {
        P2pFFI.engineFree(engine)
        boot.send(.failure(err))
        return
    } catch {
        P2pFFI.engineFree(engine)
        boot.send(.failure(.connectFailed(error.localizedDescription)))
        return
    }
    let udp6 = bindUdp6()

    let ifacesV4 = P2pStun.discoverLocalV4()
    let ifacesV6 = P2pStun.discoverLocalV6()

    let signal = P2pSignalClient(urls: relays, identity: identity, onWake: { queue.wake() })
    let driver = Driver(
        engine: engine,
        seed: identity.seed,
        queue: queue,
        udp4FD: udp4.fd,
        udp4Port: udp4.port,
        udp6FD: udp6?.fd ?? -1,
        udp6Port: udp6?.port ?? 0,
        ifacesV4: ifacesV4,
        ifacesV6: ifacesV6,
        stunTxID: nil,
        signal: signal,
        unusable: unusable
    )
    boot.send(.success(()))
    if let stunAddr {
        DispatchQueue.global(qos: .utility).async {
            if let target = P2pStun.resolveStunV4(stunAddr) {
                queue.send(.stunResolved(ip: target.ip, port: target.port))
            }
        }
    }
    let done = driver.runLoop()
    driver.shutdownAll()
    done?.send(())
}

private final class Driver {
    private static let defaultRxHighWaterBytes: UInt64 = 4 * 1024 * 1024

    let engine: UInt64
    var seed: [UInt8]
    let queue: CommandQueue
    var udp4FD: Int32
    let udp4Port: UInt16
    var udp6FD: Int32
    let udp6Port: UInt16
    let ifacesV4: [[UInt8]]
    let ifacesV6: [[UInt8]]
    var srflxV4: StunMappedV4?
    var stunTxID: [UInt8]?
    let signal: P2pSignalClient
    let unusable: AtomicFlag

    var nextConnID: UInt64 = 1
    var conns: [UInt64: ActiveConn] = [:]
    var byPeerHex: [String: UInt64] = [:]
    var udpRoutes: [P2pSocketAddr: UInt64] = [:]
    var pollBuf = [UInt8](repeating: 0, count: 256 * 1024)
    var sdpBuf = [UInt8](repeating: 0, count: 8 * 1024)
    var rxUdpBuf = [UInt8](repeating: 0, count: 65_536)

    init(
        engine: UInt64,
        seed: [UInt8],
        queue: CommandQueue,
        udp4FD: Int32,
        udp4Port: UInt16,
        udp6FD: Int32,
        udp6Port: UInt16,
        ifacesV4: [[UInt8]],
        ifacesV6: [[UInt8]],
        stunTxID: [UInt8]?,
        signal: P2pSignalClient,
        unusable: AtomicFlag
    ) {
        self.engine = engine
        self.seed = seed
        self.queue = queue
        self.udp4FD = udp4FD
        self.udp4Port = udp4Port
        self.udp6FD = udp6FD
        self.udp6Port = udp6Port
        self.ifacesV4 = ifacesV4
        self.ifacesV6 = ifacesV6
        self.stunTxID = stunTxID
        self.signal = signal
        self.unusable = unusable
    }

    func runLoop() -> OneShot<Void>? {
        while true {
            let cmds = queue.drain()
            for cmd in cmds {
                if case let .shutdown(done) = cmd {
                    return done
                }
                handleCmd(cmd)
            }

            drainUdp4()
            drainUdp6()
            pollSignal()
            fireTimers()
            pollSignal()

            var pfds = [pollfd(fd: queue.wakeReadFD, events: Int16(POLLIN), revents: 0)]
            if udp4FD >= 0 {
                pfds.append(pollfd(fd: udp4FD, events: Int16(POLLIN), revents: 0))
            }
            if udp6FD >= 0 {
                pfds.append(pollfd(fd: udp6FD, events: Int16(POLLIN), revents: 0))
            }
            let timeoutMs = computeWaitTimeoutMs()
            let rc = pfds.withUnsafeMutableBufferPointer { ptr in
                Darwin.poll(ptr.baseAddress, nfds_t(ptr.count), timeoutMs)
            }
            if rc < 0 && errno != EINTR {
                return nil
            }
        }
    }

    func shutdownAll() {
        let ids = Array(conns.keys)
        for id in ids {
            closeConn(id, abortReason: .shutdown)
        }
        flushSignalBriefly()
        signal.close()
        if udp4FD >= 0 { Darwin.close(udp4FD); udp4FD = -1 }
        if udp6FD >= 0 { Darwin.close(udp6FD); udp6FD = -1 }
        P2pFFI.engineFree(engine)
        P2pCrypto.wipeBytes(&seed)
    }

    private func handleCmd(_ cmd: DriverCmd) {
        switch cmd {
        case let .addRelays(relays):
            signal.addRelays(relays)
        case let .waitSignalReady(reply):
            signal.waitReady(reply)
        case let .pairLookup(lookupPub, reply):
            signal.sendPairLookup(lookupPub: lookupPub, reply: reply)
        case let .dial(serverPub, protocolName, endpointInner, reply):
            dialConn(serverPub: serverPub, protocolName: protocolName, endpointInner: endpointInner, reply: reply)
        case let .cancelDial(reply):
            if let (cid, _) = conns.first(where: { $0.value.connectReply === reply }) {
                closeConn(cid, abortReason: .aborted)
            } else if case let .success(conn) = reply.peek() {
                closeConn(conn.connID, abortReason: .aborted)
            }
        case let .stunResolved(ip, port):
            if srflxV4 == nil, stunTxID == nil, udp4FD >= 0,
               let tx = try? P2pCrypto.randomBytes(count: 12)
            {
                let req = P2pStun.buildBindingRequest(txID: tx)
                sendUdpV4(fd: udp4FD, ip: ip, port: port, data: req)
                stunTxID = tx
            }
        case let .openStream(connID, connLife, reply):
            openStream(connID: connID, connLife: connLife, reply: reply)
        case let .flushTx(connID):
            if flushConnTx(connID) {
                drainConn(connID)
            }
        case let .rxConsumed(connID, streamID, bytes):
            if let handle = conns[connID]?.handle {
                P2pFFI.connStreamRxConsumed(engine: engine, conn: handle, streamID: streamID, bytes: bytes, nowNs: P2pFFI.nowMonoNs())
                drainConn(connID)
            }
        case let .closeStream(connID, streamID, evict):
            if let handle = conns[connID]?.handle {
                P2pFFI.connCloseStream(engine: engine, conn: handle, streamID: streamID, nowNs: P2pFFI.nowMonoNs())
                drainConn(connID)
            }
            if evict { evictStreamNow(connID: connID, streamID: streamID) }
        case let .resetStream(connID, streamID, code, evict):
            if let handle = conns[connID]?.handle {
                P2pFFI.connResetStream(engine: engine, conn: handle, streamID: streamID, code: code, nowNs: P2pFFI.nowMonoNs())
                drainConn(connID)
            }
            if evict { evictStreamNow(connID: connID, streamID: streamID) }
        case let .evictStream(connID, streamID):
            if let s = conns[connID]?.streams[streamID], s.isEvictable() {
                conns[connID]?.streams.removeValue(forKey: streamID)
            }
        case let .closeConn(connID, abortReason, done):
            closeConn(connID, abortReason: abortReason)
            if let done {
                flushSignalBriefly()
                done.send(())
            }
        case let .describeConn(connID, reply):
            guard let handle = conns[connID]?.handle else {
                reply.send(nil)
                return
            }
            var buf = [UInt8](repeating: 0, count: 128)
            let n = P2pFFI.connDescribe(engine: engine, conn: handle, out: &buf)
            let info = n >= 29 ? P2pCodec.decodePathInfo(Array(buf[0..<Int(n)])) : nil
            reply.send(info)
        case .shutdown:
            break
        }
    }

    private func dialConn(
        serverPub: [UInt8],
        protocolName: String,
        endpointInner: EndpointInner,
        reply: OneShot<Result<P2pConn, P2pError>>
    ) {
        guard signal.hasURLs else {
            reply.send(.failure(.connectFailed("no relay configured")))
            return
        }
        let cfg = ConnConfig(
            protocolName: protocolName,
            maxStreamRxBytes: Self.defaultRxHighWaterBytes,
            manualRxCredit: true,
            idleTimeoutMs: nil
        )
        let tlv: [UInt8]
        do {
            tlv = try P2pCodec.encodeConnConfig(cfg)
        } catch let err as P2pError {
            reply.send(.failure(err))
            return
        } catch {
            reply.send(.failure(.invalidArgument(error.localizedDescription)))
            return
        }
        guard var rng32 = try? P2pCrypto.randomBytes(count: 32) else {
            reply.send(.failure(.connectFailed("CSPRNG failed")))
            return
        }
        var seed64 = [UInt8]()
        seed64.reserveCapacity(64)
        seed64.append(contentsOf: seed)
        seed64.append(contentsOf: rng32)
        P2pCrypto.wipeBytes(&rng32)

        let nowNs = P2pFFI.nowMonoNs()
        let handle = P2pFFI.connNewEx(
            engine: engine,
            isInitiator: true,
            rawDC: false,
            seed64: seed64,
            expectedPeerKey: serverPub,
            cfgTLV: tlv,
            nowSecs: P2pFFI.nowUnixSecs(),
            nowNs: nowNs
        )
        P2pCrypto.wipeBytes(&seed64)
        guard handle != 0 else {
            reply.send(.failure(.connectFailed("bp_conn_new_ex failed")))
            return
        }

        addLocalCandidates(handle: handle, nowNs: nowNs)
        do {
            try createOffer(handle: handle, nowNs: nowNs)
        } catch let err as P2pError {
            P2pFFI.connFree(engine: engine, conn: handle)
            reply.send(.failure(err))
            return
        } catch {
            P2pFFI.connFree(engine: engine, conn: handle)
            reply.send(.failure(.connectFailed(error.localizedDescription)))
            return
        }
        if signal.isAuthed {
            P2pFFI.connSetRelayReady(engine: engine, conn: handle, ready: true, nowNs: nowNs)
        }

        let connID = nextConnID
        nextConnID &+= 1
        let peerHex = P2pCrypto.hexEncode(serverPub)
        let closed = AtomicFlag(false)
        let life = ConnLifetime(connID: connID, closed: closed, queue: queue, endpoint: endpointInner)
        let active = ActiveConn(
            connID: connID,
            handle: handle,
            serverPub: serverPub,
            peerHex: peerHex,
            protocolName: protocolName,
            closed: closed,
            life: life,
            connectReply: reply
        )
        if let prev = byPeerHex[peerHex], prev != connID {
            closeConn(prev, abortReason: .aborted)
        }
        conns[connID] = active
        byPeerHex[peerHex] = connID
        drainConn(connID)
    }

    private func addLocalCandidates(handle: UInt64, nowNs: UInt64) {
        if udp4FD >= 0 && udp4Port > 0 {
            for ip in ifacesV4 {
                P2pFFI.connAddCandidateEx(
                    engine: engine, conn: handle, ip: ip, port: udp4Port,
                    kind: P2pFFI.candHost, relIP: [], relPort: 0, nowNs: nowNs
                )
            }
            if let srflx = srflxV4 {
                let primary = ifacesV4.first(where: { !P2pStun.isLoopbackV4($0) }) ?? P2pStun.localhostV4
                P2pFFI.connAddCandidateEx(
                    engine: engine, conn: handle, ip: srflx.ip, port: srflx.port,
                    kind: P2pFFI.candSrflx, relIP: primary, relPort: udp4Port, nowNs: nowNs
                )
            }
        }
        if udp6FD >= 0 && udp6Port > 0 {
            for ip in ifacesV6 {
                P2pFFI.connAddCandidateEx(
                    engine: engine, conn: handle, ip: ip, port: udp6Port,
                    kind: P2pFFI.candHost, relIP: [], relPort: 0, nowNs: nowNs
                )
            }
        }
    }

    private func createOffer(handle: UInt64, nowNs: UInt64) throws {
        while true {
            let rc = P2pFFI.connCreateOffer(engine: engine, conn: handle, nowNs: nowNs, out: &sdpBuf)
            if rc == P2pFFI.errBufTooSmall {
                sdpBuf = [UInt8](repeating: 0, count: sdpBuf.count * 2)
                continue
            }
            if rc < 0 {
                throw P2pError.connectFailed("bp_conn_create_offer failed (\(rc))")
            }
            return
        }
    }

    private func openStream(connID: UInt64, connLife: ConnLifetime, reply: OneShot<Result<P2pStream, P2pError>>) {
        guard let conn = conns[connID] else {
            reply.send(.failure(.closed(reason: .localClose, retryable: false)))
            return
        }
        let rc = P2pFFI.connOpenStream(engine: engine, conn: conn.handle)
        guard rc >= 0 else {
            reply.send(.failure(.closed(reason: .aborted, retryable: true)))
            return
        }
        let streamID = UInt16(rc)
        let shared = StreamShared()
        conn.streams[streamID] = shared
        let q = queue
        let stream = P2pStream(
            connID: connID,
            streamID: streamID,
            shared: shared,
            sendCmd: { q.send($0) },
            connLife: connLife
        )
        reply.send(.success(stream))
    }

    private func closeConn(_ connID: UInt64, abortReason: CloseReason?) {
        guard let handle = conns[connID]?.handle else { return }
        let reason = abortReason ?? .localClose
        if let r = abortReason {
            P2pFFI.connAbort(engine: engine, conn: handle, reason: r.rawValue)
        } else {
            P2pFFI.connClose(engine: engine, conn: handle, nowNs: P2pFFI.nowMonoNs())
        }
        drainConn(connID)
        finalizeConnRemoved(connID, reason: reason, retryable: false)
    }

    private func finalizeConnRemoved(_ connID: UInt64, reason: CloseReason, retryable: Bool) {
        guard let conn = conns.removeValue(forKey: connID) else { return }
        conn.closed.store(true)
        if let reply = conn.connectReply {
            conn.connectReply = nil
            reply.send(.failure(.closed(reason: reason, retryable: retryable)))
        }
        for s in conn.streams.values {
            s.markConnClosed(reason: reason, retryable: retryable)
        }
        conn.streams.removeAll()
        conn.life = nil
        if byPeerHex[conn.peerHex] == connID {
            byPeerHex.removeValue(forKey: conn.peerHex)
        }
        udpRoutes = udpRoutes.filter { $0.value != connID }
        P2pFFI.connFree(engine: engine, conn: conn.handle)
    }

    private func evictStreamNow(connID: UInt64, streamID: UInt16) {
        conns[connID]?.streams.removeValue(forKey: streamID)
    }

    private func flushSignalBriefly() {
        let deadline = Date(timeIntervalSinceNow: 0.1)
        while signal.hasPendingWrites && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    private func drainUdp4() {
        guard udp4FD >= 0 else { return }
        while true {
            var src = sockaddr_in()
            var slen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = rxUdpBuf.withUnsafeMutableBytes { buf in
                withUnsafeMutablePointer(to: &src) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(udp4FD, buf.baseAddress, buf.count, 0, $0, &slen)
                    }
                }
            }
            if n < 0 {
                if errno == EINTR { continue }
                return
            }
            if n == 0 { continue }
            let slice = rxUdpBuf[0..<n]
            if let txID = stunTxID,
               rxUdpBuf[0] <= 3,
               let mapped = P2pStun.parseBindingResponse(slice, expectedTxID: txID)
            {
                srflxV4 = mapped
                stunTxID = nil
                continue
            }
            var raw = src.sin_addr.s_addr
            let remoteIP = withUnsafeBytes(of: &raw) { Array($0) }
            let remotePort = UInt16(bigEndian: src.sin_port)
            let localIP = P2pStun.matchLocalV4(ifaces: ifacesV4, remote: remoteIP)
            let localBE = (UInt32(localIP[0]) << 24) | (UInt32(localIP[1]) << 16) | (UInt32(localIP[2]) << 8) | UInt32(localIP[3])
            let remoteBE = (UInt32(remoteIP[0]) << 24) | (UInt32(remoteIP[1]) << 16) | (UInt32(remoteIP[2]) << 8) | UInt32(remoteIP[3])
            let targets = resolveUdpTargets(remote: .v4(ip: remoteIP, port: remotePort), isStun: rxUdpBuf[0] <= 3)
            let nowNs = P2pFFI.nowMonoNs()
            for cid in targets {
                if let handle = conns[cid]?.handle {
                    P2pFFI.connOnUdpV4(
                        engine: engine, conn: handle,
                        localIP: localBE, localPort: udp4Port,
                        remoteIP: remoteBE, remotePort: remotePort,
                        data: slice, nowNs: nowNs
                    )
                    drainConn(cid)
                    if flushConnTx(cid) { drainConn(cid) }
                }
            }
        }
    }

    private func drainUdp6() {
        guard udp6FD >= 0 else { return }
        while true {
            var src = sockaddr_in6()
            var slen = socklen_t(MemoryLayout<sockaddr_in6>.size)
            let n = rxUdpBuf.withUnsafeMutableBytes { buf in
                withUnsafeMutablePointer(to: &src) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(udp6FD, buf.baseAddress, buf.count, 0, $0, &slen)
                    }
                }
            }
            if n < 0 {
                if errno == EINTR { continue }
                return
            }
            if n == 0 { continue }
            let slice = rxUdpBuf[0..<n]
            var raw = src.sin6_addr
            let remoteIP = withUnsafeBytes(of: &raw) { Array($0) }
            let remotePort = UInt16(bigEndian: src.sin6_port)
            let localIP = P2pStun.matchLocalV6(ifaces: ifacesV6, remote: remoteIP)
            let targets = resolveUdpTargets(remote: .v6(ip: remoteIP, port: remotePort), isStun: rxUdpBuf[0] <= 3)
            let nowNs = P2pFFI.nowMonoNs()
            for cid in targets {
                if let handle = conns[cid]?.handle {
                    P2pFFI.connOnUdpV6(
                        engine: engine, conn: handle,
                        localIP: localIP, localPort: udp6Port,
                        remoteIP: remoteIP, remotePort: remotePort,
                        data: slice, nowNs: nowNs
                    )
                    drainConn(cid)
                    if flushConnTx(cid) { drainConn(cid) }
                }
            }
        }
    }

    private func resolveUdpTargets(remote: P2pSocketAddr, isStun: Bool) -> [UInt64] {
        if conns.count == 1 { return Array(conns.keys) }
        if let cid = udpRoutes[remote] { return [cid] }
        if isStun { return Array(conns.keys) }
        return []
    }

    private func pollSignal() {
        let evs = signal.poll()
        if signal.isFatal {
            unusable.store(true)
        }
        for ev in evs {
            handleSignalEvent(ev)
        }
    }

    private func handleSignalEvent(_ ev: SignalEvent) {
        let nowNs = P2pFFI.nowMonoNs()
        switch ev {
        case let .stateChanged(authed):
            for cid in Array(conns.keys) {
                if let handle = conns[cid]?.handle {
                    P2pFFI.connSetRelayReady(engine: engine, conn: handle, ready: authed, nowNs: nowNs)
                    drainConn(cid)
                    if authed && flushConnTx(cid) { drainConn(cid) }
                }
            }
        case let .answer(fromHex, sdp):
            if let cid = byPeerHex[fromHex], let handle = conns[cid]?.handle {
                P2pFFI.connOnAnswer(engine: engine, conn: handle, sdp: Array(sdp.utf8), nowNs: nowNs)
                drainConn(cid)
            }
        case let .offer(fromHex, sdp), let .iceRestart(fromHex, sdp):
            if let cid = byPeerHex[fromHex], let handle = conns[cid]?.handle {
                let sdpBytes = Array(sdp.utf8)
                while true {
                    let rc = P2pFFI.connOnOffer(engine: engine, conn: handle, sdp: sdpBytes, nowNs: nowNs, out: &sdpBuf)
                    if rc == P2pFFI.errBufTooSmall {
                        sdpBuf = [UInt8](repeating: 0, count: sdpBuf.count * 2)
                        continue
                    }
                    break
                }
                drainConn(cid)
            }
        case let .candidate(fromHex, candidate):
            if let cid = byPeerHex[fromHex], let handle = conns[cid]?.handle {
                P2pFFI.connOnRemoteCandidate(engine: engine, conn: handle, candidate: Array(candidate.utf8), nowNs: nowNs)
                drainConn(cid)
            }
        case let .reject(fromHex, reason, protocolName):
            if let cid = byPeerHex[fromHex],
               let conn = conns[cid],
               !conn.connected,
               (protocolName == nil || protocolName == conn.protocolName)
            {
                closeConn(cid, abortReason: reason)
            }
        case let .relayData(fromKey, payload):
            let fromHex = P2pCrypto.hexEncode(fromKey)
            if let cid = byPeerHex[fromHex], let handle = conns[cid]?.handle {
                P2pFFI.connOnRelay(engine: engine, conn: handle, data: payload, nowNs: nowNs)
                drainConn(cid)
                if flushConnTx(cid) { drainConn(cid) }
            }
        }
    }

    private func fireTimers() {
        let nowNs = P2pFFI.nowMonoNs()
        for cid in Array(conns.keys) {
            guard let handle = conns[cid]?.handle else { continue }
            let dl = P2pFFI.connNextDeadlineNs(engine: engine, conn: handle)
            if dl <= nowNs {
                P2pFFI.connOnTimer(engine: engine, conn: handle, nowNs: nowNs)
                drainConn(cid)
            }
            if flushConnTx(cid) {
                drainConn(cid)
            }
        }
    }

    private func flushConnTx(_ connID: UInt64) -> Bool {
        guard let conn = conns[connID] else { return false }
        let handle = conn.handle
        let entries = conn.streams.filter { $0.value.hasTxWork() }
        guard !entries.isEmpty else { return false }
        let nowNs = P2pFFI.nowMonoNs()
        var sentAny = false
        for (sid, shared) in entries {
            while let frame = shared.peekTxFront() {
                let rc = P2pFFI.connSend(engine: engine, conn: handle, streamID: sid, data: frame, nowNs: nowNs)
                if rc == P2pFFI.ok {
                    sentAny = true
                    if shared.popTxFront() {
                        P2pFFI.connCloseStream(engine: engine, conn: handle, streamID: sid, nowNs: nowNs)
                    }
                    continue
                }
                if rc == P2pFFI.errFull || rc == P2pFFI.errWouldBlock {
                    break
                }
                if rc == P2pFFI.errClosed {
                    shared.markConnClosed(reason: .remoteClose, retryable: true)
                } else {
                    shared.markReset(streamID: sid, code: 0)
                    P2pFFI.connResetStream(engine: engine, conn: handle, streamID: sid, code: 0, nowNs: nowNs)
                    sentAny = true
                }
                break
            }
            if shared.takePendingFinIfEmpty() {
                sentAny = true
                P2pFFI.connCloseStream(engine: engine, conn: handle, streamID: sid, nowNs: nowNs)
            }
            if shared.isEvictable() {
                evictStreamNow(connID: connID, streamID: sid)
            }
        }
        return sentAny
    }

    private func drainConn(_ connID: UInt64) {
        var needIceRestart = false
        var closedEvent: (CloseReason, Bool)?
        while true {
            guard let handle = conns[connID]?.handle else { return }
            let n = P2pFFI.connPollBatch(engine: engine, conn: handle, out: &pollBuf)
            if n == 0 { break }
            if n == P2pFFI.errBufTooSmall {
                pollBuf = [UInt8](repeating: 0, count: pollBuf.count * 2)
                continue
            }
            if n < 0 { break }
            let total = Int(n)
            var mismatch = false
            var actions = [PollAction]()
            pollBuf.withUnsafeBufferPointer { ptr in
                let slice = UnsafeBufferPointer(rebasing: ptr[0..<total])
                _ = try? P2pCodec.decodePollBatch(slice) { actions.append($0) }
            }
            for action in actions {
                switch action {
                case let .sendUdp(to, data):
                    udpRoutes[to] = connID
                    switch to {
                    case let .v4(ip, port): sendUdpV4(fd: udp4FD, ip: ip, port: port, data: data)
                    case let .v6(ip, port): sendUdpV6(fd: udp6FD, ip: ip, port: port, data: data)
                    }
                case let .sendRelay(data):
                    if let conn = conns[connID] {
                        signal.sendRelay(dstKey: conn.serverPub, payload: data)
                    }
                case let .sendSignal(kind, value):
                    if let conn = conns[connID] {
                        switch kind {
                        case "offer":
                            signal.sendSignal(.offer(to: conn.peerHex, sdp: value, protocolName: conn.protocolName))
                        case "answer":
                            signal.sendSignal(.answer(to: conn.peerHex, sdp: value))
                        case "ice_restart":
                            signal.sendSignal(.iceRestart(to: conn.peerHex, sdp: value))
                        case "candidate":
                            signal.sendSignal(.candidate(to: conn.peerHex, candidate: value))
                        default:
                            break
                        }
                    }
                case let .connected(peerKey):
                    if let conn = conns[connID] {
                        if let pk = peerKey, !P2pCrypto.ctEq(pk, conn.serverPub) {
                            mismatch = true
                            continue
                        }
                        conn.connected = true
                        if let reply = conn.connectReply, let life = conn.life {
                            conn.connectReply = nil
                            conn.life = nil
                            let p2pConn = P2pConn(
                                connID: conn.connID,
                                serverPub: conn.serverPub,
                                closed: conn.closed,
                                life: life
                            )
                            reply.send(.success(p2pConn))
                        }
                    }
                case .pathChanged, .streamOpened:
                    break
                case let .frame(streamID, data):
                    conns[connID]?.streams[streamID]?.pushRx(data)
                case let .streamHalfClosed(streamID):
                    if let s = conns[connID]?.streams[streamID] {
                        s.markRemoteEOF()
                        if s.isEvictable() { evictStreamNow(connID: connID, streamID: streamID) }
                    }
                case let .streamReset(streamID, code):
                    if let s = conns[connID]?.streams[streamID] {
                        s.markReset(streamID: streamID, code: code)
                        if s.isEvictable() { evictStreamNow(connID: connID, streamID: streamID) }
                    }
                case .halfClosed:
                    if let conn = conns[connID] {
                        for s in conn.streams.values { s.markRemoteEOF() }
                    }
                case let .closed(reason, retryable):
                    closedEvent = (reason, retryable)
                case .needIceRestart:
                    needIceRestart = true
                }
            }
            if mismatch {
                P2pFFI.connAbort(engine: engine, conn: handle, reason: CloseReason.identityMismatch.rawValue)
            }
            if let (reason, retryable) = closedEvent {
                finalizeConnRemoved(connID, reason: reason, retryable: retryable)
                return
            }
        }
        if needIceRestart {
            triggerIceRestart(connID)
        }
    }

    private func triggerIceRestart(_ connID: UInt64) {
        guard let handle = conns[connID]?.handle,
              let uRaw = try? P2pCrypto.randomBytes(count: 4),
              let pRaw = try? P2pCrypto.randomBytes(count: 12),
              let tieRaw = try? P2pCrypto.randomBytes(count: 8)
        else { return }
        let ufrag = Array(P2pCrypto.hexEncode(uRaw).utf8)
        let pwd = Array(P2pCrypto.hexEncode(pRaw).utf8)
        var tie: UInt64 = 0
        for i in 0..<8 { tie |= UInt64(tieRaw[i]) << UInt64(i * 8) }
        let nowNs = P2pFFI.nowMonoNs()
        while true {
            let rc = P2pFFI.connOnNetworkChange(
                engine: engine, conn: handle, ufrag: ufrag, pwd: pwd, tie: tie, nowNs: nowNs, out: &sdpBuf
            )
            if rc == P2pFFI.errBufTooSmall {
                sdpBuf = [UInt8](repeating: 0, count: sdpBuf.count * 2)
                continue
            }
            break
        }
        drainConn(connID)
    }

    private func computeWaitTimeoutMs() -> Int32 {
        var waitSec: TimeInterval?
        if let dl = signal.nextDeadline() {
            waitSec = max(0, dl.timeIntervalSinceNow)
        }
        var minNs = P2pFFI.noDeadline
        for conn in conns.values {
            let dl = P2pFFI.connNextDeadlineNs(engine: engine, conn: conn.handle)
            if dl < minNs { minNs = dl }
        }
        if minNs != P2pFFI.noDeadline {
            let nowNs = P2pFFI.nowMonoNs()
            let connSec = minNs <= nowNs ? 0 : TimeInterval(minNs - nowNs) / 1_000_000_000.0
            waitSec = waitSec.map { min($0, connSec) } ?? connSec
        }
        guard let sec = waitSec else { return -1 }
        if sec <= 0 { return 0 }
        let ms = ceil(sec * 1000.0)
        return ms >= Double(Int32.max) ? Int32.max : Int32(ms)
    }
}
