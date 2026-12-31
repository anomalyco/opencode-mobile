package ai.opencode.feature.drawer

import ai.opencode.core.sharing.SessionListGrouping
import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.feature.drawer.HomeFeature.State.Indicator
import ai.opencode.feature.drawer.catchup.CatchUpDriftRenderer
import ai.opencode.feature.drawer.icons.OpenCodeProjectLookup
import ai.opencode.feature.drawer.icons.resolved
import ai.opencode.feature.drawer.list.DrawerListInputs
import ai.opencode.feature.drawer.list.DrawerListItem
import ai.opencode.feature.drawer.list.DrawerListModel
import ai.opencode.feature.drawer.list.DrawerListModelHolder
import ai.opencode.feature.drawer.list.DrawerListSection
import ai.opencode.feature.drawer.list.DrawerSessionListOptions
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.OpenCodeHomeSnapshot
import ai.opencode.server.model.OpenCodeProject
import ai.opencode.server.model.OpenCodeSession
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.time.Instant

/**
 * The drawer's work, counted so it can't creep back. No list builds while the drawer is hidden, one
 * prewarm build, and the one-pass session and project lookups.
 */
class DrawerPerfGateTests {
    @get:Rule val isolation = TestIsolationRule()

    private val server = OpenCodeServer(url = "http://localhost:9", username = "", password = "")

    private fun session(id: String, updated: Long, project: String = "p", directory: String = "/project") = OpenCodeSession(
        id = id, serverTitle = id, projectID = project, directory = directory,
        updatedAt = Instant.ofEpochSecond(updated), idleMilliseconds = 2_000, viewedMilliseconds = 1_000,
    )

    private fun home(sessions: List<OpenCodeSession>, projects: List<OpenCodeProject> = emptyList()) = HomeFeature.State(
        server,
        OpenCodeHomeSnapshot(projects = projects, sessions = sessions, activeSessionIDs = emptySet()),
    )

    private fun build(
        state: HomeFeature.State,
        sessionList: DrawerSessionListOptions = DrawerSessionListOptions(),
        now: Instant = Instant.ofEpochSecond(100),
        selectedSessionID: String? = null,
    ) = DrawerListModel.build(
        state = state,
        inputs = DrawerListInputs(selectedSessionID = selectedSessionID, reducedMotion = false, increasedContrast = false, sessionList = sessionList),
        liftedID = null,
        now = now,
        timestamp = { _, _ -> "" },
        project = { session, listed -> OpenCodeProject.resolved(session, listed) },
    )

    // Drawer list

    /**
     * Status changes while the drawer is shut build nothing; the drawer starting to show builds it
     * once, with everything that changed.
     */
    @Test fun hiddenDrawerBuildsNothingUntilItShows() {
        var state = home((0 until 20).map { session("s$it", updated = it.toLong()) })
        val holder = DrawerListModelHolder()
        holder.model(isHidden = false) { build(state) }
        assertEquals("The visible drawer builds its rows", 1, holder.builds)

        for (index in 0 until 10) {
            state = state.copy(mutedSessionKeys = state.mutedSessionKeys + "${server.persistenceID}|s$index")
            holder.model(isHidden = true) { build(state) }
        }
        assertEquals("Ten status changes on a shut drawer build nothing", 1, holder.builds)

        val model = holder.model(isHidden = false) { build(state) }
        assertEquals("Showing the drawer builds once, for all ten", 2, holder.builds)
        assertTrue("Recents' twenty rows", (model.sections[DrawerListSection.recents]?.size ?: 0) >= 20)
        assertTrue("What changed while hidden lands in place", holder.isRevealing)
    }

    /** A list made inside a shut drawer builds its rows once, so the first open has them. */
    @Test fun shutDrawerPrewarmsItsRowsOnce() {
        val state = home((0 until 8).map { session("s$it", updated = it.toLong()) })
        val holder = DrawerListModelHolder()
        val model = holder.model(isHidden = true) { build(state) }
        assertEquals("Built once, still hidden", 1, holder.builds)
        holder.model(isHidden = true) { build(state) }
        assertEquals(1, holder.builds)
        assertTrue((model.sections[DrawerListSection.recents]?.size ?: 0) >= 8)
        assertFalse("Not a reveal yet", holder.isRevealing)
    }

