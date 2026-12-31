package ai.opencode.feature.drawer

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.ImmediateClock
import ai.opencode.core.sharing.SessionListGrouping
import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.feature.drawer.HomeConnectionFeature.State.ConnectionStatus
import ai.opencode.feature.drawer.HomeFeature.Action
import ai.opencode.feature.drawer.HomeFeature.State.Indicator
import ai.opencode.feature.drawer.HomeFeatureTestSupport.client
import ai.opencode.feature.drawer.HomeFeatureTestSupport.homeTest
import ai.opencode.feature.drawer.HomeFeatureTestSupport.receive
import ai.opencode.feature.drawer.HomeFeatureTestSupport.snapshot
import ai.opencode.feature.drawer.list.DrawerHiddenMark
import ai.opencode.feature.drawer.list.DrawerListInputs
import ai.opencode.feature.drawer.list.DrawerListModel
import ai.opencode.feature.drawer.list.DrawerListRow
import ai.opencode.feature.drawer.list.DrawerListSection
import ai.opencode.feature.drawer.list.DrawerSessionListOptions
import ai.opencode.feature.drawer.list.SoftRadar
import ai.opencode.feature.drawer.style.DrawerSectionHeaderKind
import ai.opencode.feature.session.DrawerBadge
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.OpenCodeServerEvent
import ai.opencode.server.model.OpenCodeAttention
import ai.opencode.server.model.OpenCodeSession
import ai.opencode.server.model.OpenCodeSessionOutcome
import kotlinx.coroutines.awaitCancellation
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.time.Instant

class SidebarParityTests {
    @get:Rule val isolation = TestIsolationRule()

    private val server = OpenCodeServer(url = "https://sidebar.example", username = "", password = "")

    private fun session(
        id: String,
        updated: Long = 100,
        unread: Boolean = false,
        busy: Long? = null,
        outcome: OpenCodeSessionOutcome? = null,
    ) = OpenCodeSession(
        id = id, serverTitle = id, projectID = "p", directory = "/p", updatedAt = Instant.ofEpochSecond(updated),
        idleMilliseconds = 1_000, viewedMilliseconds = if (unread) 500 else 1_000, busyMilliseconds = busy, outcome = outcome,
    )

    private fun home(vararg sessions: OpenCodeSession, active: Set<String> = emptySet()) =
        HomeFeature.State(server, snapshot(sessions.toList(), active)).copy(sessionDetail = null)

    private fun HomeFeature.State.with(status: ConnectionStatus) = copy(connection = connection.copy(connectionStatus = status))

    private fun build(state: HomeFeature.State, collapsed: Set<String> = emptySet()) = DrawerListModel.build(
        state = state,
        inputs = DrawerListInputs(
            selectedSessionID = null,
            reducedMotion = false,
            increasedContrast = false,
            sessionList = DrawerSessionListOptions(grouping = SessionListGrouping.Status, collapsedSections = collapsed),
        ),
        liftedID = null,
        now = Instant.ofEpochSecond(1_000),
        timestamp = { _, _ -> "" },
        project = { _, _ -> null },
    )

    private fun keys(state: HomeFeature.State) = build(state).sections.getValue(DrawerListSection.recents).map { it.key }

    @Test
    fun statusGroupingOrdersQuestionsApprovalsThenFailedAndUnreadAndRunningOldestFirst() {
        val state = home(
            session("idle", 10),
            session("run_new", 900, busy = 3_000),
            session("unread", 300, unread = true),
            session("approval", 800, unread = true),
            session("failed", 400, unread = true, outcome = OpenCodeSessionOutcome.Failed),
            session("run_old", 700, busy = 2_000),
            session("question", 200, unread = true),
            active = setOf("run_new", "run_old", "approval", "question"),
        ).copy(attentionSessionIDs = setOf("approval", "question"), questionSessionIDs = setOf("question"))
        assertEquals(
            listOf(
                "header-Unread", "session-question", "session-approval", "session-failed", "session-unread",
                "header-Running", "session-run_old", "session-run_new",
                "header-Recent", "session-idle",
            ),
            keys(state),
        )
    }

    @Test
    fun staleBusyStartIsIgnored() {
        val state = home(
            session("a_stale", 900, busy = 900),
            session("b_unknown", 800),
            session("c_live", 100, busy = 1_000),
            active = setOf("a_stale", "b_unknown", "c_live"),
        )
        assertEquals(listOf("header-Running", "session-c_live", "session-a_stale", "session-b_unknown"), keys(state))
    }

