import Foundation

/// Minimal bidirectional byte-stream abstraction satisfied by `P2pStream` (and in-memory test streams).
public protocol P2pByteStream: AnyObject, Sendable {
    func writeAll(_ bytes: [UInt8]) throws
    /// Reads up to `maxBytes`. Returns an empty array on clean remote EOF.
    func read(maxBytes: Int, timeout: TimeInterval?) throws -> [UInt8]
    func halfClose()
    func reset(code: UInt16)
}

/// Shared RX/TX queue state between a `P2pStream` handle and the `P2pEndpoint` driver thread.
final class StreamShared: @unchecked Sendable {
    private static let maxTxQueuedBytes = 4 * 1024 * 1024

    private let cond = NSCondition()
    private var rxQueue: [[UInt8]] = []
    private var rxOffset = 0
    private var remoteEOF = false
    private var rxError: P2pError?

    private var txQueue: [[UInt8]] = []
    private var txQueuedBytes = 0
    private var localHalfClosed = false
    private var finPending = false
    private var localReset = false
    private var handleDropped = false

    func pushRx(_ data: [UInt8]) {
        cond.lock()
        if !handleDropped && !localReset && !remoteEOF && rxError == nil && !data.isEmpty {
            rxQueue.append(data)
            cond.broadcast()
        }
        cond.unlock()
    }

    func markRemoteEOF() {
        cond.lock()
        remoteEOF = true
        cond.broadcast()
        cond.unlock()
    }

    func markReset(streamID: UInt16, code: UInt16) {
        cond.lock()
        if rxError == nil {
            rxError = .streamReset(streamID: streamID, code: code)
        }
        txQueue.removeAll()
        txQueuedBytes = 0
        finPending = false
        cond.broadcast()
        cond.unlock()
    }

    func markConnClosed(reason: CloseReason, retryable: Bool) {
        cond.lock()
        if rxError == nil {
            rxError = .closed(reason: reason, retryable: retryable)
        }
        txQueue.removeAll()
        txQueuedBytes = 0
        finPending = false
        cond.broadcast()
        cond.unlock()
    }

    func hasTxWork() -> Bool {
        cond.lock()
        defer { cond.unlock() }
        return !txQueue.isEmpty || finPending
    }

    func peekTxFront() -> [UInt8]? {
        cond.lock()
        defer { cond.unlock() }
        return txQueue.first
    }

    /// Pops the front TX frame and returns `true` if a pending FIN should now be sent.
    func popTxFront() -> Bool {
        cond.lock()
        defer { cond.unlock() }
        if !txQueue.isEmpty {
            let removed = txQueue.removeFirst()
            txQueuedBytes = max(0, txQueuedBytes - removed.count)
        }
        let sendFin = txQueue.isEmpty && finPending
        if sendFin { finPending = false }
        cond.broadcast()
        return sendFin
    }

    func takePendingFinIfEmpty() -> Bool {
        cond.lock()
        defer { cond.unlock() }
        if txQueue.isEmpty && finPending {
            finPending = false
            return true
        }
        return false
    }

    func isEvictable() -> Bool {
        cond.lock()
        defer { cond.unlock() }
        return handleDropped && txQueue.isEmpty && !finPending
            && (localReset || (localHalfClosed && (remoteEOF || rxError != nil)))
    }

    func isOpen() -> Bool {
        cond.lock()
        defer { cond.unlock() }
        return !localReset && rxError == nil && !(localHalfClosed && remoteEOF)
    }

    func enqueueFrame(_ frame: [UInt8], timeout: TimeInterval?) throws {
        cond.lock()
        defer { cond.unlock() }
        let deadline = timeout.map { Date(timeIntervalSinceNow: max(0, $0)) }
        while true {
            if let err = rxError { throw err }
            if localReset || localHalfClosed {
                throw P2pError.closed(reason: .localClose, retryable: false)
            }
            if txQueuedBytes == 0 || txQueuedBytes + frame.count <= Self.maxTxQueuedBytes {
                txQueue.append(frame)
                txQueuedBytes += frame.count
                return
            }
            if let deadline {
                if Date() >= deadline { throw P2pError.timeout("p2p stream write") }
                _ = cond.wait(until: deadline)
            } else {
                cond.wait()
            }
        }
    }

    func readFrame(timeout: TimeInterval?) throws -> (frame: [UInt8]?, consumed: Int) {
        cond.lock()
        defer { cond.unlock() }
        let deadline = timeout.map { Date(timeIntervalSinceNow: max(0, $0)) }
        while true {
            if !rxQueue.isEmpty {
                let first = rxQueue.removeFirst()
                let slice = rxOffset == 0 ? first : Array(first[rxOffset..<first.count])
                rxOffset = 0
                return (slice, slice.count)
            }
            if remoteEOF { return (nil, 0) }
            if let err = rxError { throw err }
            if localReset { throw P2pError.closed(reason: .localClose, retryable: false) }
            if let deadline {
                if Date() >= deadline { throw P2pError.timeout("p2p stream read") }
                _ = cond.wait(until: deadline)
            } else {
                cond.wait()
            }
        }
    }

