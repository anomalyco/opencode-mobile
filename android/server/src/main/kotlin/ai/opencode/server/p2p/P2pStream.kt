package ai.opencode.server.p2p

import java.io.Closeable
import java.io.IOException
import java.io.InputStream
import java.io.InterruptedIOException
import java.io.OutputStream
import java.net.SocketException
import java.net.SocketTimeoutException
import java.util.ArrayDeque
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock
import kotlin.time.Duration

private const val MAX_TX_QUEUE_BYTES = 2 * 1024 * 1024
private const val RX_CREDIT_BATCH_BYTES = 32L * 1024L

internal sealed interface StreamFailure {
    data class Reset(val streamId: Int, val code: Int) : StreamFailure
    data class ConnClosed(val reason: CloseReason, val retryable: Boolean) : StreamFailure

    fun toIOException(): IOException = when (this) {
        is Reset -> SocketException("p2p stream $streamId reset (code $code)")
        is ConnClosed -> when (reason) {
            CloseReason.Revoked, CloseReason.PolicyDenied, CloseReason.IdentityMismatch ->
                P2pAuthRejectedException(reason, P2pError.Closed(reason, retryable))
            else -> SocketException("p2p connection closed ($reason)")
        }
    }

    fun toP2pError(): P2pError = when (this) {
        is Reset -> P2pError.StreamReset(streamId, code)
        is ConnClosed -> P2pError.Closed(reason, retryable)
    }
}

internal class StreamShared {
    val lock = ReentrantLock()
    val cond = lock.newCondition()

    val rxQueue = ArrayDeque<ByteArray>()
    var rxOffset = 0
    var pendingRxCredit = 0L
    var remoteEof = false
    var rxError: StreamFailure? = null

    val txQueue = ArrayDeque<ByteArray>()
    var txQueuedBytes = 0
    var finPending = false
    var localHalfClosed = false
    var localReset = false
    var handleClosed = false
    var inputShutdown = false
    var readTimeoutMs = 0

    fun pushRx(data: ByteArray) = lock.withLock {
        if (remoteEof || rxError != null || localReset || handleClosed) return
        if (data.isNotEmpty()) rxQueue.addLast(data)
        cond.signalAll()
    }

    fun markRemoteEof() = lock.withLock {
        if (remoteEof) return
        remoteEof = true
        cond.signalAll()
    }

    fun markReset(streamId: Int, code: Int) = lock.withLock {
        if (rxError == null) rxError = StreamFailure.Reset(streamId, code)
        txQueue.clear()
        txQueuedBytes = 0
        finPending = false
        cond.signalAll()
    }

    fun markConnClosed(reason: CloseReason, retryable: Boolean) = lock.withLock {
        if (rxError == null) rxError = StreamFailure.ConnClosed(reason, retryable)
        txQueue.clear()
        txQueuedBytes = 0
        finPending = false
        cond.signalAll()
    }

    fun peekTxFront(): ByteArray? = lock.withLock { txQueue.peekFirst() }

    fun popTxFront(): Boolean = lock.withLock {
        val frame = txQueue.pollFirst()
        if (frame != null) {
            txQueuedBytes = (txQueuedBytes - frame.size).coerceAtLeast(0)
            cond.signalAll()
        }
        if (txQueue.isEmpty() && finPending) {
            finPending = false
            true
        } else {
            false
        }
    }

    fun takePendingFinIfEmpty(): Boolean = lock.withLock {
        if (txQueue.isEmpty() && finPending) {
            finPending = false
            true
        } else {
            false
        }
    }

    fun hasTxWork(): Boolean = lock.withLock { txQueue.isNotEmpty() || finPending }

    fun isEvictable(): Boolean = lock.withLock {
        handleClosed && (localReset || (txQueue.isEmpty() && !finPending && (remoteEof || rxError != null)))
    }
}