    @Test
    fun aFinishedRunForgetsItsStart() = homeTest { h ->
        val store = h.store(h.state { home(session("run", busy = 2_000), active = setOf("run")) }) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = client { copy(homeSnapshot = { awaitCancellation() }) }
        }
        store.exhaustive = false
        store.send(Action.ServerEvent(OpenCodeServerEvent.ExecutionEnded("run")))
        assertNull(store.state.sessions.single().busyMilliseconds)
    }

    @Test
    fun equalTimesOrderByAscendingID() {
        val state = home(session("c"), session("a"), session("b"), session("pin"))
        assertEquals(listOf("a", "b", "c", "pin"), state.recentSessions.map { it.id })
        assertEquals(listOf("a", "b", "c", "pin"), state.sessionsByPriority().map { it.id })
        val pinned = state.copy(pinnedSessionKeys = listOf(state.sessionKey("pin")))
        assertEquals(listOf("a", "b", "c"), pinned.recentSessions.map { it.id })
        val unread = home(session("y", unread = true), session("x", unread = true))
        assertEquals(listOf("x", "y"), unread.catchUpSessions.map { it.id })
    }

    @Test
    fun failedRunsShowOnlyWhileUnreadAndCountAsUnread() = homeTest { h ->
        val failed = session("failed", unread = true, outcome = OpenCodeSessionOutcome.Failed)
        val read = session("read", outcome = OpenCodeSessionOutcome.Failed)
        val interrupted = session("interrupted", unread = true, outcome = OpenCodeSessionOutcome.Interrupted)
        val state = h.state { home(failed, read, interrupted) }
        assertEquals(Indicator.failed, state.indicator(failed))
        assertEquals(Indicator.none, state.indicator(read))
        assertEquals(Indicator.unread, state.indicator(interrupted))
        assertEquals(Indicator.none, state.copy(mutedSessionKeys = setOf(state.sessionKey("failed"))).indicator(failed))
        assertEquals(listOf("failed", "interrupted"), state.catchUpSessions.map { it.id })

        val only = state.copy(sessions = listOf(failed))
        val model = build(only)
        assertEquals("Failed", model.rows.getValue("failed").accessibilityValue)
        assertTrue(model.shortcuts.canMarkAllRead)
        assertEquals(1, model.shortcuts.catchUpCount)
        val folded = build(only, collapsed = setOf(DrawerListModel.SECTION_UNREAD))
        assertEquals(DrawerHiddenMark.Unread, folded.headers.getValue(DrawerSectionHeaderKind.Unread).hiddenMark)

        val store = h.store(only) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = client { copy(viewSession = { _, _, _ -> }) }
        }
        store.exhaustive = false
        store.send(Action.catchUpMarkAllReadTapped)
        assertEquals(Indicator.none, store.state.indicator(store.state.sessions.single()))
    }

    @Test
    fun attentionBreakdownIsServerScopedAndCached() = homeTest { h ->
        val attention = OpenCodeAttention(approvals = setOf("a"), questions = setOf("q"))
        val state = h.state { home(session("a"), session("q")).persistingSnapshot(Instant.EPOCH) }
        val store = h.store(state) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = client { copy(homeAttentionBreakdown = { _, _, _ -> attention }) }
        }
        store.exhaustive = false

        store.send(Action.AttentionBreakdownRefreshed("elsewhere", attention))
        assertEquals(emptySet<String>(), store.state.attentionSessionIDs)

        store.send(Action.ServerEvent(OpenCodeServerEvent.AttentionChanged(null)))
        store.receive(Action.AttentionBreakdownRefreshed::class)
        assertEquals(setOf("a", "q"), store.state.attentionSessionIDs)
        assertEquals(setOf("q"), store.state.questionSessionIDs)
        val cache = h.state { store.state.cachedHomeSnapshot }!!
        assertEquals(setOf("a", "q"), cache.attentionSessionIDs)
        assertEquals(setOf("q"), cache.questionSessionIDs)

        store.send(Action.AttentionRefreshed(emptySet()))
        assertEquals(emptySet<String>(), store.state.questionSessionIDs)
        val cleared = h.state { store.state.cachedHomeSnapshot }!!
        assertNull(cleared.attentionSessionIDs)
        assertNull(cleared.questionSessionIDs)
    }

    @Test
    fun aLiveApprovalIsCachedOnceConfirmed() = homeTest { h ->
        var attention = OpenCodeAttention(approvals = setOf("a"))
        val state = h.state { home(session("a"), session("b")).persistingSnapshot(Instant.EPOCH) }
        val store = h.store(state) {
            this[Clock] = ImmediateClock()
            this[OpenCodeClient] = client { copy(homeAttentionBreakdown = { _, _, _ -> attention }) }
        }
        store.exhaustive = false
        fun cached() = h.state { store.state.cachedHomeSnapshot }!!

        store.send(Action.ServerEvent(OpenCodeServerEvent.AttentionChanged("a")))
        assertEquals(setOf("a"), store.state.attentionSessionIDs)
        store.receive(Action.AttentionBreakdownRefreshed::class)
        assertEquals(setOf("a"), cached().attentionSessionIDs)
        assertNull(cached().questionSessionIDs)

        attention = OpenCodeAttention(approvals = setOf("a"), questions = setOf("b"))
        store.send(Action.ServerEvent(OpenCodeServerEvent.AttentionChanged("b")))
        store.receive(Action.AttentionBreakdownRefreshed::class)
        assertEquals(setOf("a", "b"), cached().attentionSessionIDs)
        assertEquals(setOf("b"), cached().questionSessionIDs)

        store.send(Action.AttentionRefreshed(emptySet()))
        store.updateDependencies {
            this[OpenCodeClient] = client { copy(homeAttention = { _, _, _ -> setOf("a") }) }
        }
        store.send(Action.ServerEvent(OpenCodeServerEvent.AttentionChanged("a")))
        store.receive(Action.AttentionRefreshed::class)
        assertEquals(setOf("a"), cached().attentionSessionIDs)
    }

    @Test
    fun aPendingDeleteHidesItsQuestionAndAFailedOneRestoresIt() = homeTest { h ->
        val asked = session("q")
        val state = h.state { home(asked, session("a")) }
            .copy(attentionSessionIDs = setOf("a", "q"), questionSessionIDs = setOf("q"))
        val (hidden, backup) = h.state { hideSession(state, asked) }!!
        assertEquals(setOf("a"), hidden.attentionSessionIDs)
        assertEquals(emptySet<String>(), hidden.questionSessionIDs)

        val restored = h.state { restoreSession(hidden, backup) }
        assertEquals(setOf("a", "q"), restored.attentionSessionIDs)
        assertEquals(setOf("q"), restored.questionSessionIDs)

        val approval = h.state { restoreSession(hidden.copy(attentionSessionIDs = setOf("a", "q")), backup) }
        assertEquals(emptySet<String>(), approval.questionSessionIDs)
    }

    @Test
    fun aFailedUnsentMessageOutranksAllButAttention() {
        val row = build(home(session("a"))).rows.getValue("a")
        for (indicator in Indicator.entries) {
            assertEquals(indicator, row.copy(indicator = indicator).shownIndicator)
            assertEquals(indicator, row.copy(indicator = indicator, unsent = DrawerListRow.Unsent.Sending).shownIndicator)
            val expected = if (indicator == Indicator.attention) Indicator.attention else Indicator.failed
            assertEquals(expected, row.copy(indicator = indicator, unsent = DrawerListRow.Unsent.Failed).shownIndicator)
        }
    }

    @Test
    fun cachedStatusShowsOnlyWhileReconnectingFromALoadedList() {
        val unread = session("unread", unread = true)
        val waiting = session("waiting")
        val running = session("running", unread = true)
        val state = home(unread, waiting, running, active = setOf("running"))
            .copy(attentionSessionIDs = setOf("waiting")).with(ConnectionStatus.reconnecting)
        assertEquals(Indicator.unread, state.indicator(unread))
        assertEquals(Indicator.attention, state.indicator(waiting))
        assertEquals(Indicator.none, state.indicator(running))
        assertEquals(DrawerBadge.Unread, state.drawerBadge(excluding = "waiting"))
        for (quiet in listOf(state.with(ConnectionStatus.disconnected), state.copy(snapshotLoaded = false))) {
            assertEquals(Indicator.none, quiet.indicator(unread))
            assertNull(quiet.drawerBadge(excluding = null))
        }
    }

    @Test
    fun softRadarSweepsClockwiseAroundASteadyCenter() {
        val top = 2
        val right = 14
        val bottom = 22
        fun alpha(index: Int, phase: Float) = SoftRadar.alpha(index, phase, increasedContrast = false)
        assertEquals(0.72f, alpha(top, 0f), 0.001f)
        assertEquals(0.72f, alpha(right, 0.25f), 0.001f)
        assertEquals(0.72f * 0.2f, alpha(bottom, 0f), 0.001f)
        assertTrue(alpha(top, 0.2f) > alpha(top, 0.4f))
        assertEquals(alpha(SoftRadar.CENTER, 0f), alpha(SoftRadar.CENTER, 0.6f), 0f)
        assertEquals(0.9f, SoftRadar.alpha(top, 0f, increasedContrast = true), 0.001f)
    }
}
