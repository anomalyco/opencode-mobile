package ai.opencode.server.p2p

import java.io.IOException
import java.net.SocketTimeoutException

const val BP_VERSION: Int = 0x0003_0100
const val DEFAULT_RELAY_URL: String = "wss://p2p.anoma.ly/ws"
const val DEFAULT_STUN_ADDR: String = "p2p.anoma.ly:3478"
const val MAX_FRAME_BYTES: Int = 65_497
const val PAIR_ALPN: String = "opencode-pair-token/2"
const val HTTP_ALPN: String = "opencode-http/1"

enum class CloseReason(val code: Int, val wireName: String) {
    LocalClose(0, "local_close"),
    RemoteClose(1, "remote_close"),
    DrainTimeout(2, "drain_timeout"),
    IdleTimeout(3, "idle_timeout"),
    IceFailed(4, "ice_failed"),
    DtlsFailed(5, "dtls_failed"),
    SctpFailed(6, "sctp_failed"),
    IdentityMismatch(7, "identity_mismatch"),
    Aborted(8, "aborted"),
    Revoked(9, "revoked"),
    PolicyDenied(10, "policy_denied"),
    Transient(11, "transient"),
    WrongRole(12, "wrong_role"),
    Busy(13, "busy"),
    Shutdown(14, "shutdown");

    val isRetryable: Boolean
        get() = when (this) {
            DrainTimeout, IdleTimeout, IceFailed, DtlsFailed, SctpFailed,
            Aborted, Transient, Busy, Shutdown -> true
            LocalClose, RemoteClose, IdentityMismatch, Revoked, PolicyDenied, WrongRole -> false
        }

    override fun toString(): String = wireName

    companion object {
        fun fromCode(code: Int): CloseReason = entries.firstOrNull { it.code == code } ?: Aborted
    }
}

enum class PathMode(val wireName: String) {
    None("none"),
    Relay("relay"),
    DirectV4("direct-v4"),
    DirectV6("direct-v6"),
    DirectLan("direct-lan");

    val isDirect: Boolean get() = this == DirectV4 || this == DirectV6 || this == DirectLan

    companion object {
        fun fromByte(b: Int): PathMode = when (b) {
            1 -> Relay
            2 -> DirectV4
            3 -> DirectV6
            4 -> DirectLan
            else -> None
        }
    }
}

enum class ConnPhase {
    Init,
    Connecting,
    RelayOnly,
    Connected,
    Draining,
    Closed;

    companion object {
        fun fromCode(code: Int): ConnPhase = when (code) {
            0 -> Init
            1 -> Connecting
            2 -> RelayOnly
            3 -> Connected
            4 -> Draining
            else -> Closed
        }
    }
}

enum class PairStatus(val wireByte: Byte) {
    Open(0x01),
    Used(0x02),
    Closed(0x03);

    companion object {
        fun parse(value: String): PairStatus? = when (value) {
            "open" -> Open
            "used" -> Used
            "closed" -> Closed
            else -> null
        }
    }
}

sealed class P2pError(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class LibraryUnavailable(val reason: String = "blood-p2p native library unavailable") : P2pError(reason)

    class AbiMismatch(val expected: Int, val got: Int) : P2pError(
        "blood-p2p ABI mismatch: expected 0x${expected.toString(16)}, got 0x${got.toString(16)}",
    )

    class InvalidCode(detail: String) : P2pError("invalid pairing code: $detail")

    data object NotFound : P2pError("pairing code not found or expired") {
        private fun readResolve(): Any = NotFound
    }

    class RelayUnavailable(detail: String) : P2pError(detail)

    class CodeUnavailable(val status: PairStatus) : P2pError(
        when (status) {
            PairStatus.Used -> "pairing code was already used"
            PairStatus.Closed -> "pairing code was cancelled or closed"
            PairStatus.Open -> "pairing code unavailable"
        },
    )

    class PairFailed(detail: String) : P2pError("pairing failed: $detail")

    class Signal(val code: String, val detail: String) : P2pError(
        if (detail.isEmpty()) "signal error: $code" else "signal error ($code): $detail",
    )

    class ConnectFailed(detail: String) : P2pError("p2p connect failed: $detail")

    class Closed(val reason: CloseReason, val retryable: Boolean) : P2pError("p2p connection closed ($reason)")

    class StreamReset(val streamId: Int, val code: Int) : P2pError("p2p stream $streamId reset (code $code)")

    class Timeout(val operation: String) : P2pError("p2p operation timed out: $operation")

    class InvalidArgument(detail: String) : P2pError("invalid argument: $detail")

    class Io(val ioCause: IOException) : P2pError("p2p I/O error: ${ioCause.message}", ioCause)

    val allowsHttpFallback: Boolean
        get() = when (this) {
            is LibraryUnavailable, NotFound, is RelayUnavailable -> true
            is Signal -> code == "rate_limited" || code == "unavailable" || code == "overloaded" || code == "internal_error"
            is AbiMismatch, is InvalidCode, is CodeUnavailable, is PairFailed,
            is ConnectFailed, is Closed, is StreamReset,
            is Timeout, is InvalidArgument, is Io -> false
        }

    fun toIOException(): IOException = when (this) {
        is Timeout -> SocketTimeoutException(operation)
        is Io -> ioCause
        is Closed -> when (reason) {
            CloseReason.Revoked, CloseReason.PolicyDenied, CloseReason.IdentityMismatch ->
                P2pAuthRejectedException(reason, this)
            else -> IOException(message, this)
        }
        else -> IOException(message, this)
    }
}

class P2pAuthRejectedException(val reason: CloseReason, cause: P2pError.Closed) : IOException(cause.message, cause)

fun Throwable.isP2pAuthRejected(): Boolean {
    var current: Throwable? = this
    var depth = 0
    while (current != null && depth < 16) {
        if (current is P2pAuthRejectedException) return true
        if (current is P2pError.Closed && (
                current.reason == CloseReason.Revoked ||
                    current.reason == CloseReason.PolicyDenied ||
                    current.reason == CloseReason.IdentityMismatch
                )
        ) {
            return true
        }
        current = current.cause
        depth += 1
    }
    return false
}