internal class P2pStream(
    private val connId: Long,
    val streamId: Int,
    private val shared: StreamShared,
    private val sendCmd: (DriverCmd) -> Unit,
) : Closeable {
    var readTimeoutMs: Int
        get() = shared.lock.withLock { shared.readTimeoutMs }
        set(value) = shared.lock.withLock {
            shared.readTimeoutMs = value.coerceAtLeast(0)
            shared.cond.signalAll()
        }

    val isInputShutdown: Boolean get() = shared.lock.withLock { shared.inputShutdown || shared.handleClosed }
    val isOutputShutdown: Boolean get() = shared.lock.withLock { shared.localHalfClosed || shared.localReset || shared.handleClosed }

    val inputStream: InputStream = object : InputStream() {
        private val single = ByteArray(1)

        override fun read(): Int {
            val n = read(single, 0, 1)
            return if (n <= 0) -1 else single[0].toInt() and 0xff
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (len == 0) return 0
            return readBytes(b, off, len)
        }

        override fun available(): Int = shared.lock.withLock {
            var total = 0
            var first = true
            for (frame in shared.rxQueue) {
                total += if (first) (frame.size - shared.rxOffset).coerceAtLeast(0) else frame.size
                first = false
            }
            total
        }

        override fun close() {
            this@P2pStream.close()
        }
    }

    val outputStream: OutputStream = object : OutputStream() {
        override fun write(b: Int) {
            write(byteArrayOf(b.toByte()), 0, 1)
        }

        override fun write(b: ByteArray, off: Int, len: Int) {
            var pos = off
            val end = off + len
            while (pos < end) {
                val take = minOf(end - pos, MAX_FRAME_BYTES)
                enqueueFrame(b.copyOfRange(pos, pos + take), waitFlushed = false)
                pos += take
            }
        }

        override fun flush() {
            waitTxDrained()
        }

        override fun close() {
            this@P2pStream.close()
        }
    }

    fun shutdownInput() {
        shared.lock.withLock {
            shared.inputShutdown = true
            shared.cond.signalAll()
        }
    }

    fun halfClose() {
        val sendNow = shared.lock.withLock {
            if (shared.localHalfClosed || shared.localReset) return
            shared.localHalfClosed = true
            if (shared.txQueue.isEmpty()) {
                true
            } else {
                shared.finPending = true
                false
            }
        }
        if (sendNow) {
            sendCmd(DriverCmd.CloseStream(connId, streamId, evict = false))
        } else {
            sendCmd(DriverCmd.FlushTx(connId))
        }
    }

    fun readFrame(timeout: Duration?): ByteArray? {
        val deadlineNs = timeout?.let { System.nanoTime() + it.inWholeNanoseconds }
        val frame: ByteArray
        val credit: Long
        shared.lock.withLock {
            while (true) {
                val front = shared.rxQueue.pollFirst()
                if (front != null) {
                    frame = if (shared.rxOffset > 0) {
                        val sliced = front.copyOfRange(shared.rxOffset, front.size)
                        shared.rxOffset = 0
                        sliced
                    } else {
                        front
                    }
                    credit = frame.size.toLong()
                    break
                }
                if (shared.remoteEof) return null
                shared.rxError?.let { throw it.toP2pError() }
                if (shared.handleClosed || shared.localReset) {
                    throw P2pError.Io(SocketException("p2p stream closed"))
                }
                try {
                    if (deadlineNs != null) {
                        val rem = deadlineNs - System.nanoTime()
                        if (rem <= 0L) throw P2pError.Timeout("p2p stream read_frame")
                        shared.cond.awaitNanos(rem)
                    } else {
                        shared.cond.await()
                    }
                } catch (e: InterruptedException) {
                    Thread.currentThread().interrupt()
                    throw P2pError.Io(InterruptedIOException("p2p stream interrupted"))
                }
            }
        }
        if (credit > 0L) sendCmd(DriverCmd.RxConsumed(connId, streamId, credit))
        return frame
    }

    fun writeFrame(data: ByteArray) {
        if (data.size > MAX_FRAME_BYTES) {
            throw P2pError.InvalidArgument("frame size ${data.size} exceeds MAX_FRAME_BYTES ($MAX_FRAME_BYTES)")
        }
        try {
            enqueueFrame(data.copyOf(), waitFlushed = true)
        } catch (e: IOException) {
            throw P2pError.Io(e)
        }
    }

    private fun readBytes(buf: ByteArray, off: Int, len: Int): Int {
        var sendCredit = 0L
        val taken: Int
        shared.lock.withLock {
            val timeoutMs = shared.readTimeoutMs
            val deadlineNs = if (timeoutMs > 0) System.nanoTime() + timeoutMs.toLong() * 1_000_000L else null
            while (true) {
                if (shared.inputShutdown) return -1
                val front = shared.rxQueue.peekFirst()
                if (front != null) {
                    val avail = (front.size - shared.rxOffset).coerceAtLeast(0)
                    val take = minOf(avail, len)
                    System.arraycopy(front, shared.rxOffset, buf, off, take)
                    shared.rxOffset += take
                    if (shared.rxOffset >= front.size) {
                        shared.rxQueue.pollFirst()
                        shared.rxOffset = 0
                    }
                    shared.pendingRxCredit += take.toLong()
                    if (shared.pendingRxCredit >= RX_CREDIT_BATCH_BYTES || shared.rxQueue.isEmpty()) {
                        sendCredit = shared.pendingRxCredit
                        shared.pendingRxCredit = 0L
                    }
                    taken = take
                    break
                }
                if (shared.remoteEof) return -1
                shared.rxError?.let { throw it.toIOException() }
                if (shared.handleClosed || shared.localReset) throw SocketException("Socket closed")
                try {
                    if (deadlineNs != null) {
                        val rem = deadlineNs - System.nanoTime()
                        if (rem <= 0L) throw SocketTimeoutException("Read timed out")
                        shared.cond.awaitNanos(rem)
                    } else {
                        shared.cond.await()
                    }
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    throw InterruptedIOException("p2p stream read interrupted")
                }
            }
        }
        if (sendCredit > 0L) sendCmd(DriverCmd.RxConsumed(connId, streamId, sendCredit))
        return taken
    }

    private fun enqueueFrame(chunk: ByteArray, waitFlushed: Boolean) {
        shared.lock.withLock {
            while (true) {
                shared.rxError?.let { throw it.toIOException() }
                if (shared.localHalfClosed || shared.localReset || shared.handleClosed) {
                    throw SocketException("p2p stream write side closed")
                }
                if (shared.txQueuedBytes < MAX_TX_QUEUE_BYTES || shared.txQueue.isEmpty()) {
                    shared.txQueuedBytes += chunk.size
                    shared.txQueue.addLast(chunk)
                    break
                }
                try {
                    shared.cond.await()
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    throw InterruptedIOException("p2p stream write interrupted")
                }
            }
        }
        sendCmd(DriverCmd.FlushTx(connId))
        if (waitFlushed) waitTxDrained()
    }

    private fun waitTxDrained() {
        shared.lock.withLock {
            while (shared.txQueue.isNotEmpty()) {
                shared.rxError?.let { throw it.toIOException() }
                if (shared.localReset || shared.handleClosed) throw SocketException("Socket closed")
                try {
                    shared.cond.await()
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    throw InterruptedIOException("p2p stream flush interrupted")
                }
            }
        }
    }

    override fun close() {
        val cmd: DriverCmd? = shared.lock.withLock {
            if (shared.handleClosed) return
            shared.handleClosed = true
            shared.rxQueue.clear()
            shared.rxOffset = 0
            val next = when {
                shared.localReset -> DriverCmd.EvictStream(connId, streamId)
                !shared.remoteEof && shared.rxError == null -> {
                    shared.localReset = true
                    shared.localHalfClosed = true
                    shared.txQueue.clear()
                    shared.txQueuedBytes = 0
                    shared.finPending = false
                    DriverCmd.ResetStream(connId, streamId, code = 0, evict = true)
                }
                !shared.localHalfClosed -> {
                    shared.localHalfClosed = true
                    if (shared.txQueue.isEmpty()) {
                        DriverCmd.CloseStream(connId, streamId, evict = true)
                    } else {
                        shared.finPending = true
                        DriverCmd.FlushTx(connId)
                    }
                }
                shared.txQueue.isEmpty() && !shared.finPending -> DriverCmd.EvictStream(connId, streamId)
                else -> null
            }
            shared.cond.signalAll()
            next
        }
        if (cmd != null) sendCmd(cmd)
    }
}
