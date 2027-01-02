import Darwin
import Foundation

/// Handle returned by `P2pWebSocketTunnel.start`.
public struct P2pWebSocketTunnelHandle: Sendable {
    public let localURL: URL
    public let tokenHeaderName: String
    public let tokenValue: String
    public let cancel: @Sendable () -> Void

    public init(
        localURL: URL,
        tokenHeaderName: String,
        tokenValue: String,
        cancel: @escaping @Sendable () -> Void
    ) {
        self.localURL = localURL
        self.tokenHeaderName = tokenHeaderName
        self.tokenValue = tokenValue
        self.cancel = cancel
    }
}

/// One-shot `127.0.0.1:0` POSIX TCP bridge for `URLSessionWebSocketTask` (which bypasses `URLProtocol`).
/// Accepts a single local connection (5s timeout), immediately closes the listening socket,
/// verifies and strips `X-OpenCode-P2P-Bridge: <token>`, rewrites `Host:` to `<64-hex>.p2p`,
/// and pipes bytes bidirectionally over a `P2pByteStream`.
public enum P2pWebSocketTunnel {
    public static let tokenHeaderName = "X-OpenCode-P2P-Bridge"
    private static let acceptTimeoutMs: Int32 = 5_000
    private static let maxHeaderBytes = 64 * 1024

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var listenFD: Int32
        private var clientFD: Int32 = -1
        private var stream: P2pByteStream?

        init(listenFD: Int32) {
            self.listenFD = listenFD
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func takeListenFD() -> Int32 {
            lock.lock()
            defer { lock.unlock() }
            let fd = listenFD
            listenFD = -1
            return fd
        }

        func setClientFD(_ fd: Int32) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { return false }
            clientFD = fd
            return true
        }

