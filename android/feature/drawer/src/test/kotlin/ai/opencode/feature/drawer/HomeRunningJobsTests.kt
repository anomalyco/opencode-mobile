package ai.opencode.feature.drawer

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.ImmediateClock
import ai.opencode.core.store.TestStore
import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.feature.drawer.HomeFeature.Action
import ai.opencode.feature.drawer.HomeFeature.State.Indicator
import ai.opencode.feature.drawer.HomeFeatureTestSupport.client
import ai.opencode.feature.drawer.HomeFeatureTestSupport.homeTest
import ai.opencode.feature.drawer.HomeFeatureTestSupport.receive
import ai.opencode.feature.drawer.HomeFeatureTestSupport.settle
import ai.opencode.feature.drawer.HomeFeatureTestSupport.snapshot
import ai.opencode.feature.session.DrawerBadge
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.OpenCodeServerEvent
import ai.opencode.server.model.OpenCodeJob
import ai.opencode.server.model.OpenCodeJob.Kind
import ai.opencode.server.model.OpenCodeSession
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.flow
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.time.Instant

class HomeRunningJobsTests {
    @get:Rule val isolation = TestIsolationRule()

    private val server = OpenCodeServer(url = "https://jobs.example", username = "", password = "")
    private val root = session("ses_root")
    private val other = session("ses_other")

    private fun session(id: String, updated: Long = 10) = OpenCodeSession(
        id = id, serverTitle = id, projectID = "p", directory = "/$id", updatedAt = Instant.ofEpochSecond(updated),
        idleMilliseconds = 2_000, viewedMilliseconds = 1_000,
    )

    private fun job(id: String, owner: String, kind: Kind = Kind.CodeMode, running: Boolean = true, persistent: Boolean = false) =
        OpenCodeJob(id = id, kind = kind, sessionID = owner, isRunning = running, isPersistent = persistent)

