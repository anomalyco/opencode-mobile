package ai.opencode.feature.drawer

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.DateClient
import ai.opencode.core.dependencies.TestClock
import ai.opencode.core.dependencies.UuidClient
import ai.opencode.core.sharing.SharedKeys
import ai.opencode.core.store.StoreOf
import ai.opencode.core.store.TestStore
import ai.opencode.feature.drawer.HomeFeatureTestSupport.LockIsolated
import ai.opencode.feature.drawer.icons.OpenCodeProjectLookup
import ai.opencode.feature.drawer.list.DrawerSelection
import ai.opencode.feature.drawer.list.selectionActions
import ai.opencode.server.model.OpenCodeProject
import ai.opencode.server.model.OpenCodeSessionPage
import kotlin.time.Duration.Companion.hours
import kotlinx.coroutines.flow.flowOf
import org.junit.Assert.assertFalse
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

    private fun flat(
        state: HomeFeature.State,
        collapsed: Set<String> = emptySet(),
        grouping: SessionListGrouping = SessionListGrouping.None,
    ): DrawerListModel {
        val projects = OpenCodeProjectLookup(state.projects)
        return DrawerListModel.build(
            state = state,
            inputs = DrawerListInputs(
                selectedSessionID = null,
                reducedMotion = false,
                increasedContrast = false,
                sessionList = DrawerSessionListOptions(grouping = grouping, collapsedSections = collapsed),
            ),
            liftedID = null,
            now = Instant.ofEpochSecond(1_000),
            timestamp = { _, _ -> "" },
            project = { session, _ -> projects.resolved(session) },
        )
    }

    private val DrawerListModel.body get() = (sections.getValue(DrawerListSection.pinned) + sections.getValue(DrawerListSection.recents)).map { it.key }

    private fun key(id: String) = "${server.persistenceID}|$id"

    private fun HomeFeature.State.hiding(vararg entries: Pair<String, SidebarHiddenEntry>) =
        copy(sidebar = sidebar.copy(hiddenEntries = entries.associate { key(it.first) to it.second }))

    private val quietClient get() = client {
        copy(viewSession = { _, _, _ -> }, homeSnapshot = { awaitCancellation() }, transcript = { _, _, _ -> awaitCancellation() })
    }

    private suspend fun TestStore<HomeFeature.State, Action>.sidebar(action: SidebarAction) = send(Action.Sidebar(action))

    private fun hide(id: String, choice: SidebarHideChoice) = SidebarAction.Hide(SidebarHideTarget.Sessions(listOf(id)), choice)

    @Test
    fun hiddenSectionStartsFoldedAtTheBottomAndPendingAttentionForcesActive() {
        val state = home(session("v", 60), session("timed", 50), session("reply", 40), session("waiting", 30), session("pin", 20))
            .hiding(
                "timed" to SidebarHiddenEntry.Until(Instant.ofEpochSecond(5_000)),
                "reply" to SidebarHiddenEntry.UntilReply(1_000),
                "waiting" to SidebarHiddenEntry.Forever,
            )
            .copy(attentionSessionIDs = setOf("waiting"), pinnedSessionKeys = listOf(key("pin")), hiddenSessionKeys = setOf(key("pin")))
        val folded = flat(state)
        assertEquals(listOf("header-Recent", "session-v", "session-waiting", "header-Hidden"), folded.body)
        val header = folded.headers.getValue(DrawerSectionHeaderKind.Hidden)
        assertTrue(header.collapsed)
        assertEquals(3, header.hiddenCount)
        assertFalse(folded.rows.getValue("waiting").hidden)
        assertTrue(folded.rows.getValue("waiting").canUnhide)

        val open = flat(state, collapsed = setOf(SidebarSectionID.hidden))
        assertEquals(listOf("header-Hidden", "session-timed", "session-reply", "session-pin"), open.body.takeLast(4))
        assertEquals("Hidden until reply", open.rows.getValue("reply").accessibilityValue)
        assertEquals("Pinned, Hidden", open.rows.getValue("pin").accessibilityValue)
        assertFalse(open.rows.getValue("timed").draggable)
        assertEquals(listOf("v", "waiting"), SessionKeyboardShortcuts.orderedSessions(state, DrawerSessionListOptions(collapsedSections = setOf(SidebarSectionID.hidden))).map { it.id })

        val allHidden = flat(home(session("a")).hiding("a" to SidebarHiddenEntry.Forever))
        assertEquals(listOf("header-Recent", "header-Hidden"), allHidden.body)
        assertTrue(allHidden.headers.getValue(DrawerSectionHeaderKind.Recent).hasOptions)
    }

    @Test
    fun onlyAFinishedRunOrANewRequestWakesAnUntilReplyHide() {
        val neverRun = session("new", 500).copy(idleMilliseconds = null, viewedMilliseconds = null)
        val status = home(neverRun).statusSnapshot()
        fun wake(session: OpenCodeSession, status: HomeFeature.State.StatusSnapshot = home(session).statusSnapshot()) =
            SidebarHideRules.expiredOrReplied(
                server.persistenceID, mapOf(key(session.id) to SidebarHiddenEntry.UntilReply(100_000)), listOf(session), status, null, Instant.EPOCH,
            ).unhideKeys
        assertEquals(500_000L, SidebarHideRules.activityMilliseconds(neverRun))
        assertTrue("a metadata edit is no reply", wake(neverRun).isEmpty())
        assertEquals(listOf(key("new")), wake(neverRun.copy(idleMilliseconds = 200_000)))
        assertTrue(wake(neverRun.copy(idleMilliseconds = 200_000), status.copy(busy = setOf("new"))).isEmpty())
        assertEquals(listOf(key("new")), wake(neverRun, status.copy(attention = setOf("new"))))
    }

    @Test
    fun hideUntilReplyMarksReadWakesOnReplyAndOpeningUnhides() = homeTest { h ->
        val store = h.store(h.state { home(session("a", unread = true), session("b")) }) {
            this[Clock] = TestClock()
            this[OpenCodeClient] = quietClient
        }
        store.exhaustive = false
        store.sidebar(hide("a", SidebarHideChoice.UntilReply))
        assertEquals(SidebarHiddenEntry.UntilReply(1_000), h.shared(SidebarSharedKeys.hiddenEntries)[key("a")])
        assertFalse(store.state.isUnread(store.state.sessions.first()))

        store.send(Action.SnapshotRefreshed(snapshot(listOf(session("a").copy(idleMilliseconds = 2_000, viewedMilliseconds = 2_000), session("b")))))
        assertFalse(store.state.isHidden("a"))
        assertTrue(store.state.isUnread(store.state.sessions.first { it.id == "a" }))

        store.sidebar(hide("b", SidebarHideChoice.Forever))
        store.send(Action.SessionTapped("b"))
        assertFalse(store.state.isHidden("b"))
        assertTrue(h.shared(SidebarSharedKeys.hiddenEntries).isEmpty())
    }

    @Test
    fun anOlderPageWakesARepliedSession() = homeTest { h ->
        h.setShared(SidebarSharedKeys.hiddenEntries, mapOf(key("old") to SidebarHiddenEntry.UntilReply(500), "other|old" to SidebarHiddenEntry.UntilReply(500)))
        val store = h.store(h.state { home(session("a")) })
        store.exhaustive = false
        val page = OpenCodeSessionPage(listOf(session("old")), null)
        store.send(Action.SessionPages(SessionPagesAction.OlderLoaded(Result.success(page))))
        assertEquals(setOf("other|old"), store.state.sidebar.hiddenEntries.keys)
        assertTrue(store.state.isUnread(store.state.sessions.first { it.id == "old" }))
    }

    @Test
    fun hideAllSkipsBusyWaitingAndOtherServersAndExpires() = homeTest { h ->
        val clock = TestClock()
        val start = Instant.ofEpochSecond(10_000)
        val now = LockIsolated(start)
        val state = h.state {
            home(session("idle"), session("unread", unread = true), session("run"), session("ask"), active = setOf("run"))
                .copy(attentionSessionIDs = setOf("ask"))
        }
        val ids = flat(state).headers.getValue(DrawerSectionHeaderKind.Recent).hideableIDs
        assertEquals(setOf("idle", "unread"), ids.toSet())
        assertEquals(listOf("idle"), flat(state, grouping = SessionListGrouping.Status).headers.getValue(DrawerSectionHeaderKind.Recent).hideableIDs)
        assertEquals(listOf("idle", "unread"), flat(state, grouping = SessionListGrouping.Project).projects.getValue("p").hideableIDs.sorted())

        val store = h.store(state) {
            this[Clock] = clock
            this[DateClient] = DateClient { now.value }
        }
        store.exhaustive = false
        val all = listOf("idle", "unread", "run", "ask")
        store.sidebar(SidebarAction.Hide(SidebarHideTarget.Section("elsewhere", DrawerListModel.SECTION_RECENT, all), SidebarHideChoice.FourHours))
        assertTrue(store.state.hiddenSessionIDs.isEmpty())
        store.sidebar(SidebarAction.Hide(SidebarHideTarget.Section(server.persistenceID, DrawerListModel.SECTION_RECENT, all), SidebarHideChoice.FourHours))
        assertEquals(setOf("idle", "unread"), store.state.hiddenSessionIDs)

        now.setValue(start.plusSeconds(4 * 3_600))
        clock.advance(4.hours)
        store.receive(Action.Sidebar(SidebarAction.PruneHiddenSessions))
        assertTrue(store.state.hiddenSessionIDs.isEmpty())
    }

    @Test
    fun everyHideChoiceRecordsItsEntry() = homeTest { h ->
        val store = h.store(h.state { home(session("a")) }) {
            this[Clock] = TestClock()
            this[OpenCodeClient] = quietClient
        }
        store.exhaustive = false
        val expected = listOf(1L, 4L, 24L, 168L).map { SidebarHiddenEntry.Until(Instant.EPOCH.plusSeconds(it * 3_600)) } +
            listOf(SidebarHiddenEntry.UntilReply(1_000), SidebarHiddenEntry.Forever)
        for ((choice, entry) in SidebarHideChoice.entries.zip(expected)) {
            store.sidebar(hide("a", choice))
            assertEquals(entry, store.state.effectiveHiddenEntries["a"])
        }
        store.send(Action.ToggleHidden("a"))
        assertFalse(store.state.isHidden("a"))
    }

    @Test
    fun manualSortMovesWithinSiblingsAndKeepsUnloadedRanks() = homeTest { h ->
        val web = OpenCodeProject(id = "web", name = "web", directory = "/web")
        val api = OpenCodeProject(id = "api", name = "api", directory = "/api")
        fun at(project: OpenCodeProject, id: String, updated: Long) = session(id, updated).copy(projectID = project.id, directory = project.directory)
        h.setShared(SidebarSharedKeys.manualOrder, mapOf(server.persistenceID to listOf("unloaded", "w1", "a1", "gone", "w2"), "other" to listOf("x")))
        h.setShared(SharedKeys.sessionListGrouping, SessionListGrouping.Status)
        val state = h.state {
            HomeFeature.State(server, snapshot(listOf(at(web, "w1", 30), at(api, "a1", 20), at(web, "w2", 10), at(web, "w3", 40)), projects = listOf(web, api)))
                .copy(sessionDetail = null)
        }
        val store = h.store(state)
        store.exhaustive = false
        store.sidebar(SidebarAction.SetSort(SidebarSort.Manual))
        assertEquals(listOf("header-Recent", "session-w1", "session-a1", "session-w2", "session-w3"), flat(store.state, grouping = SessionListGrouping.Status).body)

        store.send(Action.SessionListGroupingChanged(SessionListGrouping.Status))
        assertEquals(SessionListGrouping.None, store.state.sidebar.preferences.manualGrouping)
        store.send(Action.SessionListGroupingChanged(SessionListGrouping.Project))
        assertEquals(SessionListGrouping.Status, h.shared(SharedKeys.sessionListGrouping))
        val grouped = flat(store.state)
        assertFalse(grouped.rows.getValue("w1").canMoveUp)
        assertTrue(grouped.rows.getValue("w1").canMoveDown)
        assertFalse(grouped.rows.getValue("w1").canHide)
        assertFalse(grouped.rows.getValue("w3").canMoveDown)

        store.sidebar(SidebarAction.MoveManualSession("w1", 1))
        assertEquals(listOf("unloaded", "w2", "a1", "gone", "w1", "w3"), h.shared(SidebarSharedKeys.manualOrder)[server.persistenceID])
        assertEquals(listOf("x"), h.shared(SidebarSharedKeys.manualOrder)["other"])
        assertEquals(listOf("a1", "w2", "w1", "w3"), SessionKeyboardShortcuts.orderedSessions(store.state).map { it.id })
    }

    @Test
    fun customSectionsAreCreatedAssignedRenamedAndRemoved() = homeTest { h ->
        val store = h.store(h.state { home(session("a", 30), session("b", 20), session("c", 10)) }) {
            this[UuidClient] = UuidClient.incrementing()
        }
        store.exhaustive = false
        store.sidebar(SidebarAction.ShowPrompt(SidebarPrompt.PickSection(listOf("c"))))
        assertEquals(SidebarPrompt.CreateSection(listOf("c")), store.state.sidebar.prompt)
        store.sidebar(SidebarAction.CreateSection("  Focus ", listOf("c")))
        assertNull(store.state.sidebar.prompt)
        val id = store.state.sidebar.sections.single().id
        assertEquals(SidebarSection(id, "Focus", listOf(key("c"))), h.shared(SidebarSharedKeys.sections).single())

        store.sidebar(SidebarAction.AssignToSection(listOf("b"), id))
        val model = flat(store.state)
        assertEquals(listOf("header-section-$id", "session-b", "session-c", "header-Recent", "session-a"), model.body)
        assertFalse(model.rows.getValue("a").draggable)
        assertEquals(listOf("a"), model.headers.getValue(DrawerSectionHeaderKind.Recent).hideableIDs)

        store.sidebar(SidebarAction.SetSort(SidebarSort.Manual))
        store.sidebar(SidebarAction.MoveManualSession("b", -1))
        assertEquals(listOf(key("b"), key("c")), store.state.sidebar.sections.single().sessionKeys)

        store.sidebar(SidebarAction.RenameSection(id, "Later"))
        assertEquals("Later", flat(store.state).userSections.getValue(id).name)
        store.sidebar(SidebarAction.AssignToSection(listOf("b"), null))
        assertNull(store.state.sidebarSectionID("b"))

        assertTrue(h.state { store.state.purgingSession("c") }.sidebar.sections.single().sessionKeys.isEmpty())
        h.setShared(SidebarSharedKeys.sections, store.state.sidebar.sections)

        store.send(Action.SessionListSectionToggled(SidebarSectionID.user(id)))
        store.sidebar(SidebarAction.DeleteSection(id))
        assertTrue(h.shared(SidebarSharedKeys.sections).isEmpty())
        assertTrue(h.shared(SharedKeys.sessionListCollapsedSections).isEmpty())
    }

    @Test
    fun archivedSessionsShowOnlyInSearchAndCanBeUnarchived() = homeTest { h ->
        val old = session("old login", 50).copy(archivedMilliseconds = 1)
        val older = session("older", 10).copy(archivedMilliseconds = 1)
        val clock = TestClock()
        val restored = LockIsolated<List<String>>(emptyList())
        val state = h.state { home(session("login", 100)).let { it.copy(inboxSidebarStatus = it.inboxSidebarStatus.copy(archived = listOf(old))) } }
        assertEquals(listOf("catch-up", "whats-new", "header-Recent", "session-login"), flat(state).items.map { it.key })

        val store = h.store(state) {
            this[Clock] = clock
            this[OpenCodeClient] = quietClient.copy(
                archivedSessions = { _, query, _ -> if (query == "login") listOf(old, older) else emptyList() },
                unarchiveSession = { _, id -> restored.setValue(restored.value + id) },
            )
        }
        store.exhaustive = false
        store.send(Action.SearchChanged("login"))
        assertEquals(listOf("header-Recent", "session-login", "header-Archived", "session-old login"), flat(store.state).body)
        store.receive(Action.InboxSidebar(InboxSidebarFeature.Action.ArchivedSearchChanged("login")))
        clock.advance(HomeFeature.sessionSearchDebounce)
        store.receive(Action.InboxSidebar(InboxSidebarFeature.Action.ArchivedSearchResponse("login", listOf(old, older))))
        val found = flat(store.state)
        assertEquals("Archived", found.rows.getValue("older").accessibilityValue)
        assertEquals(listOf("header-Archived", "session-old login"), flat(state.copy(search = "old")).body)

        val sent = mutableListOf<Action>()
        val view = object : StoreOf<HomeFeature.State, Action> {
            override val state get() = store.state
            override val states = flowOf(store.state)
            override fun send(action: Action) { sent += action }
        }
        val selection = DrawerSelection().apply { toggle("old login") }
        val (main, _) = selectionActions(view, selection)
        assertEquals(listOf("Unarchive", "Delete"), main.map { it.title })
        main.first().action()
        store.send(sent.single())
        assertFalse("old login" in flat(store.state).rows)
        store.receive(Action.InboxSidebar(InboxSidebarFeature.Action.UnarchiveResponse("old login", "old login", null)))
        assertEquals(listOf("old login"), restored.value)
    }
}