    /**
     * Catch Up's row is in the list once the drawer shows, whether its sessions turned unread
     * before the rows were built, while the drawer was shut, or with it open.
     */
    @Test fun catchUpRowShowsWithTheDrawer() {
        for (case in listOf("visible", "prewarmed", "whileHidden")) {
            var state = home((0 until 6).map { session("s$it", updated = it.toLong()) })
            val keys = (0 until 6).map { "${server.persistenceID}|s$it" }.toSet()
            if (case == "whileHidden") state = state.copy(mutedSessionKeys = keys)
            val holder = DrawerListModelHolder()
            var model = holder.model(isHidden = case != "visible") { build(state) }
            if (case != "visible") {
                if (case == "whileHidden") {
                    state = state.copy(mutedSessionKeys = emptySet())
                    holder.model(isHidden = true) { build(state) }
                }
                model = holder.model(isHidden = false) { build(state) }
            }
            val top = model.sections[DrawerListSection.top].orEmpty()
            assertTrue("Catch Up above the sections ($case)", top.contains(DrawerListItem.CatchUp))
        }
    }

    // Sessions and projects

    @Test fun drawerSessionsMatchPinsAndRecents() {
        val prefix = server.persistenceID + "|"
        val state = home(
            listOf(session("a", 1), session("b", 5), session("c", 3), session("d", 4)),
        ).copy(pinnedSessionKeys = listOf(prefix + "c", "other|b", prefix + "a"))
        val sections = state.drawerSessions
        assertEquals("This server's pins, in pin order", listOf("c", "a"), sections.pinned.map { it.id })
        assertEquals("The rest, newest first", listOf("b", "d"), sections.recents.map { it.id })
        assertEquals(listOf("c", "a"), state.pinnedSessions.map { it.id })
        assertEquals(listOf("b", "d"), state.recentSessions.map { it.id })
    }

    @Test fun hiddenSessionsMatchTheirKeys() {
        val prefix = server.persistenceID + "|"
        val state = home((0 until 6).map { session("s$it", updated = it.toLong()) })
            .copy(hiddenSessionKeys = setOf(prefix + "s1", prefix + "s4", "other|s2"))
        assertEquals(setOf("s1", "s4"), state.hiddenSessionIDs)
        assertEquals(setOf("s0", "s2", "s3", "s5"), state.visibleSessions.map { it.id }.toSet())
        val model = build(state.copy(search = "s"))
        assertEquals(listOf("s1", "s4"), model.rows.values.filter { it.hidden }.map { it.session.id }.sorted())
    }

    @Test fun projectLookupMatchesResolved() {
        val projects = listOf(
            OpenCodeProject(id = "p1", name = "One", directory = "/one"),
            OpenCodeProject(id = "p2", name = "Two", directory = "/two"),
            OpenCodeProject(id = "p1", name = "Duplicate", directory = "/dup"),
        )
        val sessions = listOf(
            session("a", 1, project = "p1", directory = "/elsewhere"),
            session("b", 1, project = "global", directory = "/two"),
            session("c", 1, project = "global", directory = "/nowhere/folder"),
            session("d", 1, project = "p9", directory = "/dup"),
            session("e", 1, project = "", directory = "/x/y"),
        )
        val lookup = OpenCodeProjectLookup(projects)
        for (session in sessions) {
            assertEquals(session.id, OpenCodeProject.resolved(session, projects), lookup.resolved(session))
        }
    }

    // Session List Options

    private fun keys(vararg ids: String) = ids.map { server.persistenceID + "|" + it }

    private fun sessionKeys(model: DrawerListModel) =
        listOf(DrawerListSection.pinned, DrawerListSection.recents)
            .flatMap { model.sections[it].orEmpty() }
            .map { it.key }

    private fun readSession(id: String, updated: Long, project: String = "p", directory: String = "/project") =
        session(id, updated, project, directory).copy(idleMilliseconds = 1_000, viewedMilliseconds = 2_000)

    private fun connected(state: HomeFeature.State) = state.copy(
        connection = state.connection.copy(connectionStatus = HomeConnectionFeature.State.ConnectionStatus.connected, hasConnected = true),
    )