    func readBytes(maxBytes: Int, timeout: TimeInterval?) throws -> [UInt8] {
        guard maxBytes > 0 else { return [] }
        cond.lock()
        defer { cond.unlock() }
        let deadline = timeout.map { Date(timeIntervalSinceNow: max(0, $0)) }
        while true {
            if !rxQueue.isEmpty {
                let first = rxQueue[0]
                let avail = first.count - rxOffset
                let take = min(avail, maxBytes)
                let out = Array(first[rxOffset..<(rxOffset + take)])
                if rxOffset + take >= first.count {
                    rxQueue.removeFirst()
                    rxOffset = 0
                } else {
                    rxOffset += take
                }
                return out
            }
            if remoteEOF { return [] }
            if let err = rxError { throw err }
            if localReset { throw P2pError.closed(reason: .localClose, retryable: false) }
            if let deadline {
                if Date() >= deadline { throw P2pError.timeout("p2p stream read") }
                _ = cond.wait(until: deadline)
            } else {
                cond.wait()
            }
        }
    }

    enum HalfCloseAction { case none, closeNow, flushTx }

    func beginHalfClose() -> HalfCloseAction {
        cond.lock()
        defer { cond.unlock() }
        if localHalfClosed || localReset { return .none }
        localHalfClosed = true
        if txQueue.isEmpty {
            return .closeNow
        }
        finPending = true
        return .flushTx
    }

    func beginReset() -> Bool {
        cond.lock()
        defer { cond.unlock() }
        if localReset { return false }
        localReset = true
        localHalfClosed = true
        txQueue.removeAll()
        txQueuedBytes = 0
        finPending = false
        rxQueue.removeAll()
        rxOffset = 0
        cond.broadcast()
        return true
    }

    enum DropAction { case reset, closeNow, flushTx, evict, none }

    func beginDrop() -> DropAction {
        cond.lock()
        defer { cond.unlock() }
        handleDropped = true
        rxQueue.removeAll()
        rxOffset = 0
        if localReset {
            return .evict
        }
        if !remoteEOF && rxError == nil {
            localReset = true
            localHalfClosed = true
            txQueue.removeAll()
            txQueuedBytes = 0
            finPending = false
            cond.broadcast()
            return .reset
        }
        if !localHalfClosed {
            localHalfClosed = true
            if txQueue.isEmpty {
                return .closeNow
            }
            finPending = true
            return .flushTx
        }
        if txQueue.isEmpty && !finPending {
            return .evict
        }
        return .none
    }
}

/// Multiplexed bidirectional stream over a `blood-p2p` connection.
public final class P2pStream: P2pByteStream, @unchecked Sendable {
    public let connID: UInt64
    public let streamID: UInt16
    private let shared: StreamShared
    private let sendCmd: @Sendable (DriverCmd) -> Void
    private let connLife: ConnLifetime

    init(
        connID: UInt64,
        streamID: UInt16,
        shared: StreamShared,
        sendCmd: @escaping @Sendable (DriverCmd) -> Void,
        connLife: ConnLifetime
    ) {
        self.connID = connID
        self.streamID = streamID
        self.shared = shared
        self.sendCmd = sendCmd
        self.connLife = connLife
    }

    public var isOpen: Bool { shared.isOpen() }

    /// Writes a single application frame (preserving frame boundaries; `<= maxFrameBytes`).
    public func writeFrame(_ frame: [UInt8], timeout: TimeInterval? = 30) throws {
        guard frame.count <= P2pConstants.maxFrameBytes else {
            throw P2pError.invalidArgument("frame exceeds maxFrameBytes (\(frame.count))")
        }
        try shared.enqueueFrame(frame, timeout: timeout)
        sendCmd(.flushTx(connID: connID))
    }

    /// Reads one complete application frame, or `nil` on remote EOF.
    public func readFrame(timeout: TimeInterval? = nil) throws -> [UInt8]? {
        let (frame, consumed) = try shared.readFrame(timeout: timeout)
        if consumed > 0 {
            sendCmd(.rxConsumed(connID: connID, streamID: streamID, bytes: UInt64(consumed)))
        }
        return frame
    }

    /// Writes all bytes, splitting into `<= maxFrameBytes` frames.
    public func writeAll(_ bytes: [UInt8]) throws {
        guard !bytes.isEmpty else { return }
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + P2pConstants.maxFrameBytes, bytes.count)
            try shared.enqueueFrame(Array(bytes[offset..<end]), timeout: 30)
            sendCmd(.flushTx(connID: connID))
            offset = end
        }
    }

    /// Reads up to `maxBytes` of stream payload; returns `[]` on clean remote EOF.
    public func read(maxBytes: Int = 65_536, timeout: TimeInterval? = nil) throws -> [UInt8] {
        let out = try shared.readBytes(maxBytes: maxBytes, timeout: timeout)
        if !out.isEmpty {
            sendCmd(.rxConsumed(connID: connID, streamID: streamID, bytes: UInt64(out.count)))
        }
        return out
    }

    public func halfClose() {
        switch shared.beginHalfClose() {
        case .none:
            break
        case .closeNow:
            sendCmd(.closeStream(connID: connID, streamID: streamID, evict: false))
        case .flushTx:
            sendCmd(.flushTx(connID: connID))
        }
    }

    public func reset(code: UInt16 = 0) {
        if shared.beginReset() {
            sendCmd(.resetStream(connID: connID, streamID: streamID, code: code, evict: false))
        }
    }

    deinit {
        switch shared.beginDrop() {
        case .reset:
            sendCmd(.resetStream(connID: connID, streamID: streamID, code: 0, evict: true))
        case .closeNow:
            sendCmd(.closeStream(connID: connID, streamID: streamID, evict: true))
        case .flushTx:
            sendCmd(.flushTx(connID: connID))
        case .evict:
            sendCmd(.evictStream(connID: connID, streamID: streamID))
        case .none:
            break
        }
        _ = connLife
    }
}
