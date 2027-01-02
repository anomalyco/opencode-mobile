import Foundation

/// Verified `pair_found` rendezvous record from the signaling relay.
public struct PairFound: Sendable, Equatable {
    public let hostPub: [UInt8]
    public let status: PairStatus

    public init(hostPub: [UInt8], status: PairStatus) {
        self.hostPub = hostPub
        self.status = status
    }
}

enum SignalEvent: Sendable {
    case stateChanged(Bool)
    case offer(fromHex: String, sdp: String)
    case answer(fromHex: String, sdp: String)
    case iceRestart(fromHex: String, sdp: String)
    case candidate(fromHex: String, candidate: String)
    case reject(fromHex: String, reason: CloseReason, protocolName: String?)
    case relayData(fromKey: [UInt8], payload: [UInt8])
}

enum OutboundSignal: Sendable {
    case offer(to: String, sdp: String, protocolName: String?)
    case answer(to: String, sdp: String)
    case iceRestart(to: String, sdp: String)
    case candidate(to: String, candidate: String)
}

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

    func peek() -> T? {
        cond.lock()
        defer { cond.unlock() }
        return value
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

/// `URLSessionWebSocketTask`-backed signaling and binary-relay client.
final class P2pSignalClient: @unchecked Sendable {
    private static let relayBinTag: UInt8 = 0x01
    private static let relayBinHdrBytes = 33
    private static let maxRelayDataBytes = 65_536
    private static let connectTimeout: TimeInterval = 10
    private static let keepaliveInterval: TimeInterval = 30
    private static let minBackoffMs: UInt64 = 250
    private static let maxBackoffMs: UInt64 = 30_000

    private struct PendingLookup {
        let lookupPubHex: String
        let lookupPub: [UInt8]
        let reply: OneShot<Result<PairFound?, P2pError>>
    }

    private enum State {
        case disconnected(retryAt: Date, attempt: UInt32)
        case awaitingChallenge(deadline: Date, attempt: UInt32)
        case awaitingAuthed(deadline: Date, attempt: UInt32)
        case authed(nextPingAt: Date)
        case fatal(String)
        case closed
    }

    private let lock = NSLock()
    private let session: URLSession
    private let identity: P2pIdentity
    private let onWake: @Sendable () -> Void

    private var urls: [String]
    private var urlIndex = 0
    private var dialGen: UInt64 = 0
    private var state: State = .disconnected(retryAt: Date(), attempt: 0)
    private var task: URLSessionWebSocketTask?
    private var inFlightSends = 0
    private var events: [SignalEvent] = []
    private var readyWaiters: [OneShot<Result<Void, P2pError>>] = []
    private var pendingLookups: [PendingLookup] = []

    init(urls: [String], identity: P2pIdentity, onWake: @escaping @Sendable () -> Void) {
        self.urls = urls
        self.identity = identity
        self.onWake = onWake
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 0
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    var isAuthed: Bool {
        lock.lock()
        defer { lock.unlock() }
        if case .authed = state { return true }
        return false
    }

    var hasURLs: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !urls.isEmpty
    }

    var isFatal: Bool {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .fatal, .closed: return true
        default: return false
        }
    }

    var hasPendingWrites: Bool {
        lock.lock()
        defer { lock.unlock() }
        return inFlightSends > 0
    }

    func addRelays(_ newRelays: [String]) {
        lock.lock()
        var added = false
        for raw in newRelays {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !urls.contains(trimmed) {
                urls.append(trimmed)
                added = true
            }
        }
        if added, case .disconnected = state {
            state = .disconnected(retryAt: Date(), attempt: 0)
        }
        lock.unlock()
    }

    func waitReady(_ reply: OneShot<Result<Void, P2pError>>) {
        lock.lock()
        switch state {
        case .authed:
            lock.unlock()
            reply.send(.success(()))
        case let .fatal(msg):
            lock.unlock()
            reply.send(.failure(.signal(code: "fatal", message: msg)))
        case .closed:
            lock.unlock()
            reply.send(.failure(.connectFailed("signal client closed")))
        default:
            if urls.isEmpty {
                lock.unlock()
                reply.send(.failure(.connectFailed("no relay URLs configured")))
            } else {
                readyWaiters.append(reply)
                lock.unlock()
            }
        }
    }

    @discardableResult
    func sendSignal(_ msg: OutboundSignal) -> Bool {
        var obj: [String: Any]
        switch msg {
        case let .offer(to, sdp, proto):
            obj = ["type": "offer", "to": to, "sdp": sdp]
            if let proto { obj["protocol"] = proto }
        case let .answer(to, sdp):
            obj = ["type": "answer", "to": to, "sdp": sdp]
        case let .iceRestart(to, sdp):
            obj = ["type": "ice_restart", "to": to, "sdp": sdp]
        case let .candidate(to, candidate):
            obj = ["type": "candidate", "to": to, "candidate": candidate]
        }
        guard let text = Self.encodeJSON(obj) else { return false }
        return sendMessage(.string(text), requireAuthed: true)
    }

    @discardableResult
    func sendRelay(dstKey: [UInt8], payload: [UInt8]) -> Bool {
        guard dstKey.count == 32, payload.count <= Self.maxRelayDataBytes else { return false }
        var frame = Data(capacity: Self.relayBinHdrBytes + payload.count)
        frame.append(Self.relayBinTag)
        frame.append(contentsOf: dstKey)
        frame.append(contentsOf: payload)
        return sendMessage(.data(frame), requireAuthed: true)
    }

    func sendPairLookup(lookupPub: [UInt8], reply: OneShot<Result<PairFound?, P2pError>>) {
        let hex = P2pCrypto.hexEncode(lookupPub)
        guard let text = Self.encodeJSON(["type": "pair_lookup", "lookup_pub_hex": hex]) else {
            reply.send(.failure(.invalidArgument("failed to encode pair_lookup")))
            return
        }
        lock.lock()
        guard case .authed = state, let active = task else {
            lock.unlock()
            reply.send(.failure(.signal(code: "not_authed", message: "relay signaling not authenticated")))
            return
        }
        let gen = dialGen
        pendingLookups.append(PendingLookup(lookupPubHex: hex, lookupPub: lookupPub, reply: reply))
        inFlightSends += 1
        lock.unlock()

        active.send(.string(text)) { [weak self] error in
            self?.finishSend(gen: gen, error: error)
        }
    }

    func nextDeadline() -> Date? {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case let .disconnected(retryAt, _):
            return urls.isEmpty ? nil : retryAt
        case let .awaitingChallenge(deadline, _), let .awaitingAuthed(deadline, _):
            return deadline
        case let .authed(nextPingAt):
            return nextPingAt
        case .fatal, .closed:
            return nil
        }
    }

    /// Drives reconnects, auth timeouts, and keepalive pings, returning queued events.
    func poll(now: Date = Date()) -> [SignalEvent] {
        var pingTask: (URLSessionWebSocketTask, UInt64)?
        lock.lock()
        switch state {
        case .closed, .fatal:
            break
        case let .disconnected(retryAt, attempt):
            if !urls.isEmpty && now >= retryAt {
                startDialLocked(attempt: attempt, now: now)
            }
        case let .awaitingChallenge(deadline, _), let .awaitingAuthed(deadline, _):
            if now >= deadline {
                dropAndBackoffLocked(now: now, reason: "signal auth timed out")
            }
        case let .authed(nextPingAt):
            if now >= nextPingAt, let active = task {
                state = .authed(nextPingAt: now.addingTimeInterval(Self.keepaliveInterval))
                inFlightSends += 1
                pingTask = (active, dialGen)
            }
        }
        let drained = events
        events.removeAll(keepingCapacity: true)
        lock.unlock()

        if let (active, gen) = pingTask {
            active.send(.string(#"{"type":"ping"}"#)) { [weak self] error in
                self?.finishSend(gen: gen, error: error)
            }
        }
        return drained
    }

    func close() {
        lock.lock()
        if case .closed = state {
            lock.unlock()
            return
        }
        dialGen &+= 1
        state = .closed
        let old = task
        task = nil
        let waiters = readyWaiters
        readyWaiters.removeAll()
        let lookups = pendingLookups
        pendingLookups.removeAll()
        lock.unlock()

        old?.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
        for w in waiters {
            w.send(.failure(.connectFailed("signal client closed")))
        }
        for p in lookups {
            p.reply.send(.failure(.signal(code: "closed", message: "signal client closed")))
        }
    }

    // MARK: - Private

    static func encodeJSON(_ obj: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func validatedWebSocketURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss",
              let host = url.host,
              !host.isEmpty
        else { return nil }
        return url
    }

    private func sendMessage(_ msg: URLSessionWebSocketTask.Message, requireAuthed: Bool) -> Bool {
        lock.lock()
        if requireAuthed {
            guard case .authed = state else {
                lock.unlock()
                return false
            }
        }
        guard let active = task else {
            lock.unlock()
            return false
        }
        let gen = dialGen
        inFlightSends += 1
        lock.unlock()

        active.send(msg) { [weak self] error in
            self?.finishSend(gen: gen, error: error)
        }
        return true
    }

    private func finishSend(gen: UInt64, error: Error?) {
        var shouldWake = false
        lock.lock()
        if inFlightSends > 0 { inFlightSends -= 1 }
        if let error, gen == dialGen {
            dropAndBackoffLocked(now: Date(), reason: error.localizedDescription)
            shouldWake = true
        }
        lock.unlock()
        if shouldWake { onWake() }
    }

    private func startDialLocked(attempt: UInt32, now: Date) {
        guard !urls.isEmpty else { return }
        let rawURL = urls[urlIndex % urls.count]
        guard let url = Self.validatedWebSocketURL(rawURL) else {
            scheduleReconnectLocked(attempt: attempt, now: now)
            return
        }
        dialGen &+= 1
        let gen = dialGen
        let ws = session.webSocketTask(with: url)
        ws.maximumMessageSize = Self.relayBinHdrBytes + Self.maxRelayDataBytes + 4096
        task = ws
        state = .awaitingChallenge(deadline: now.addingTimeInterval(Self.connectTimeout), attempt: attempt)
        ws.resume()
        receiveNext(task: ws, gen: gen)
    }

    private func receiveNext(task ws: URLSessionWebSocketTask, gen: UInt64) {
        ws.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(message):
                let keepGoing = self.handleMessage(message, gen: gen)
                if keepGoing {
                    self.receiveNext(task: ws, gen: gen)
                }
            case let .failure(error):
                self.handleReceiveFailure(ws: ws, gen: gen, error: error)
            }
        }
    }

    private func handleReceiveFailure(ws: URLSessionWebSocketTask, gen: UInt64, error: Error) {
        let reasonText = ws.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        lock.lock()
        guard gen == dialGen else {
            lock.unlock()
            return
        }
        if reasonText == "duplicate_login" || reasonText == "auth_failed" {
            failFatalLocked(code: reasonText, message: "relay rejected authentication")
        } else {
            let msg = reasonText.isEmpty ? error.localizedDescription : reasonText
            dropAndBackoffLocked(now: Date(), reason: msg)
        }
        lock.unlock()
        onWake()
    }

    private func handleMessage(_ message: URLSessionWebSocketTask.Message, gen: UInt64) -> Bool {
        var authToSend: (URLSessionWebSocketTask, String)?
        var shouldWake = false
        var keepGoing = true

        lock.lock()
        guard gen == dialGen else {
            lock.unlock()
            return false
        }
        let now = Date()
        switch message {
        case let .string(text):
            authToSend = handleTextLocked(text, now: now, shouldWake: &shouldWake)
        case let .data(data):
            if data.count >= Self.relayBinHdrBytes,
               data.count <= Self.relayBinHdrBytes + Self.maxRelayDataBytes,
               data.first == Self.relayBinTag
            {
                let bytes = Array(data)
                let fromKey = Array(bytes[1..<Self.relayBinHdrBytes])
                let payload = Array(bytes[Self.relayBinHdrBytes..<bytes.count])
                events.append(.relayData(fromKey: fromKey, payload: payload))
                shouldWake = true
            }
        @unknown default:
            break
        }
        if task == nil || gen != dialGen {
            keepGoing = false
        }
        lock.unlock()

        if let (active, authText) = authToSend {
            active.send(.string(authText)) { [weak self] error in
                self?.finishSend(gen: gen, error: error)
            }
        }
        if shouldWake { onWake() }
        return keepGoing
    }

    private func handleTextLocked(
        _ raw: String,
        now: Date,
        shouldWake: inout Bool
    ) -> (URLSessionWebSocketTask, String)? {
        guard let data = raw.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let kind = obj["type"] as? String
        else {
            return nil
        }

        switch kind {
        case "challenge":
            guard let nonceHex = obj["nonce_hex"] as? String,
                  let nonce = try? P2pCrypto.hexDecodeExact(nonceHex, count: 32),
                  let preimage = try? P2pCrypto.buildAuthMessage(nonce: nonce),
                  let sig = try? identity.sign(preimage),
                  let authText = Self.encodeJSON([
                      "type": "auth",
                      "peer_key_hex": identity.idHex,
                      "sig_hex": P2pCrypto.hexEncode(sig),
                  ]),
                  let active = task
            else {
                return nil
            }
            let attempt: UInt32
            if case let .awaitingChallenge(_, a) = state { attempt = a } else { attempt = 0 }
            state = .awaitingAuthed(deadline: now.addingTimeInterval(Self.connectTimeout), attempt: attempt)
            inFlightSends += 1
            shouldWake = true
            return (active, authText)

        case "authed":
            state = .authed(nextPingAt: now.addingTimeInterval(Self.keepaliveInterval))
            let waiters = readyWaiters
            readyWaiters.removeAll()
            for w in waiters { w.send(.success(())) }
            events.append(.stateChanged(true))
            shouldWake = true

        case "offer":
            if let from = obj["from"] as? String, let sdp = obj["sdp"] as? String {
                events.append(.offer(fromHex: from.lowercased(), sdp: sdp))
                shouldWake = true
            }

        case "answer":
            if let from = obj["from"] as? String, let sdp = obj["sdp"] as? String {
                events.append(.answer(fromHex: from.lowercased(), sdp: sdp))
                shouldWake = true
            }

        case "ice_restart":
            if let from = obj["from"] as? String, let sdp = obj["sdp"] as? String {
                events.append(.iceRestart(fromHex: from.lowercased(), sdp: sdp))
                shouldWake = true
            }

        case "candidate":
            if let from = obj["from"] as? String, let cand = obj["candidate"] as? String {
                events.append(.candidate(fromHex: from.lowercased(), candidate: cand))
                shouldWake = true
            }

        case "reject":
            if let from = obj["from"] as? String,
               let num = obj["reason"] as? NSNumber,
               CFGetTypeID(num) != CFBooleanGetTypeID(),
               num.int64Value >= 0, num.int64Value <= 255
            {
                let proto = obj["protocol"] as? String
                events.append(.reject(
                    fromHex: from.lowercased(),
                    reason: CloseReason.fromCode(UInt8(num.int64Value)),
                    protocolName: proto
                ))
                shouldWake = true
            }

        case "pair_found":
            handlePairFoundLocked(obj)

        case "error":
            let code = (obj["code"] as? String) ?? "unknown"
            let message = (obj["message"] as? String) ?? ""
            if code == "auth_failed" || code == "duplicate_login" {
                failFatalLocked(code: code, message: message)
                shouldWake = true
                return nil
            }
            if code == "not_found" {
                if !pendingLookups.isEmpty {
                    let pending = pendingLookups.removeFirst()
                    pending.reply.send(.success(nil))
                }
                return nil
            }
            if (code == "invalid_message" || code == "rate_limited"), !pendingLookups.isEmpty {
                let pending = pendingLookups.removeFirst()
                pending.reply.send(.failure(.signal(code: code, message: message)))
            }

        default:
            break
        }
        return nil
    }

    private func handlePairFoundLocked(_ obj: [String: Any]) {
        guard let lpHex = obj["lookup_pub_hex"] as? String,
              let pkHex = obj["peer_key_hex"] as? String,
              let sigHex = obj["sig_hex"] as? String,
              let seqNum = obj["seq"] as? NSNumber,
              CFGetTypeID(seqNum) != CFBooleanGetTypeID(),
              seqNum.doubleValue >= 0,
              let statusStr = obj["status"] as? String,
              let status = PairStatus.parse(statusStr)
        else {
            return
        }
        let seq = seqNum.uint64Value
        let lpLower = lpHex.lowercased()
        guard let idx = pendingLookups.firstIndex(where: { $0.lookupPubHex == lpLower }) else {
            return
        }
        let pending = pendingLookups.remove(at: idx)
        guard let hostPub = try? P2pCrypto.hexDecodeExact(pkHex, count: 32),
              let sig = try? P2pCrypto.hexDecodeExact(sigHex, count: 64),
              let preimage = try? P2pCrypto.buildPairPublishMessage(seq: seq, status: status, hostPub: hostPub)
        else {
            pending.reply.send(.failure(.signal(code: "invalid_format", message: "malformed pair_found hex")))
            return
        }
        guard P2pCrypto.verifyEd25519Strict(publicKey: pending.lookupPub, message: preimage, signature: sig) else {
            pending.reply.send(.failure(.signal(code: "invalid_signature", message: "pair_found signature verification failed")))
            return
        }
        pending.reply.send(.success(PairFound(hostPub: hostPub, status: status)))
    }

    private func scheduleReconnectLocked(attempt: UInt32, now: Date) {
        let nextAttempt: UInt32
        let delay: TimeInterval
        if urls.count > 1 {
            urlIndex = (urlIndex + 1) % urls.count
            if urlIndex == 0 {
                nextAttempt = attempt == UInt32.max ? attempt : attempt + 1
                delay = Self.backoffDelay(attempt: attempt)
            } else {
                nextAttempt = attempt
                delay = 0
            }
        } else {
            nextAttempt = attempt == UInt32.max ? attempt : attempt + 1
            delay = Self.backoffDelay(attempt: attempt)
        }
        state = .disconnected(retryAt: now.addingTimeInterval(delay), attempt: nextAttempt)
    }

    private func dropAndBackoffLocked(now: Date, reason: String) {
        let wasAuthed: Bool
        let attempt: UInt32
        switch state {
        case .authed:
            wasAuthed = true
            attempt = 0
        case let .disconnected(_, a), let .awaitingChallenge(_, a), let .awaitingAuthed(_, a):
            wasAuthed = false
            attempt = a
        case .fatal, .closed:
            return
        }
        dialGen &+= 1
        let old = task
        task = nil
        old?.cancel()
        let lookups = pendingLookups
        pendingLookups.removeAll()
        for p in lookups {
            p.reply.send(.failure(.signal(code: "disconnected", message: reason)))
        }
        if wasAuthed {
            events.append(.stateChanged(false))
        }
        scheduleReconnectLocked(attempt: attempt, now: now)
    }

    private func failFatalLocked(code: String, message: String) {
        let wasAuthed: Bool
        if case .authed = state { wasAuthed = true } else { wasAuthed = false }
        dialGen &+= 1
        let old = task
        task = nil
        old?.cancel()
        state = .fatal("\(code): \(message)")
        if wasAuthed {
            events.append(.stateChanged(false))
        }
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for w in waiters {
            w.send(.failure(.signal(code: code, message: message)))
        }
        let lookups = pendingLookups
        pendingLookups.removeAll()
        for p in lookups {
            p.reply.send(.failure(.signal(code: code, message: message)))
        }
    }

    private static func backoffDelay(attempt: UInt32) -> TimeInterval {
        let shift = min(attempt, 10)
        let cap = min(minBackoffMs &<< UInt64(shift), maxBackoffMs)
        let jitter = UInt64((try? P2pCrypto.randomBytes(count: 1).first) ?? 128)
        let ms = max(minBackoffMs / 2, cap / 2 + (cap / 2) * jitter / 255)
        return TimeInterval(ms) / 1000.0
    }
}