        func setStream(_ s: P2pByteStream) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { return false }
            stream = s
            return true
        }

        func cancel() {
            lock.lock()
            if cancelled {
                lock.unlock()
                return
            }
            cancelled = true
            let lfd = listenFD
            listenFD = -1
            let cfd = clientFD
            clientFD = -1
            let s = stream
            stream = nil
            lock.unlock()

            if lfd >= 0 { Darwin.close(lfd) }
            if cfd >= 0 {
                Darwin.shutdown(cfd, SHUT_RDWR)
                Darwin.close(cfd)
            }
            s?.reset(code: 0)
        }
    }

    public static func start(
        serverPubHex: String,
        pathAndQuery: String,
        openStream: @escaping @Sendable () throws -> P2pByteStream
    ) throws -> P2pWebSocketTunnelHandle {
        let normalizedHex = serverPubHex.lowercased()
        _ = try P2pCrypto.hexDecodeExact(normalizedHex, count: 32)
        let virtualHost = "\(normalizedHex).p2p"
        let token = P2pCrypto.hexEncode(try P2pCrypto.randomBytes(count: 16))

        let lfd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard lfd >= 0 else {
            throw P2pError.connectFailed("failed to create loopback socket")
        }
        var one: Int32 = 1
        setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(lfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(lfd, 1) == 0 else {
            Darwin.close(lfd)
            throw P2pError.connectFailed("failed to bind loopback socket")
        }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(lfd, $0, &len)
            }
        }
        guard named == 0 else {
            Darwin.close(lfd)
            throw P2pError.connectFailed("failed to read loopback port")
        }
        let port = UInt16(bigEndian: local.sin_port)
        let suffix = pathAndQuery.hasPrefix("/") ? pathAndQuery : "/\(pathAndQuery)"
        guard let localURL = URL(string: "ws://127.0.0.1:\(port)\(suffix)") else {
            Darwin.close(lfd)
            throw P2pError.invalidArgument("invalid WebSocket tunnel path")
        }

        let state = State(listenFD: lfd)
        let queue = DispatchQueue(label: "ai.opencode.p2p.ws-tunnel", attributes: .concurrent)
        queue.async {
            runAcceptAndBridge(
                state: state,
                listenFD: lfd,
                expectedToken: token,
                virtualHost: virtualHost,
                queue: queue,
                openStream: openStream
            )
        }

        return P2pWebSocketTunnelHandle(
            localURL: localURL,
            tokenHeaderName: tokenHeaderName,
            tokenValue: token,
            cancel: { state.cancel() }
        )
    }

    private static func runAcceptAndBridge(
        state: State,
        listenFD: Int32,
        expectedToken: String,
        virtualHost: String,
        queue: DispatchQueue,
        openStream: @escaping @Sendable () throws -> P2pByteStream
    ) {
        var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
        let prc = Darwin.poll(&pfd, 1, acceptTimeoutMs)
        let cfd: Int32
        if prc > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
            var peer = sockaddr_in()
            var plen = socklen_t(MemoryLayout<sockaddr_in>.size)
            cfd = withUnsafeMutablePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &plen)
                }
            }
        } else {
            cfd = -1
        }
        // Immediately close the listening socket after at most one accept.
        let taken = state.takeListenFD()
        if taken >= 0 { Darwin.close(taken) }

        guard cfd >= 0 else {
            state.cancel()
            return
        }
        var one: Int32 = 1
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        guard state.setClientFD(cfd) else {
            Darwin.close(cfd)
            return
        }

        // Read HTTP upgrade request header block.
        var headerBuf = [UInt8]()
        var scratch = [UInt8](repeating: 0, count: 4096)
        var headerEnd: Int?
        while headerEnd == nil {
            var rpfd = pollfd(fd: cfd, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&rpfd, 1, acceptTimeoutMs) > 0 else {
                state.cancel()
                return
            }
            let n = Darwin.recv(cfd, &scratch, scratch.count, 0)
            if n <= 0 {
                state.cancel()
                return
            }
            headerBuf.append(contentsOf: scratch[0..<n])
            if let idx = P2pHTTP1.findCRLFCRLF(headerBuf) {
                headerEnd = idx
            } else if headerBuf.count > maxHeaderBytes {
                state.cancel()
                return
            }
        }

        guard let end = headerEnd,
              let rewritten = rewriteUpgradeHeaders(
                  Array(headerBuf[0..<end]),
                  expectedToken: expectedToken,
                  virtualHost: virtualHost
              )
        else {
            let resp = Array("HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8)
            _ = writeAllFD(cfd, resp)
            state.cancel()
            return
        }
        let trailing = Array(headerBuf[(end + 4)..<headerBuf.count])

        let stream: P2pByteStream
        do {
            stream = try openStream()
        } catch {
            let resp = Array("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8)
            _ = writeAllFD(cfd, resp)
            state.cancel()
            return
        }
        guard state.setStream(stream) else {
            stream.reset(code: 0)
            return
        }

        do {
            try stream.writeAll(rewritten)
            if !trailing.isEmpty {
                try stream.writeAll(trailing)
            }
        } catch {
            state.cancel()
            return
        }

        // Stream -> TCP
        queue.async {
            defer { state.cancel() }
            while !state.isCancelled {
                do {
                    let chunk = try stream.read(maxBytes: 65_536, timeout: nil)
                    if chunk.isEmpty { return }
                    if !writeAllFD(cfd, chunk) { return }
                } catch {
                    return
                }
            }
        }

        // TCP -> Stream
        defer { state.cancel() }
        var buf = [UInt8](repeating: 0, count: 32 * 1024)
        while !state.isCancelled {
            let n = Darwin.recv(cfd, &buf, buf.count, 0)
            if n <= 0 {
                stream.halfClose()
                return
            }
            do {
                try stream.writeAll(Array(buf[0..<n]))
            } catch {
                return
            }
        }
    }

    /// Verifies and strips `X-OpenCode-P2P-Bridge`, rewrites `Host:` to `virtualHost`,
    /// and strips `Origin` / `Sec-Fetch-*`.
    public static func rewriteUpgradeHeaders(
        _ headerBytes: [UInt8],
        expectedToken: String,
        virtualHost: String
    ) -> [UInt8]? {
        let text = String(decoding: headerBytes, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else { return nil }

        let expectedBytes = Array(expectedToken.utf8)
        var verified = false
        var out = [requestLine, "Host: \(virtualHost)"]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            let lower = name.lowercased()
            if lower == tokenHeaderName.lowercased() {
                if P2pCrypto.ctEq(Array(value.utf8), expectedBytes) {
                    verified = true
                }
                continue
            }
            if lower == "host" || lower == "origin" || lower.hasPrefix("sec-fetch-") {
                continue
            }
            out.append("\(name): \(value)")
        }
        guard verified else { return nil }
        return Array((out.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    private static func writeAllFD(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var sent = 0
        return bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            while sent < bytes.count {
                let n = Darwin.send(fd, base.advanced(by: sent), bytes.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                sent += n
            }
            return true
        }
    }
}
