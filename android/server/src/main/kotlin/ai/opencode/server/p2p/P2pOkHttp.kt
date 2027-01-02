package ai.opencode.server.p2p

import okhttp3.Dns
import okhttp3.OkHttpClient
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ProxySelector
import java.net.Socket
import java.net.SocketAddress
import java.net.SocketException
import java.net.URI
import javax.net.SocketFactory
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds

// OkHttp 5 enforces RFC 1035's 63-char DNS label limit, so a 64-hex key is split into two 32-char labels.
internal fun formatP2pVirtualHost(pubHex: String): String {
    val lower = pubHex.lowercase()
    return "${lower.substring(0, 32)}.${lower.substring(32, 64)}.p2p"
}

internal fun parseP2pVirtualHost(host: String?): String? {
    if (host.isNullOrEmpty()) return null
    val trimmed = host.trim().trimEnd('.').lowercase()
    if (!trimmed.endsWith(".p2p")) return null
    val body = trimmed.removeSuffix(".p2p")
    if (P2pCrypto.isHex64(body)) return body
    if (body.length == 65 && body[32] == '.') {
        val joined = body.substring(0, 32) + body.substring(33)
        if (P2pCrypto.isHex64(joined)) return joined
    }
    return null
}

internal fun isP2pVirtualHost(host: String?): Boolean = parseP2pVirtualHost(host) != null

internal class P2pDns(private val delegate: Dns = Dns.SYSTEM) : Dns {
    override fun lookup(hostname: String): List<InetAddress> {
        if (isP2pVirtualHost(hostname)) {
            return listOf(InetAddress.getByAddress(hostname, byteArrayOf(127, 0, 0, 1)))
        }
        return delegate.lookup(hostname)
    }
}

internal class P2pProxySelector(
    private val delegate: () -> ProxySelector? = { ProxySelector.getDefault() },
) : ProxySelector() {
    override fun select(uri: URI?): List<Proxy> {
        if (uri != null && isP2pVirtualHost(uri.host)) return listOf(Proxy.NO_PROXY)
        return delegate()?.select(uri) ?: listOf(Proxy.NO_PROXY)
    }

    override fun connectFailed(uri: URI?, sa: SocketAddress?, ioe: IOException?) {
        if (uri != null && isP2pVirtualHost(uri.host)) return
        delegate()?.connectFailed(uri, sa, ioe)
    }
}

internal class P2pSocketFactory(
    private val pool: P2pPool,
    private val seedProvider: () -> ByteArray,
) : SocketFactory() {
    override fun createSocket(): Socket = P2pDelegatingSocket(pool, seedProvider)

    override fun createSocket(host: String, port: Int): Socket =
        createSocket().apply { connect(InetSocketAddress(host, port)) }

    override fun createSocket(host: String, port: Int, localHost: InetAddress, localPort: Int): Socket =
        createSocket().apply {
            bind(InetSocketAddress(localHost, localPort))
            connect(InetSocketAddress(host, port))
        }

    override fun createSocket(host: InetAddress, port: Int): Socket =
        createSocket().apply { connect(InetSocketAddress(host, port)) }

    override fun createSocket(address: InetAddress, port: Int, localAddress: InetAddress, localPort: Int): Socket =
        createSocket().apply {
            bind(InetSocketAddress(localAddress, localPort))
            connect(InetSocketAddress(address, port))
        }
}

