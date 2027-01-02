package ai.opencode.app

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.ImmediateClock
import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeDeviceSelfKey
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.OpenCodeServerInfo
import ai.opencode.server.ServerLinkClient
import ai.opencode.server.model.OpenCodeHomeSnapshot
import ai.opencode.server.p2p.P2pClient
import ai.opencode.server.p2p.P2pError
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

class P2pUpgradeTests {
    @get:Rule val isolation = TestIsolationRule()

    private val shared = AppTestShared()
    private val pubHex = "a09aa5f47a6759802ff955f8dc2d2a14a5c99d23be97f864127ff9383455a4f0"
    private val peerIdHex = "b7177536620cb23186140e250877c1a57645eb8db587595d3f9621c5a3c3c153"
    private val clientPubHex = "cd".repeat(32)
    private val relays = listOf("wss://p2p.anoma.ly/ws")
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
        val registeredRelays = listOf("wss://relay2.anoma.ly/ws")
        var sentKey: String? = null
        var sentPlatform: String? = null
        var succeeded = false
        val effects = detachedScope(coroutineContext)
        val store = shared.appStore(loadingState(baseServer), effects) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                serverInfo = { _, _ -> OpenCodeServerInfo(version = "2.1.0", p2pPairing = true, relays = relays) },
                registerDeviceKey = { _, key, _, platform ->
                    sentKey = key
                    sentPlatform = platform
                    OpenCodeDeviceSelfKey(id = "dev_42", serverPub = pubHex, serverPeerId = peerIdHex, relays = registeredRelays)
                },
            )
            this[P2pClient] = P2pClient(
                isAvailable = { true },
                publicKeyHex = { clientPubHex },
                pair = { _, _, _ -> throw P2pError.LibraryUnavailable() },
                shouldAttemptUpgrade = { true },
                recordUpgradeSuccess = { succeeded = true },
            )
            this[ServerLinkClient] = ServerLinkClient.testValue.copy(adopt = { adopted += it })
        }
        store.exhaustive = false
        store.send(AppFeature.Action.HomeResponse(1, Result.success(emptySnapshot)))
        store.receive(AppFeature.Action.P2pUpgradeSucceeded(baseServer.persistenceID, peerIdHex, registeredRelays, "dev_42"))
        store.finish()

        assertTrue(succeeded)
        assertEquals(clientPubHex, sentKey)
        assertEquals("android", sentPlatform)
        val saved = store.state.savedServers.value.single()
        assertEquals(baseServer.persistenceID, saved.persistenceID)
        assertEquals(baseServer.url, saved.url)
        assertEquals(baseServer.password, saved.password)
        assertEquals(baseServer.name, saved.name)
        assertEquals(baseServer.headers, saved.headers)
        assertEquals(peerIdHex, saved.p2pServerPub)
        assertEquals(registeredRelays, saved.p2pRelays)
        assertEquals("dev_42", saved.p2pDeviceID)
        assertEquals(peerIdHex, store.state.savedServer.value?.p2pServerPub)
        assertEquals(peerIdHex, store.state.home?.server?.p2pServerPub)
        assertEquals("p2p://$peerIdHex", adopted.single().url)
    }

    @Test
    fun upgradeFallsBackToInfoRelaysWhenResponseRelaysEmpty() = runTest {
        val effects = detachedScope(coroutineContext)
        val store = shared.appStore(loadingState(baseServer), effects) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                serverInfo = { _, _ -> OpenCodeServerInfo(version = "2.1.0", p2pPairing = true, relays = relays) },
                registerDeviceKey = { _, _, _, _ ->
                    OpenCodeDeviceSelfKey(id = "dev_42", serverPub = pubHex, serverPeerId = peerIdHex.uppercase(), relays = emptyList())
                },
            )
            this[P2pClient] = P2pClient(
                isAvailable = { true },
                publicKeyHex = { clientPubHex },
                pair = { _, _, _ -> throw P2pError.LibraryUnavailable() },
                shouldAttemptUpgrade = { true },
            )
        }
        store.exhaustive = false
        store.send(AppFeature.Action.HomeResponse(1, Result.success(emptySnapshot)))
        store.receive(AppFeature.Action.P2pUpgradeSucceeded(baseServer.persistenceID, peerIdHex, relays, "dev_42"))
        store.finish()

        assertEquals(relays, store.state.savedServers.value.single().p2pRelays)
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
                publicKeyHex = { clientPubHex },
                pair = { _, _, _ -> throw P2pError.LibraryUnavailable() },
                shouldAttemptUpgrade = { true },
            )
        }
        store.exhaustive = false
        store.send(AppFeature.Action.HomeResponse(1, Result.success(emptySnapshot)))
        store.finish()
        assertFalse(infoCalled)
        assertNull(store.state.savedServers.value.single().p2pServerPub)
    }

    @Test
    fun upgradeRejectsInvalidServerPubOrBlankDeviceId() = runTest {
        val invalidResponses = listOf(
            OpenCodeDeviceSelfKey(id = "dev_1", serverPub = pubHex, serverPeerId = "not-hex", relays = relays),
            OpenCodeDeviceSelfKey(id = "   ", serverPub = pubHex, serverPeerId = peerIdHex, relays = relays),
        )
        for (response in invalidResponses) {
            var failed = false
            var probedP2p = false
            val effects = detachedScope(coroutineContext)
            val store = shared.appStore(loadingState(baseServer), effects) {
                this[Clock] = ImmediateClock()
                this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                    serverInfo = { server, _ ->
                        if (server.isP2PURL) probedP2p = true
                        OpenCodeServerInfo(p2pPairing = true, relays = relays)
                    },
                    registerDeviceKey = { _, _, _, _ -> response },
                )
                this[P2pClient] = P2pClient(
                    isAvailable = { true },
                    publicKeyHex = { clientPubHex },
                    pair = { _, _, _ -> throw P2pError.LibraryUnavailable() },
                    shouldAttemptUpgrade = { true },
                    recordUpgradeFailure = { failed = true },
                )
            }
            store.exhaustive = false
            store.send(AppFeature.Action.HomeResponse(1, Result.success(emptySnapshot)))
            store.finish()
            assertTrue(failed)
            assertFalse(probedP2p)
            assertNull(store.state.savedServers.value.single().p2pServerPub)
        }
    }

    @Test
    fun upgradeRecordsFailureWhenRegisterDeviceKeyFails() = runTest {
        for (status in listOf(403, 404, 409, 503)) {
            var failed = false
            val effects = detachedScope(coroutineContext)
            val store = shared.appStore(loadingState(baseServer), effects) {
                this[Clock] = ImmediateClock()
                this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                    serverInfo = { _, _ -> OpenCodeServerInfo(p2pPairing = true, relays = relays) },
                    registerDeviceKey = { _, _, _, _ -> throw OpenCodeClientError("rejected", statusCode = status) },
                )
                this[P2pClient] = P2pClient(
                    isAvailable = { true },
                    publicKeyHex = { clientPubHex },
                    pair = { _, _, _ -> throw P2pError.LibraryUnavailable() },
                    shouldAttemptUpgrade = { true },
                    recordUpgradeFailure = { failed = true },
                )
            }
            store.exhaustive = false
            store.send(AppFeature.Action.HomeResponse(1, Result.success(emptySnapshot)))
            store.finish()
            assertTrue("status=$status", failed)
            assertNull(store.state.savedServers.value.single().p2pServerPub)
        }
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
                registerDeviceKey = { _, _, _, _ -> OpenCodeDeviceSelfKey(id = "dev_42", serverPub = pubHex, serverPeerId = peerIdHex, relays = relays) },
            )
            this[P2pClient] = P2pClient(
                isAvailable = { true },
                publicKeyHex = { clientPubHex },
                pair = { _, _, _ -> throw P2pError.LibraryUnavailable() },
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
    fun upgradeCancellationClearsInFlightWithoutRecordingSuccess() = runTest {
        var cancelled = false
        var succeeded = false
        var failed = false
        val effects = detachedScope(coroutineContext)
        val store = shared.appStore(loadingState(baseServer), effects) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                serverInfo = { _, _ -> throw kotlinx.coroutines.CancellationException("cancelled") },
            )
            this[P2pClient] = P2pClient(
                isAvailable = { true },
                publicKeyHex = { clientPubHex },
                pair = { _, _, _ -> throw P2pError.LibraryUnavailable() },
                shouldAttemptUpgrade = { true },
                recordUpgradeFailure = { failed = true },
                recordUpgradeSuccess = { succeeded = true },
                recordUpgradeCancelled = { cancelled = true },
            )
        }
        store.exhaustive = false
        store.send(AppFeature.Action.HomeResponse(1, Result.success(emptySnapshot)))
        store.finish()
        assertTrue(cancelled)
        assertFalse(succeeded)
        assertFalse(failed)
    }

    @Test
    fun taskTriggersUpgradeForRestoredHome() = runTest {
        val effects = detachedScope(coroutineContext)
        val initial = loadingState(baseServer).copy(
            connection = AppFeature.State.Connection.Idle,
            home = ai.opencode.feature.drawer.HomeFeature.State(server = baseServer, snapshot = emptySnapshot),
        )
        val store = shared.appStore(initial, effects) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                serverInfo = { _, _ -> OpenCodeServerInfo(version = "2.1.0", p2pPairing = true, relays = relays) },
                registerDeviceKey = { _, _, _, _ ->
                    OpenCodeDeviceSelfKey(id = "dev_42", serverPub = pubHex, serverPeerId = peerIdHex, relays = relays)
                },
            )
            this[P2pClient] = P2pClient(
                isAvailable = { true },
                publicKeyHex = { clientPubHex },
                pair = { _, _, _ -> throw P2pError.LibraryUnavailable() },
                shouldAttemptUpgrade = { true },
            )
        }
        store.exhaustive = false
        store.send(AppFeature.Action.Task)
        store.receive(AppFeature.Action.P2pUpgradeSucceeded(baseServer.persistenceID, peerIdHex, relays, "dev_42"))
        store.finish()
        assertEquals(peerIdHex, store.state.home?.server?.p2pServerPub)
    }

    @Test
    fun editingServerUrlClearsP2pFields() = runTest {
        val upgraded = baseServer.copy(
            p2pServerPub = pubHex,
            p2pRelays = relays,
            p2pDeviceID = "dev_42",
        )
        val effects = detachedScope(coroutineContext)
        val initial = loadingState(upgraded).load(upgraded).copy(
            connection = AppFeature.State.Connection.Idle,
            editingSavedServer = upgraded,
            isEditingServer = true,
            serverURL = "https://other.example.com",
        )
        val store = shared.appStore(initial, effects) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                health = { throw OpenCodeClientError("offline") },
            )
        }
        store.exhaustive = false
        store.send(AppFeature.Action.ConnectButtonTapped)
        assertNull(store.state.p2pServerPub)
        assertTrue(store.state.p2pRelays.isEmpty())
        assertNull(store.state.p2pDeviceID)
        store.finish()
    }
}