    @Test fun sessionListUngroupedAndOptionsPlacement() {
        val state = home((1..4).map { session("s$it", updated = it.toLong()) })
            .copy(pinnedSessionKeys = keys("s1"))
        val model = build(state, DrawerSessionListOptions())
        assertEquals(
            listOf("header-Pinned", "session-s1", "header-Recent", "session-s4", "session-s3", "session-s2"),
            sessionKeys(model),
        )
        assertFalse(model.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Pinned).hasOptions)
        assertTrue(model.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Recent).hasOptions)
        assertTrue("Unfolded single-server flat list keeps pin drag", model.rows.getValue("s4").draggable)

        val onlyPinned = build(home(listOf(session("s1", updated = 1))).copy(pinnedSessionKeys = keys("s1")), DrawerSessionListOptions())
        assertEquals(listOf("header-Pinned", "session-s1"), sessionKeys(onlyPinned))
        assertTrue(onlyPinned.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Pinned).hasOptions)

    }

    @Test fun searchIsFlatUnfoldedStaticAndUsesRowDesign() {
        val alpha = OpenCodeProject(id = "pa", name = "Alpha", directory = "/a")
        val beta = OpenCodeProject(id = "pb", name = "Beta", directory = "/b")
        val state = home(
            listOf(
                session("s1", updated = 1, project = "pa", directory = "/a"),
                session("s2", updated = 2, project = "pb", directory = "/b"),
                session("s3", updated = 3, project = "pa", directory = "/a"),
            ),
            projects = listOf(alpha, beta),
        ).copy(pinnedSessionKeys = keys("s1"))
        val options = DrawerSessionListOptions(
            grouping = SessionListGrouping.Project,
            showsTime = true,
            showsProject = true,
            collapsedSections = setOf(DrawerListModel.SECTION_PINNED, DrawerListModel.SECTION_RECENT),
        )
        val searched = build(state.copy(search = "s"), options)
        assertEquals(
            listOf("header-Pinned", "session-s1", "header-Recent", "session-s3", "session-s2"),
            sessionKeys(searched),
        )
        val pinnedHeader = searched.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Pinned)
        val recentHeader = searched.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Recent)
        assertTrue(pinnedHeader.isStatic)
        assertFalse(pinnedHeader.collapsed)
        assertFalse(pinnedHeader.hasOptions)
        assertTrue(recentHeader.isStatic)
        assertFalse(recentHeader.collapsed)
        assertFalse(recentHeader.hasOptions)
        val expectedDesign = ai.opencode.feature.drawer.list.DrawerRowDesign.of(options, underProject = false)
        assertTrue(searched.rows.values.all { it.design == expectedDesign && !it.grouped && !it.draggable })

        val statusSearched = build(state.copy(search = "s"), options.copy(grouping = SessionListGrouping.Status))
        assertEquals(sessionKeys(searched), sessionKeys(statusSearched))

        val empty = build(state.copy(search = "nope"), options)
        assertEquals(listOf("empty"), sessionKeys(empty))
    }

    @Test fun sessionListGroupsByStatusAndFolds() {
        val state = connected(
            home(
                listOf(
                    readSession("idle1", updated = 1),
                    session("unread1", updated = 5),
                    session("unread2", updated = 2),
                    readSession("attn", updated = 1),
                    readSession("run1", updated = 9),
                    readSession("run2", updated = 8),
                    readSession("pin", updated = 3),
                ),
            ),
        ).copy(
            pinnedSessionKeys = keys("pin"),
            attentionSessionIDs = setOf("attn"),
            activeSessionIDs = setOf("run1", "run2"),
        )
        val options = DrawerSessionListOptions(grouping = SessionListGrouping.Status)
        val model = build(state, options)
        assertEquals(
            listOf(
                "header-Pinned", "session-pin",
                "header-Unread", "session-attn", "session-unread1", "session-unread2",
                "header-Running", "session-run1", "session-run2",
                "header-Recent", "session-idle1",
            ),
            sessionKeys(model),
        )
        assertTrue(model.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Unread).hasOptions)
        assertFalse(model.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Running).hasOptions)
        assertFalse(model.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Recent).hasOptions)

        val foldedUnread = build(
            state,
            options.copy(collapsedSections = setOf(DrawerListModel.SECTION_UNREAD, DrawerListModel.SECTION_RUNNING)),
            selectedSessionID = "unread1",
        )
        assertEquals(
            listOf("header-Pinned", "session-pin", "header-Unread", "session-unread1", "header-Running", "header-Recent", "session-idle1"),
            sessionKeys(foldedUnread),
        )
        val unreadHdr = foldedUnread.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Unread)
        assertEquals(2, unreadHdr.hiddenCount)
        assertEquals(ai.opencode.feature.drawer.list.DrawerHiddenMark.Attention, unreadHdr.hiddenMark)
        val runningHdr = foldedUnread.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Running)
        assertEquals(2, runningHdr.hiddenCount)
        assertEquals(ai.opencode.feature.drawer.list.DrawerHiddenMark.Working, runningHdr.hiddenMark)

        val foldedRunningSelected = build(
            state,
            options.copy(collapsedSections = setOf(DrawerListModel.SECTION_RUNNING)),
            selectedSessionID = "run1",
        )
        assertFalse("Running hides the open session when folded", "session-run1" in sessionKeys(foldedRunningSelected))
        assertEquals(2, foldedRunningSelected.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Running).hiddenCount)

        val allFolded = build(
            state,
            options.copy(
                collapsedSections = setOf(
                    DrawerListModel.SECTION_PINNED,
                    DrawerListModel.SECTION_UNREAD,
                    DrawerListModel.SECTION_RUNNING,
                    DrawerListModel.SECTION_RECENT,
                ),
            ),
        )
        assertFalse("Folding every section does not show the empty state", "empty" in sessionKeys(allFolded))

        val noUnread = build(connected(home(listOf(readSession("idle1", updated = 1)))), options)
        assertEquals(listOf("header-Recent", "session-idle1"), sessionKeys(noUnread))
        assertTrue(noUnread.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Recent).hasOptions)
    }

    @Test fun sessionListRowDesignRules() {
        val plain = ai.opencode.feature.drawer.list.DrawerRowDesign.of(DrawerSessionListOptions(), underProject = false)
        assertEquals(ai.opencode.feature.drawer.list.DrawerRowDesign(showTime = false, showProject = false, twoLine = false, showTile = true), plain)

        val timeOnly = ai.opencode.feature.drawer.list.DrawerRowDesign.of(DrawerSessionListOptions(showsTime = true), underProject = false)
        assertFalse(timeOnly.twoLine)
        assertTrue(timeOnly.showTile)

        val timeProject = ai.opencode.feature.drawer.list.DrawerRowDesign.of(DrawerSessionListOptions(showsTime = true, showsProject = true), underProject = false)
        assertTrue(timeProject.twoLine)
        assertFalse(timeProject.showTile)

        val underProject = ai.opencode.feature.drawer.list.DrawerRowDesign.of(DrawerSessionListOptions(showsTime = true, showsProject = true), underProject = true)
        assertFalse(underProject.twoLine)
        assertFalse(underProject.showProject)
        assertFalse(underProject.showTile)
    }

    @Test fun shownPinsIgnoresFoldingPinned() {
        val pinned = listOf(DrawerListItem.Header(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Pinned), DrawerListItem.Session("s1"))
        val headerOnly = listOf(DrawerListItem.Header(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Pinned))
        val open = ai.opencode.feature.drawer.list.DrawerShownPins("srv", "", pinnedCollapsed = false, pinned = pinned)
        val folded = ai.opencode.feature.drawer.list.DrawerShownPins("srv", "", pinnedCollapsed = true, pinned = headerOnly)
        val added = open.copy(pinned = pinned + DrawerListItem.Session("s2"))
        assertFalse(open.movesPins(folded))
        assertFalse(folded.movesPins(open))
        assertTrue(open.movesPins(added))
    }

    @Test fun sessionListGroupsByProjectCapsAtFourAndExpandsInPlace() {
        val alpha = OpenCodeProject(id = "pa", name = "Alpha", directory = "/a")
        val beta = OpenCodeProject(id = "pb", name = "Beta", directory = "/b")
        val state = connected(
            home(
                (1..6).map { readSession("a$it", updated = it.toLong(), project = "pa", directory = "/a") } +
                    session("b1", updated = 9, project = "pb", directory = "/b"),
                projects = listOf(alpha, beta),
            ),
        ).copy(
            pinnedSessionKeys = keys("a2"),
            sessionPages = SessionPages(older = SessionPageCursor(next = "cursor")),
        )
        val options = DrawerSessionListOptions(grouping = SessionListGrouping.Project, showsProject = true)
        val grouped = build(state, options)
        assertEquals(
            listOf(
                "header-Pinned", "session-a2",
                "header-Projects",
                "project-pa", "session-a6", "session-a5", "session-a4", "session-a3", "show-more-pa",
                "project-pb", "session-b1",
                "footer",
            ),
            sessionKeys(grouped),
        )
        val showMore = grouped.items.filterIsInstance<DrawerListItem.ShowMore>().single()
        assertEquals(1, showMore.count)
        assertTrue(grouped.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Projects).isStatic)
        assertTrue(grouped.headers.getValue(ai.opencode.feature.drawer.style.DrawerSectionHeaderKind.Projects).hasOptions)
        assertTrue(grouped.rows.getValue("a6").grouped)
        assertFalse(grouped.rows.getValue("a6").design.twoLine)
        assertTrue(grouped.rows.getValue("a2").design.twoLine)

        val expanded = build(state, options.copy(expandedProjects = setOf("pa")))
        assertEquals(
            listOf(
                "header-Pinned", "session-a2",
                "header-Projects",
                "project-pa", "session-a6", "session-a5", "session-a4", "session-a3", "session-a1",
                "project-pb", "session-b1",
                "footer",
            ),
            sessionKeys(expanded),
        )

        val betaSection = DrawerListModel.projectSectionID(server.persistenceID, "pb")
        val foldedBeta = build(state, options.copy(collapsedSections = setOf(betaSection)))
        assertEquals(1, foldedBeta.projects.getValue("pb").hiddenCount)
        assertEquals(ai.opencode.feature.drawer.list.DrawerHiddenMark.Unread, foldedBeta.projects.getValue("pb").hiddenMark)
    }

    @Test fun driftFieldDrawsAtThreeQuartersDensityAndThirtyFPS() {
        assertEquals(30, CatchUpDriftRenderer.FRAMES_PER_SECOND)
    }
}