private class P2pDelegatingSocket(
    private val pool: P2pPool,
    private val seedProvider: () -> ByteArray,
) : Socket() {
    @Volatile private var p2pStream: P2pStream? = null
    @Volatile private var p2pRemote: InetSocketAddress? = null
    @Volatile private var p2pClosed = false
    @Volatile private var p2pSoTimeout = 0
    @Volatile private var p2pTcpNoDelay = true
    @Volatile private var p2pKeepAlive = false

    private val isP2p: Boolean get() = p2pRemote != null

    override fun connect(endpoint: SocketAddress?) = connect(endpoint, 0)

    override fun connect(endpoint: SocketAddress?, timeout: Int) {
        val inet = endpoint as? InetSocketAddress
        val pubHex = inet?.let { parseP2pVirtualHost(it.hostString) }
        if (pubHex == null) {
            super.connect(endpoint, timeout)
            return
        }
        if (p2pClosed) throw SocketException("Socket is closed")
        val serverPub = try {
            P2pCrypto.hexDecodeExact(pubHex, 32)
        } catch (e: P2pError) {
            throw e.toIOException()
        }
        val relays = pool.relaysFor(pubHex)
            ?: throw P2pError.ConnectFailed("unregistered p2p peer").toIOException()
        val connectTimeout = if (timeout > 0) timeout.milliseconds else 15.seconds
        val seed = try {
            seedProvider()
        } catch (e: IOException) {
            throw e
        } catch (e: Exception) {
            throw IOException("p2p identity unavailable", e)
        }
        val stream = try {
            pool.openHttpStream(serverPub, relays, seed, connectTimeout)
        } catch (e: P2pError) {
            throw e.toIOException()
        } finally {
            P2pCrypto.wipeBytes(seed)
        }
        stream.readTimeoutMs = p2pSoTimeout
        p2pRemote = inet
        p2pStream = stream
        if (p2pClosed) stream.close()
    }

    override fun getInputStream(): InputStream =
        if (isP2p) (p2pStream ?: throw SocketException("Socket is closed")).inputStream else super.getInputStream()

    override fun getOutputStream(): OutputStream =
        if (isP2p) (p2pStream ?: throw SocketException("Socket is closed")).outputStream else super.getOutputStream()

    override fun setSoTimeout(timeout: Int) {
        p2pSoTimeout = timeout.coerceAtLeast(0)
        if (isP2p) {
            p2pStream?.readTimeoutMs = p2pSoTimeout
        } else {
            super.setSoTimeout(timeout)
        }
    }

    override fun getSoTimeout(): Int = if (isP2p) p2pSoTimeout else super.getSoTimeout()

    override fun setTcpNoDelay(on: Boolean) {
        p2pTcpNoDelay = on
        if (!isP2p) super.setTcpNoDelay(on)
    }

    override fun getTcpNoDelay(): Boolean = if (isP2p) p2pTcpNoDelay else super.getTcpNoDelay()

    override fun setKeepAlive(on: Boolean) {
        p2pKeepAlive = on
        if (!isP2p) super.setKeepAlive(on)
    }

    override fun getKeepAlive(): Boolean = if (isP2p) p2pKeepAlive else super.getKeepAlive()

    override fun shutdownInput() {
        if (isP2p) p2pStream?.shutdownInput() else super.shutdownInput()
    }

    override fun shutdownOutput() {
        if (isP2p) p2pStream?.halfClose() else super.shutdownOutput()
    }

    override fun isInputShutdown(): Boolean = if (isP2p) p2pStream?.isInputShutdown ?: true else super.isInputShutdown()

    override fun isOutputShutdown(): Boolean = if (isP2p) p2pStream?.isOutputShutdown ?: true else super.isOutputShutdown()

    override fun isConnected(): Boolean = if (isP2p) true else super.isConnected()

    override fun isBound(): Boolean = if (isP2p) true else super.isBound()

    override fun isClosed(): Boolean = if (isP2p) p2pClosed else (p2pClosed || super.isClosed())

    override fun getInetAddress(): InetAddress? = if (isP2p) p2pRemote?.address else super.getInetAddress()

    override fun getPort(): Int = if (isP2p) p2pRemote?.port ?: 0 else super.getPort()

    override fun getRemoteSocketAddress(): SocketAddress? = if (isP2p) p2pRemote else super.getRemoteSocketAddress()

    override fun getLocalAddress(): InetAddress = if (isP2p) InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)) else super.getLocalAddress()

    override fun getLocalPort(): Int = if (isP2p) 0 else super.getLocalPort()

    override fun close() {
        p2pClosed = true
        p2pStream?.close()
        runCatching { super.close() }
    }
}

internal fun OkHttpClient.Builder.withP2pTransport(
    pool: P2pPool,
    seedProvider: () -> ByteArray,
): OkHttpClient.Builder = dns(P2pDns())
    .proxySelector(P2pProxySelector())
    .socketFactory(P2pSocketFactory(pool, seedProvider))
    .addNetworkInterceptor { chain ->
        val request = chain.request()
        val pubHex = parseP2pVirtualHost(request.url.host)
        if (pubHex == null) chain.proceed(request)
        else chain.proceed(request.newBuilder().header("Host", "$pubHex.p2p").build())
    }

fun OkHttpClient.Builder.withLiveP2pTransport(): OkHttpClient.Builder =
    withP2pTransport(P2pRuntime.pool) { P2pRuntime.identityStore.getOrCreateSeed() }
