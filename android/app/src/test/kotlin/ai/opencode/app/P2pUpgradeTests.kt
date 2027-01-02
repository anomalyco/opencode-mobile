package ai.opencode.app

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.ImmediateClock
import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodePairIssued
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.OpenCodeServerInfo
import ai.opencode.server.ServerLinkClient
import ai.opencode.server.model.OpenCodeHomeSnapshot
import ai.opencode.server.p2p.EnrolledServer
import ai.opencode.server.p2p.P2pClient
import ai.opencode.server.p2p.P2pError
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds

class P2pUpgradeTests {
    @get:Rule val isolation = TestIsolationRule()

    private val shared = AppTestShared()
    private val pubHex = "a09aa5f47a6759802ff955f8dc2d2a14a5c99d23be97f864127ff9383455a4f0"
    private val token = "ABEiM0RVZneImaq7zN3u_w"
    private val relays = listOf("wss://p2p.anoma.ly/ws")
    private val enrolled = EnrolledServer(
        serverPub = ByteArray(32),
        serverPubHex = pubHex,
        deviceID = "dev_42",
        assignedName = "Pixel",
        relayURLs = relays,
        serverName = "home-box",
    )
    private val baseServer = OpenCodeServer(
        url = "http://192.168.1.20:4096",
        username = "opencode",
        password = "ocdev_existing_token",
        name = "My Box",
        headers = listOf(OpenCodeServer.Header("X-Test", "1")),
    )
    private val emptySnapshot = OpenCodeHomeSnapshot(projects = emptyList(), sessions = emptyList(), activeSessionIDs = emptySet())

    private fun loadingState(server: OpenCodeServer): AppFeature.State {
        val initial = shared.appState()
        initial.savedServers.set(listOf(server))
        initial.savedServer.set(server)
        return initial.load(server).copy(
            connection = AppFeature.State.Connection.LoadingHome(server),
            connectionGeneration = 1,
            connectionAttempt = AppFeature.ConnectionAttempt(id = 1, server = server),
        )
    }