    private fun HomeFeatureTestSupport.Harness.store(
        jobs: Map<String, String> = emptyMap(),
        parents: Map<String, String> = emptyMap(),
        streaming: Boolean = false,
        configure: OpenCodeClient.() -> OpenCodeClient = { this },
    ): TestStore<HomeFeature.State, Action> {
        val built = state { HomeFeature.State(server, snapshot(listOf(root, other), parents = parents)) }
        val state = built.copy(
            sessionDetail = null,
            runningJobs = HomeRunningJobs(jobs),
            connection = built.connection.copy(isStreaming = streaming),
        )
        return store(state) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = client {
                copy(
                    homeSnapshot = { awaitCancellation() },
                    homeAttention = { _, _, _ -> emptySet() },
                    transcript = { _, _, _ -> emptyList() },
                ).configure()
            }
        }.also { it.exhaustive = false }
    }

    private suspend fun TestStore<HomeFeature.State, Action>.update(job: OpenCodeJob) =
        send(Action.ServerEvent(OpenCodeServerEvent.JobUpdated(job)))

    @Test
    fun codemodeAndNonPersistentShellShowRunningWhileKeepingExecutionSeparate() = homeTest { h ->
        val store = h.store()
        store.update(job("cm", root.id))
        assertTrue(store.state.activeSessionIDs.isEmpty())
        assertEquals(Indicator.running, store.state.indicator(root))
        assertNull(store.state.drawerBadge(excluding = other.id))

        store.update(job("sh", other.id, Kind.Shell))
        assertEquals(Indicator.running, store.state.indicator(other))

        store.update(job("cm", root.id, running = false))
        assertEquals(Indicator.unread, store.state.indicator(root))
        assertEquals(DrawerBadge.Unread, store.state.drawerBadge(excluding = other.id))

        store.update(job("dev", root.id, Kind.Shell, persistent = true))
        store.update(job("img", root.id, Kind.Image))
        assertEquals(mapOf("sh" to other.id), store.state.runningJobs.owners)
    }

    @Test
    fun childSessionJobResolvesAncestryAndRollsUpToRoot() = homeTest { h ->
        val store = h.store { copy(activeSessionParents = { _, _, _ -> mapOf("ses_child" to root.id) }) }
        store.update(job("cm", "ses_child"))
        store.receive(Action.ActiveAncestryResolved::class)
        assertEquals(Indicator.running, store.state.indicator(root))
        store.update(job("cm", "ses_child", running = false))
        assertEquals(Indicator.unread, store.state.indicator(root))
    }

    @Test
    fun jobUpdatedRacingInFlightRefreshWins() = homeTest { h ->
        val listed = Channel<List<OpenCodeJob>>(Channel.UNLIMITED)
        val store = h.store(mapOf("stale" to root.id)) { copy(allRunningJobs = { listed.receive() }) }
        store.send(Action.SnapshotRefreshed(snapshot(listOf(root, other))))
        store.update(job("stale", root.id, running = false))
        store.update(job("fresh", other.id))
        store.send(Action.ServerEvent(OpenCodeServerEvent.SessionDeleted("ses_gone")))
        listed.send(listOf(job("stale", root.id), job("unseen", "ses_gone")))
        store.receive(Action.RunningJobsRefreshed::class)
        assertEquals(HomeRunningJobs(mapOf("fresh" to other.id), HomeRunningJobs.Sync.Synced, generation = 1), store.state.runningJobs)
    }

    @Test
    fun unsupportedServerAndTransientFailureAreBestEffort() = homeTest { h ->
        var status = 500
        var reads = 0
        val store = h.store(mapOf("cm" to root.id)) {
            copy(allRunningJobs = { reads++; throw OpenCodeClientError("Error", statusCode = status) })
        }
        val refresh = Action.SnapshotRefreshed(snapshot(listOf(root, other)))
        store.send(refresh)
        store.receive(Action.RunningJobsRefreshed::class)
        assertEquals(HomeRunningJobs(mapOf("cm" to root.id), HomeRunningJobs.Sync.Needed, generation = 1), store.state.runningJobs)

        status = 404
        store.send(refresh)
        store.receive(Action.RunningJobsRefreshed::class)
        assertEquals(HomeRunningJobs(sync = HomeRunningJobs.Sync.Unsupported, generation = 2), store.state.runningJobs)

        store.send(refresh)
        assertEquals(HomeRunningJobs.Sync.Unsupported, store.state.runningJobs.sync)
        assertEquals(2, reads)
        store.send(Action.ServerEvent(OpenCodeServerEvent.Connected))
        assertEquals(HomeRunningJobs.Sync.Needed, store.state.runningJobs.sync)
    }

    @Test
    fun clearsJobsOnPurgeServerSwitchAndExpiredActivity() = homeTest { h ->
        val jobs = mapOf("own" to root.id, "child" to "ses_child", "other" to other.id)
        val store = h.store(jobs, parents = mapOf("ses_child" to root.id))
        assertEquals(mapOf("other" to other.id), h.state { store.state.purgingSession(root.id) }.runningJobs.owners)

        store.send(Action.LastKnownActivityExpired)
        assertEquals(HomeRunningJobs(), store.state.runningJobs)

        store.update(job("other", other.id))
        store.send(Action.ServerConnected(OpenCodeServer(url = "https://other.example", username = "", password = "")))
        assertEquals(HomeRunningJobs(), store.state.runningJobs)
        val syncing = store.state.copy(runningJobs = HomeRunningJobs(sync = HomeRunningJobs.Sync.Syncing(1), generation = 1))
        val late = Action.RunningJobsRefreshed(server.persistenceID, 1, HomeRunningJobs.Read.Listed(jobs))
        assertEquals(syncing, HomeFeature().runningJobsRefreshed(syncing, late).state)
    }

    @Test
    fun disconnectsAndResyncsCancelTheReadInFlight() = homeTest { h ->
        val boundaries = listOf(
            Action.ConnectionLost,
            Action.EventStreamFailed(OpenCodeClientError("Error")),
            Action.SnapshotFailed,
            Action.LastKnownActivityExpired,
            Action.ServerConnected(server),
            Action.ServerConnected(OpenCodeServer(url = "https://other.example", username = "", password = "")),
            Action.ServerEvent(OpenCodeServerEvent.Connected),
            Action.NetworkRerouted,
            Action.RetryConnectionTapped,
            Action.SceneBecameActive,
        )
        for (boundary in boundaries) {
            var reading = false
            val store = h.store(streaming = true) {
                copy(
                    events = { flow { awaitCancellation() } },
                    allRunningJobs = {
                        reading = true
                        try {
                            awaitCancellation()
                        } finally {
                            reading = false
                        }
                    },
                )
            }
            store.send(Action.SnapshotRefreshed(snapshot(listOf(root, other))))
            settle()
            assertTrue("$boundary", reading)

            store.send(boundary)
            settle()
            assertFalse("$boundary", reading)
            assertEquals("$boundary", HomeRunningJobs.Sync.Needed, store.state.runningJobs.sync)
            store.skipInFlightEffects()
        }
    }

    @Test
    fun aResultFromAnInvalidatedReadIsIgnored() = homeTest { h ->
        val listed = Channel<List<OpenCodeJob>>(Channel.UNLIMITED)
        val store = h.store { copy(allRunningJobs = { listed.receive() }) }
        val refresh = Action.SnapshotRefreshed(snapshot(listOf(root, other)))
        val stale = HomeRunningJobs.Read.Listed(mapOf("stale" to root.id))
        for (boundary in listOf(Action.ServerEvent(OpenCodeServerEvent.Connected), Action.LastKnownActivityExpired)) {
            store.send(refresh)
            val old = (store.state.runningJobs.sync as HomeRunningJobs.Sync.Syncing).generation
            store.send(boundary)
            store.send(refresh)
            val current = store.state.runningJobs
            assertTrue((current.sync as HomeRunningJobs.Sync.Syncing).generation > old)

            store.send(Action.RunningJobsRefreshed(server.persistenceID, old, stale))
            assertEquals(current, store.state.runningJobs)
        }
        listed.send(listOf(job("fresh", other.id)))
        store.receive(Action.RunningJobsRefreshed::class)
        assertEquals(HomeRunningJobs.Sync.Synced, store.state.runningJobs.sync)
        assertEquals(mapOf("fresh" to other.id), store.state.runningJobs.owners)
    }

    @Test
    fun jobOnlyDirectoriesDoNotDisplacePrimaryRoots() {
        val busy = (0 until attentionDirectoryLimit).map { session("job$it", updated = 100) }
        val state = HomeFeature.State(server, snapshot(busy + root, active = setOf(root.id)))
            .copy(sessionDetail = null, runningJobs = HomeRunningJobs(busy.associate { "j_${it.id}" to it.id }))
        assertEquals(root.directory, HomeFeature.attentionDirectories(state).first())
    }
}