    @Test
    fun upgradeSucceedsAndPreservesPersistenceIdAndHttpCredentials() = runTest {
        val adopted = ArrayList<OpenCodeServer>()
        var succeeded = false
        val effects = detachedScope(coroutineContext)
        val store = shared.appStore(loadingState(baseServer), effects) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                serverInfo = { _, _ -> OpenCodeServerInfo(version = "2.1.0", p2pPairing = true, relays = relays) },
                issuePairing = { OpenCodePairIssued(id = "pair_1", code = token, expiresIn = 300) },
            )
            this[P2pClient] = P2pClient(
                isAvailable = { true },
                pair = { code, r, _ ->
                    assertEquals(token, code)
                    assertEquals(relays, r)
                    enrolled
                },
                shouldAttemptUpgrade = { true },
                recordUpgradeSuccess = { succeeded = true },
            )
            this[ServerLinkClient] = ServerLinkClient.testValue.copy(adopt = { adopted += it })
        }
        store.exhaustive = false
        store.send(AppFeature.Action.HomeResponse(1, Result.success(emptySnapshot)))
        store.receive(AppFeature.Action.P2pUpgradeSucceeded(baseServer.persistenceID, pubHex, relays, "dev_42"))
        store.finish()

        assertTrue(succeeded)
        val saved = store.state.savedServers.value.single()
        assertEquals(baseServer.persistenceID, saved.persistenceID)
        assertEquals(baseServer.url, saved.url)
        assertEquals(baseServer.password, saved.password)
        assertEquals(baseServer.name, saved.name)
        assertEquals(baseServer.headers, saved.headers)
        assertEquals(pubHex, saved.p2pServerPub)
        assertEquals(relays, saved.p2pRelays)
        assertEquals("dev_42", saved.p2pDeviceID)
        assertEquals(pubHex, store.state.savedServer.value?.p2pServerPub)
        assertEquals(pubHex, store.state.home?.server?.p2pServerPub)
        assertEquals("p2p://$pubHex", adopted.single().url)
    }

    @Test
    fun upgradeSkipsDirectHttpServer() = runTest {
        var infoCalled = false
        val direct = baseServer.copy(directHTTP = true)
        val effects = detachedScope(coroutineContext)
        val store = shared.appStore(loadingState(direct), effects) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                serverInfo = { _, _ -> infoCalled = true; OpenCodeServerInfo(p2pPairing = true, relays = relays) },
            )
            this[P2pClient] = P2pClient(
                isAvailable = { true },
                pair = { _, _, _ -> enrolled },
                shouldAttemptUpgrade = { true },
            )
        }
        store.exhaustive = false
        store.send(AppFeature.Action.HomeResponse(1, Result.success(emptySnapshot)))
        store.finish()
        assertEquals(false, infoCalled)
        assertNull(store.state.savedServers.value.single().p2pServerPub)
    }

    @Test
    fun upgradeSkipsOlderFourWordCodeAndCancelsIfIdPresent() = runTest {
        val cancelled = ArrayList<String>()
        var pairCalled = false
        val effects = detachedScope(coroutineContext)
        val store = shared.appStore(loadingState(baseServer), effects) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                serverInfo = { _, _ -> OpenCodeServerInfo(p2pPairing = true, relays = relays) },
                issuePairing = { OpenCodePairIssued(id = "pair_old", code = "alpha-bravo-charlie-delta") },
                cancelPairing = { _, id -> cancelled += id },
            )
            this[P2pClient] = P2pClient(
                isAvailable = { true },
                pair = { _, _, _ -> pairCalled = true; enrolled },
                shouldAttemptUpgrade = { true },
            )
        }
        store.exhaustive = false
        store.send(AppFeature.Action.HomeResponse(1, Result.success(emptySnapshot)))
        store.finish()
        assertEquals(false, pairCalled)
        assertEquals(listOf("pair_old"), cancelled)
        assertNull(store.state.savedServers.value.single().p2pServerPub)
    }

    @Test
    fun upgradeCancelsPairingOnRedemptionFailure() = runTest {
        val cancelled = ArrayList<String>()
        var failed = false
        val effects = detachedScope(coroutineContext)
        val store = shared.appStore(loadingState(baseServer), effects) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                serverInfo = { _, _ -> OpenCodeServerInfo(p2pPairing = true, relays = relays) },
                issuePairing = { OpenCodePairIssued(id = "pair_fail", code = token) },
                cancelPairing = { _, id -> cancelled += id },
            )
            this[P2pClient] = P2pClient(
                isAvailable = { true },
                pair = { _, _, _ -> throw P2pError.PairFailed("boom") },
                shouldAttemptUpgrade = { true },
                recordUpgradeFailure = { failed = true },
            )
        }
        store.exhaustive = false
        store.send(AppFeature.Action.HomeResponse(1, Result.success(emptySnapshot)))
        store.finish()
        assertTrue(failed)
        assertEquals(listOf("pair_fail"), cancelled)
        assertNull(store.state.savedServers.value.single().p2pServerPub)
    }

    @Test
    fun upgradeDoesNotPersistWhenP2pInfoProbeFails() = runTest {
        var failed = false
        val effects = detachedScope(coroutineContext)
        val store = shared.appStore(loadingState(baseServer), effects) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                serverInfo = { server, _ ->
                    if (server.isP2PURL) throw OpenCodeClientError("probe failed")
                    OpenCodeServerInfo(p2pPairing = true, relays = relays)
                },
                issuePairing = { OpenCodePairIssued(id = "pair_probe", code = token) },
            )
            this[P2pClient] = P2pClient(
                isAvailable = { true },
                pair = { _, _, _ -> enrolled },
                shouldAttemptUpgrade = { true },
                recordUpgradeFailure = { failed = true },
            )
        }
        store.exhaustive = false
        store.send(AppFeature.Action.HomeResponse(1, Result.success(emptySnapshot)))
        store.finish()
        assertTrue(failed)
        assertNull(store.state.savedServers.value.single().p2pServerPub)
    }

    @Test
    fun upgradeRetriesBrieflyOnNotFound() = runTest {
        val sleeps = ArrayList<Duration>()
        var attempts = 0
        val recordingClock = object : Clock {
            override fun now(): Duration = Duration.ZERO
            override suspend fun sleep(duration: Duration) { sleeps += duration }
        }
        val effects = detachedScope(coroutineContext)
        val store = shared.appStore(loadingState(baseServer), effects) {
            this[Clock] = recordingClock
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                serverInfo = { _, _ -> OpenCodeServerInfo(p2pPairing = true, relays = relays) },
                issuePairing = { OpenCodePairIssued(id = "pair_retry", code = token) },
            )
            this[P2pClient] = P2pClient(
                isAvailable = { true },
                pair = { _, _, _ ->
                    attempts += 1
                    if (attempts < 3) throw P2pError.NotFound
                    enrolled
                },
                shouldAttemptUpgrade = { true },
            )
        }
        store.exhaustive = false
        store.send(AppFeature.Action.HomeResponse(1, Result.success(emptySnapshot)))
        store.receive(AppFeature.Action.P2pUpgradeSucceeded(baseServer.persistenceID, pubHex, relays, "dev_42"))
        store.finish()
        assertEquals(3, attempts)
        assertEquals(listOf(250.milliseconds, 500.milliseconds), sleeps)
    }
}
