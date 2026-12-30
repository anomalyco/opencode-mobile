package ai.opencode.feature.drawer.list

import ai.opencode.core.sharing.SessionListGrouping
import ai.opencode.core.strings.localized
import ai.opencode.feature.drawer.DrawerListFooter
import ai.opencode.feature.drawer.HomeFeature
import ai.opencode.feature.drawer.HomeFeature.State.Indicator
import ai.opencode.feature.drawer.R
import ai.opencode.feature.drawer.ServerSwapTarget
import ai.opencode.feature.drawer.ServerSwitchNote
import ai.opencode.feature.drawer.drawerListFooter
import ai.opencode.feature.drawer.drawerSessions
import ai.opencode.feature.drawer.hiddenSessionIDs
import ai.opencode.feature.drawer.placeholderSession
import ai.opencode.feature.drawer.statusSnapshot
import ai.opencode.feature.drawer.style.DrawerSectionHeaderKind
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.friendlyName
import ai.opencode.server.model.OpenCodeHomeSnapshot
import ai.opencode.server.model.OpenCodeProject
import ai.opencode.server.model.OpenCodeSession
import java.time.Instant

/*
 * What the drawer's list shows, built from Home's state in one pass. Rows get these values, never a
 * store. Pure: the list view keys a `LazyColumn` by [DrawerListItem.key] and compares
 * [DrawerListRow]s to decide what recomposes.
 *
 * `DrawerTunables` are constants here, so rows read them directly.
 */

enum class DrawerListSection { top, pinned, recents }

sealed interface DrawerListItem {
    data object CatchUp : DrawerListItem
    data object WhatsNew : DrawerListItem
    /** Under Catch Up while the server has archived sessions. */
    data object Archived : DrawerListItem
    data class Header(val kind: DrawerSectionHeaderKind) : DrawerListItem
    data class Session(val id: String) : DrawerListItem
    data object Empty : DrawerListItem
    /** Under the last row while more sessions can be read ([DrawerListFooter]). */
    data object Footer : DrawerListItem
    /** Server Flow: a row's place while the server picked answers. */
    data class Ghost(val index: Int) : DrawerListItem
    /** Server Flow: a switch went back on its own. */
    data object ServerNote : DrawerListItem
    /** Session List Options: a project over its sessions. */
    data class ProjectHeader(val projectID: String) : DrawerListItem
    /** Session List Options: under a project's first sessions while it has more. */
    data class ShowMore(val projectID: String, val count: Int) : DrawerListItem

    /** A stable `LazyColumn` key. */
    val key: String
        get() = when (this) {
            CatchUp -> "catch-up"
            WhatsNew -> "whats-new"
            Archived -> "archived"
            is Header -> "header-${kind.name}"
            is Session -> "session-$id"
            Empty -> "empty"
            Footer -> "footer"
            is Ghost -> "ghost-$index"
            ServerNote -> "server-note"
            is ProjectHeader -> "project-$projectID"
            is ShowMore -> "show-more-$projectID"
        }
}

/** The most important status mark among a folded section's hidden rows. */
enum class DrawerHiddenMark { Attention, Unread, Working }

/** How a session row lays out while Session List Options is on. */
data class DrawerRowDesign(
    val showTime: Boolean,
    val showProject: Boolean,
    val showServer: Boolean,
    val twoLine: Boolean,
    val showTile: Boolean,
) {
    companion object {
        fun of(options: DrawerSessionListOptions, underProject: Boolean): DrawerRowDesign {
            val showTime = options.showsTime
            val showProject = options.showsProject && !underProject
            val showServer = options.showsServer && options.canShowServer && !underProject
            return DrawerRowDesign(
                showTime = showTime,
                showProject = showProject,
                showServer = showServer,
                twoLine = showProject || showServer,
                showTile = !showProject && !underProject,
            )
        }
    }
}

/** One session row, compared to decide which rows to recompose. */
data class DrawerListRow(
    val session: OpenCodeSession,
    val isPinnedSection: Boolean,
    val selected: Boolean,
    val indicator: Indicator,
    val muted: Boolean,
    /** Hidden from the list; it shows only while searching. */
    val hidden: Boolean = false,
    val unread: Boolean,
    val isLifted: Boolean,
    val time: String,
    val project: OpenCodeProject?,
    val server: OpenCodeServer,
    val reducedMotion: Boolean,
    val increasedContrast: Boolean,
    /** Whether the row is chosen while the drawer selects rows ([DrawerSelection]); null when it isn't. */
    val checked: Boolean? = null,
    /** A new session whose first message only this phone has; null for a session the server has. */
    val unsent: Unsent? = null,
    /** A hold can drag the row to pin it or move its pin. */
    val draggable: Boolean = true,
    /** Session List Options: the row sits under its project's header, behind the project's rail. */
    val grouped: Boolean = false,
    /** Session List Options: first or last item behind a project's rail, for its end insets. */
    val isFirstInGroup: Boolean = false,
    val isLastInGroup: Boolean = false,
    /** Session List Options: a session of another saved server, which opens by switching to it. */
    val remote: Boolean = false,
    /** Session List Options: the server's name, when shown on the row. */
    val serverLabel: String? = null,
    /** Session List Options: row layout; null uses the default list row. */
    val design: DrawerRowDesign? = null,
) {
    enum class Unsent { Sending, Failed }

    /** The row's project among every listed server's. */
    val groupID: String? get() = project?.let { if (remote) server.persistenceID + "|" + it.id else it.id }

    /** TalkBack's state for the row. */
    val accessibilityValue: String
        get() {
            val parts = mutableListOf<String>()
            if (isPinnedSection) parts += localized(R.string.drawer_row_pinned_state)
            if (muted) parts += localized(R.string.drawer_row_muted_state)
            if (hidden) parts += localized(R.string.drawer_row_hidden_state)
            if (unsent == Unsent.Failed) parts += localized(R.string.drawer_row_unsent_failed_state)
            if (unsent == Unsent.Sending) parts += localized(R.string.drawer_row_unsent_sending_state)
            val status = when (indicator) {
                Indicator.attention -> localized(R.string.drawer_row_needs_input_state)
                Indicator.running -> if (unsent == null) localized(R.string.drawer_row_working_state) else ""
                Indicator.unread -> localized(R.string.drawer_row_unread_state)
                Indicator.none -> ""
            }
            if (status.isNotEmpty()) parts += status
            if (serverLabel != null && (design == null || design.showServer)) parts += serverLabel
            if (design?.showProject == true && project != null) parts += project.name
            if (time.isNotEmpty()) parts += time
            return parts.joinToString(", ")
        }
}

/** What the list shows besides its rows. */
data class DrawerListShortcuts(
    val catchUpCount: Int = 0,
    /** Catch Up just finished with nothing left: the finish's identity (`CatchUpFeature.State.finishes`), played once. */
    val catchUpFinish: Int? = null,
    val canMarkAllRead: Boolean = false,
    val showsWhatsNew: Boolean = false,
) {
    val catchUpFinished: Boolean get() = catchUpFinish != null
    val showsCatchUp: Boolean get() = catchUpCount > 0 || catchUpFinished
}

/** The list's view-local inputs beyond Home's state. */
data class DrawerListInputs(
    val selectedSessionID: String?,
    val reducedMotion: Boolean,
    val increasedContrast: Boolean,
    /** Section headers always show. */
    val alwaysShowsHeaders: Boolean = true,
    /** Server Flow: the server the drawer shows, which may still be connecting. */
    val serverSwap: ServerSwapTarget? = null,
    /** The rows chosen in selection mode ([DrawerSelection]). */
    val checkedIDs: Set<String> = emptySet(),
    /** Session List Options, while the experiment is on. */
    val sessionList: DrawerSessionListOptions? = null,
)

data class DrawerSessionListOptions(
    val grouping: SessionListGrouping = SessionListGrouping.None,
    val showsTime: Boolean = false,
    val showsProject: Boolean = false,
    val showsServer: Boolean = false,
    val showsCount: Boolean = true,
    val collapsedSections: Set<String> = emptySet(),
    val expandedProjects: Set<String> = emptySet(),
    /** The other saved servers the list shows, with the sessions last read from each. */
    val otherServers: List<DrawerOtherServer> = emptyList(),
    val canShowServer: Boolean = otherServers.isNotEmpty(),
)

data class DrawerOtherServer(val server: OpenCodeServer, val snapshot: OpenCodeHomeSnapshot)

/** Session List Options: a section header's fold state and trailing controls. */
data class DrawerSectionHeaderState(
    val sectionID: String,
    val isFirst: Boolean,
    val isStatic: Boolean = false,
    val collapsed: Boolean = false,
    val hiddenCount: Int = 0,
    val showsCount: Boolean = true,
    val hiddenMark: DrawerHiddenMark? = null,
    val hasOptions: Boolean = false,
)

/** Session List Options: a project over its sessions. */
data class DrawerProjectGroup(
    val project: OpenCodeProject,
    val server: OpenCodeServer,
    val remote: Boolean,
    val serverLabel: String?,
    val sectionID: String,
    val isFirst: Boolean = false,
    val collapsed: Boolean = false,
    val hiddenCount: Int = 0,
    val showsCount: Boolean = true,
    val hiddenMark: DrawerHiddenMark? = null,
)

data class DrawerListModel(
    val sections: Map<DrawerListSection, List<DrawerListItem>> = emptyMap(),
    val rows: Map<String, DrawerListRow> = emptyMap(),
    val headerFollows: Map<DrawerSectionHeaderKind, Boolean> = emptyMap(),
    /** Session List Options: header metadata; empty when the default list renders. */
    val headers: Map<DrawerSectionHeaderKind, DrawerSectionHeaderState> = emptyMap(),
    val shortcuts: DrawerListShortcuts = DrawerListShortcuts(),
    val archivedCount: Int = 0,
    val serverNote: ServerSwitchNote? = null,
    val search: String = "",
    val footer: DrawerListFooter? = null,
    /** Page answers read: each one checks the footer again. */
    val pagesRead: Int = 0,
    val serverID: String = "",
    val reducedMotion: Boolean = false,
    val increasedContrast: Boolean = false,
    /** Session List Options: the projects with a header, by [DrawerListRow.groupID]. */
    val projects: Map<String, DrawerProjectGroup> = emptyMap(),
) {
    /** Every item in display order. */
    val items: List<DrawerListItem> get() = order.flatMap { sections[it].orEmpty() }

    companion object {
        val order = listOf(DrawerListSection.top, DrawerListSection.pinned, DrawerListSection.recents)

        const val SECTION_PINNED = "pinned"
        const val SECTION_UNREAD = "needs"
        const val SECTION_RUNNING = "running"
        const val SECTION_RECENT = "recent"
        const val SECTION_PROJECTS = "projects-top"

        fun projectSectionID(serverID: String, projectID: String): String = "proj:$serverID|$projectID"

        /** Session List Options: the sessions a project shows before Show N more. */
        const val projectGroupSize = 4
        const val ghostCount = 5

        /**
         * Home's state as the drawer shows it: shortcuts, then Pinned and Recents with their
         * headers. [project] resolves a row's project. Every row has a project: a session in the
         * home folder or at the server's root gets one derived from its directory, so its tile is
         * stable from the first frame.
         */
        fun build(
            state: HomeFeature.State,
            inputs: DrawerListInputs,
            liftedID: String?,
            now: Instant,
            timestamp: (date: Instant, now: Instant) -> String,
            project: (OpenCodeSession, List<OpenCodeProject>) -> OpenCodeProject?,
        ): DrawerListModel {
            var serverNote: ServerSwitchNote? = null
            val swap = inputs.serverSwap
            if (swap != null) {
                val listed = inputs.sessionList?.otherServers.orEmpty().any { it.server.persistenceID == swap.id }
                if (swap.isConnecting && !listed) {
                    // Ghost rows hold the other server's place until it answers.
                    return DrawerListModel(
                        sections = mapOf(
                            DrawerListSection.top to emptyList(),
                            DrawerListSection.pinned to emptyList(),
                            DrawerListSection.recents to listOf(DrawerListItem.Header(DrawerSectionHeaderKind.Recents)) +
                                (0 until ghostCount).map { DrawerListItem.Ghost(it) },
                        ),
                        headerFollows = mapOf(DrawerSectionHeaderKind.Recents to false),
                        search = state.search,
                        serverID = swap.id,
                        reducedMotion = inputs.reducedMotion,
                        increasedContrast = inputs.increasedContrast,
                    )
                }
                serverNote = state.serverSwitchNote
            }
            val status = state.statusSnapshot()
            // Sessions being archived leave the count at once, as they leave the list.
            val archiving = state.inboxSidebarStatus.archivedIDs
            val catchUpSessions = state.sessions.filter { it.id !in archiving && status.needsCatchUp(it) }
            val catchUpCount = catchUpSessions.size
            val shortcuts = DrawerListShortcuts(
                catchUpCount = catchUpCount,
                catchUpFinish = if (state.catchUpState.justFinished && catchUpCount == 0) state.catchUpState.finishes else null,
                canMarkAllRead = catchUpSessions.any { status.indicator(it) == Indicator.unread },
                showsWhatsNew = state.showsWhatsNewButton,
            )
            val archivedCount = if (state.search.isEmpty()) state.inboxSidebarStatus.archived.size else 0
            val showsShortcuts = state.search.isEmpty() && (shortcuts.showsCatchUp || shortcuts.showsWhatsNew) || archivedCount > 0

            val top = buildList {
                if (serverNote != null && state.search.isEmpty()) add(DrawerListItem.ServerNote)
                if (state.search.isEmpty()) {
                    add(DrawerListItem.CatchUp)
                    add(DrawerListItem.WhatsNew)
                }
                if (archivedCount > 0) add(DrawerListItem.Archived)
            }

            // One pass for both lists.
            val sessions = state.drawerSessions
            val pinned = sessions.pinned
            val recents = sessions.recents
            val rows = LinkedHashMap<String, DrawerListRow>()
            val headerFollows = HashMap<DrawerSectionHeaderKind, Boolean>()
            val headers = HashMap<DrawerSectionHeaderKind, DrawerSectionHeaderState>()
            val hiddenIDs = state.hiddenSessionIDs
            val options = if (state.search.isEmpty()) inputs.sessionList else null

            val others = options?.otherServers.orEmpty()
            val remoteRows = LinkedHashMap<String, DrawerListRow>()
            if (others.isNotEmpty()) {
                // A server saved twice lists its sessions once.
                val seen = state.sessions.mapTo(HashSet()) { it.id }
                for (other in others) {
                    val prefix = other.server.persistenceID + "|"
                    for (session in other.snapshot.sessions) {
                        if (session.parentID != null || session.isArchived || prefix + session.id in state.hiddenSessionKeys) continue
                        if (!seen.add(session.id)) continue
                        remoteRows[prefix + session.id] = DrawerListRow(
                            session = session,
                            isPinnedSection = false,
                            selected = false,
                            indicator = if (session.id in other.snapshot.activeSessionIDs) Indicator.running else Indicator.none,
                            muted = false,
                            unread = false,
                            isLifted = false,
                            time = timestamp(session.updatedAt, now),
                            project = project(session, other.snapshot.projects),
                            server = other.server,
                            reducedMotion = inputs.reducedMotion,
                            increasedContrast = inputs.increasedContrast,
                            draggable = false,
                            remote = true,
                        )
                    }
                }
            }

            val canDragPins = if (options == null) {
                true
            } else {
                options.grouping == SessionListGrouping.None &&
                    SECTION_PINNED !in options.collapsedSections &&
                    SECTION_RECENT !in options.collapsedSections &&
                    remoteRows.isEmpty()
            }

            fun row(session: OpenCodeSession, pinned: Boolean) = DrawerListRow(
                session = session,
                isPinnedSection = pinned,
                selected = inputs.selectedSessionID == session.id,
                indicator = status.indicator(session),
                muted = status.isMuted(session.id),
                hidden = session.id in hiddenIDs,
                unread = status.isUnread(session),
                isLifted = liftedID == session.id,
                time = timestamp(session.updatedAt, now),
                project = project(session, state.projects),
                server = state.server,
                reducedMotion = inputs.reducedMotion,
                increasedContrast = inputs.increasedContrast,
                checked = if (inputs.checkedIDs.isEmpty()) null else session.id in inputs.checkedIDs,
                draggable = canDragPins,
            )

            fun header(kind: DrawerSectionHeaderKind, follows: Boolean): List<DrawerListItem> {
                headerFollows[kind] = follows
                return if (inputs.alwaysShowsHeaders || follows) listOf(DrawerListItem.Header(kind)) else emptyList()
            }

            val pinnedIDs = HashSet<String>()
            val pinnedRows = mutableListOf<DrawerListRow>()
            for (session in pinned) {
                pinnedIDs += session.id
                pinnedRows += row(session, pinned = true)
            }
            for (key in state.pinnedSessionKeys) {
                val remote = remoteRows[key] ?: continue
                if (pinnedIDs.add(remote.session.id)) {
                    pinnedRows += remote.copy(isPinnedSection = true)
                }
            }

            // Unsent sessions lead Recents: they wait on you, and the server can't order them.
            val open = if (state.catchUp == null) state.sessionDetail else null
            val unsentRows = mutableListOf<DrawerListRow>()
            for (draft in state.unsentDrafts) {
                val session = draft.placeholderSession
                if (session.id in pinnedIDs || state.sessions.any { it.id == session.id }) continue
                if (state.search.isNotEmpty() && !session.title.contains(state.search.trim(), ignoreCase = true)) continue
                unsentRows += DrawerListRow(
                    session = session,
                    isPinnedSection = false,
                    selected = open != null && open.session == null && open.outboxDraftID == draft.draftID,
                    indicator = if (draft.isFailed) Indicator.none else Indicator.running,
                    muted = false,
                    unread = false,
                    isLifted = false,
                    time = timestamp(session.updatedAt, now),
                    project = project(session, state.projects),
                    server = state.server,
                    reducedMotion = inputs.reducedMotion,
                    increasedContrast = inputs.increasedContrast,
                    unsent = if (draft.isFailed) DrawerListRow.Unsent.Failed else DrawerListRow.Unsent.Sending,
                    draggable = false,
                )
            }

            val pinnedItems = mutableListOf<DrawerListItem>()
            val recentItems = mutableListOf<DrawerListItem>()
            val projects = HashMap<String, DrawerProjectGroup>()

            if (options != null) {
                val serverLabels = HashMap<String, String>()
                fun serverLabel(server: OpenCodeServer): String? =
                    if (!options.canShowServer) null else serverLabels.getOrPut(server.persistenceID) { server.friendlyName }

                val flatDesign = DrawerRowDesign.of(options, underProject = false)
                val projectDesign = DrawerRowDesign.of(options, underProject = true)
                fun styled(item: DrawerListRow, design: DrawerRowDesign): DrawerListRow = item.copy(
                    design = design,
                    serverLabel = if (design.showServer) serverLabel(item.server) else null,
                )

                val history = mutableListOf<DrawerListRow>()
                history += unsentRows
                val listed = mutableListOf<DrawerListRow>()
                for (session in recents) {
                    if (session.id !in pinnedIDs) listed += row(session, pinned = false)
                }
                for (remote in remoteRows.values) {
                    if (remote.session.id !in pinnedIDs) listed += remote
                }
                if (remoteRows.isNotEmpty()) listed.sortByDescending { it.session.updatedAt }
                history += listed

                var firstSection = pinnedRows.isEmpty()
                var placedOptions = false

                fun addSection(
                    kind: DrawerSectionHeaderKind,
                    sectionID: String,
                    entries: List<DrawerListRow>,
                    keepSelected: Boolean,
                ) {
                    if (entries.isEmpty()) return
                    val collapsed = sectionID in options.collapsedSections
                    val folded = foldRows(entries, collapsed, keepSelected)
                    headers[kind] = DrawerSectionHeaderState(
                        sectionID = sectionID,
                        isFirst = firstSection,
                        collapsed = collapsed,
                        hiddenCount = folded.hiddenCount,
                        showsCount = options.showsCount,
                        hiddenMark = folded.hiddenMark,
                        hasOptions = !placedOptions,
                    )
                    headerFollows[kind] = !firstSection || showsShortcuts
                    recentItems += DrawerListItem.Header(kind)
                    placedOptions = true
                    firstSection = false
                    for (entry in folded.visible) {
                        rows[entry.session.id] = styled(entry, flatDesign)
                        recentItems += DrawerListItem.Session(entry.session.id)
                    }
                }

                when (options.grouping) {
                    SessionListGrouping.None -> {
                        addSection(DrawerSectionHeaderKind.Recent, SECTION_RECENT, history, keepSelected = true)
                    }
                    SessionListGrouping.Status -> {
                        val unread = mutableListOf<DrawerListRow>()
                        val running = mutableListOf<DrawerListRow>()
                        val idle = mutableListOf<DrawerListRow>()
                        for (entry in history) {
                            when {
                                entry.indicator == Indicator.attention -> unread += entry
                                entry.unsent == DrawerListRow.Unsent.Failed || entry.indicator == Indicator.unread -> unread += entry
                                entry.indicator == Indicator.running -> running += entry
                                else -> idle += entry
                            }
                        }
                        unread.sortWith(
                            compareBy<DrawerListRow> { if (it.indicator == Indicator.attention) 0 else 1 }
                                .thenByDescending { it.session.updatedAt },
                        )
                        addSection(DrawerSectionHeaderKind.Unread, SECTION_UNREAD, unread, keepSelected = true)
                        addSection(DrawerSectionHeaderKind.Running, SECTION_RUNNING, running, keepSelected = false)
                        addSection(DrawerSectionHeaderKind.Recent, SECTION_RECENT, idle, keepSelected = true)
                    }
                    SessionListGrouping.Project -> {
                        val groups = LinkedHashMap<String, MutableList<DrawerListRow>>()
                        val groupMeta = HashMap<String, DrawerListRow>()
                        for (entry in history) {
                            val groupID = entry.groupID ?: continue
                            if (groupID !in groupMeta) groupMeta[groupID] = entry
                            groups.getOrPut(groupID) { mutableListOf() }.add(entry)
                        }
                        val sortedIDs = groups.keys.sortedWith(
                            compareBy<String> { groupMeta.getValue(it).project?.name.orEmpty().lowercase() }
                                .thenBy { groupMeta.getValue(it).remote }
                                .thenBy { serverLabel(groupMeta.getValue(it).server).orEmpty().lowercase() }
                                .thenBy { it },
                        )
                        if (sortedIDs.isNotEmpty()) {
                            headers[DrawerSectionHeaderKind.Projects] = DrawerSectionHeaderState(
                                sectionID = SECTION_PROJECTS,
                                isFirst = firstSection,
                                isStatic = true,
                                hasOptions = true,
                            )
                            headerFollows[DrawerSectionHeaderKind.Projects] = !firstSection || showsShortcuts
                            recentItems += DrawerListItem.Header(DrawerSectionHeaderKind.Projects)
                            placedOptions = true
                            firstSection = false
                        }
                        for (i in sortedIDs.indices) {
                            val groupID = sortedIDs[i]
                            val entries = groups.getValue(groupID)
                            val sample = groupMeta.getValue(groupID)
                            val groupProject = sample.project ?: continue
                            val sectionID = projectSectionID(sample.server.persistenceID, groupProject.id)
                            val collapsed = sectionID in options.collapsedSections
                            val folded = foldRows(entries, collapsed, keepSelected = true)
                            projects[groupID] = DrawerProjectGroup(
                                project = groupProject,
                                server = sample.server,
                                remote = sample.remote,
                                serverLabel = if (others.isNotEmpty()) serverLabel(sample.server) else null,
                                sectionID = sectionID,
                                isFirst = i == 0,
                                collapsed = collapsed,
                                hiddenCount = folded.hiddenCount,
                                showsCount = options.showsCount,
                                hiddenMark = folded.hiddenMark,
                            )
                            recentItems += DrawerListItem.ProjectHeader(groupID)
                            if (folded.visible.isNotEmpty()) {
                                val expanded = groupID in options.expandedProjects
                                val cap = if (!collapsed && !expanded && folded.visible.size > projectGroupSize) {
                                    projectGroupSize
                                } else {
                                    folded.visible.size
                                }
                                val hasMore = cap < folded.visible.size
                                for (j in 0 until cap) {
                                    val entry = folded.visible[j]
                                    rows[entry.session.id] = styled(entry, projectDesign).copy(
                                        grouped = true,
                                        isFirstInGroup = j == 0,
                                        isLastInGroup = !hasMore && j == cap - 1,
                                    )
                                    recentItems += DrawerListItem.Session(entry.session.id)
                                }
                                if (hasMore) {
                                    recentItems += DrawerListItem.ShowMore(groupID, folded.visible.size - cap)
                                }
                            }
                        }
                    }
                }

                if (pinnedRows.isNotEmpty()) {
                    val collapsed = SECTION_PINNED in options.collapsedSections
                    val folded = foldRows(pinnedRows, collapsed, keepSelected = true)
                    headers[DrawerSectionHeaderKind.Pinned] = DrawerSectionHeaderState(
                        sectionID = SECTION_PINNED,
                        isFirst = true,
                        collapsed = collapsed,
                        hiddenCount = folded.hiddenCount,
                        showsCount = options.showsCount,
                        hiddenMark = folded.hiddenMark,
                        hasOptions = !placedOptions,
                    )
                    headerFollows[DrawerSectionHeaderKind.Pinned] = showsShortcuts
                    pinnedItems += DrawerListItem.Header(DrawerSectionHeaderKind.Pinned)
                    for (entry in folded.visible) {
                        rows[entry.session.id] = styled(entry, flatDesign)
                        pinnedItems += DrawerListItem.Session(entry.session.id)
                    }
                }

                if (pinnedRows.isEmpty() && history.isEmpty() && state.hasConnected && state.drawerListFooter == null) {
                    recentItems += DrawerListItem.Empty
                }
            } else {
                if (pinnedRows.isNotEmpty()) {
                    pinnedItems += header(DrawerSectionHeaderKind.Pinned, follows = showsShortcuts)
                    for (entry in pinnedRows) {
                        rows[entry.session.id] = entry
                        pinnedItems += DrawerListItem.Session(entry.session.id)
                    }
                }
                if (recents.isNotEmpty() || unsentRows.isNotEmpty()) {
                    recentItems += header(DrawerSectionHeaderKind.Recents, follows = pinned.isNotEmpty() || showsShortcuts)
                    for (unsent in unsentRows) {
                        rows[unsent.session.id] = unsent
                        recentItems += DrawerListItem.Session(unsent.session.id)
                    }
                    for (session in recents) {
                        if (session.id in rows) continue
                        rows[session.id] = row(session, pinned = false)
                        recentItems += DrawerListItem.Session(session.id)
                    }
                } else if (pinned.isEmpty() && (state.search.isNotEmpty() || state.hasConnected) && state.drawerListFooter == null) {
                    recentItems += DrawerListItem.Empty
                }
            }

            val footer = state.drawerListFooter
            if (footer != null) recentItems += DrawerListItem.Footer
            return DrawerListModel(
                sections = mapOf(
                    DrawerListSection.top to top,
                    DrawerListSection.pinned to pinnedItems,
                    DrawerListSection.recents to recentItems,
                ),
                rows = rows,
                headerFollows = headerFollows,
                headers = headers,
                shortcuts = shortcuts,
                archivedCount = archivedCount,
                serverNote = serverNote,
                search = state.search,
                footer = footer,
                pagesRead = if (footer != null) state.sessionPages.pagesRead else 0,
                serverID = swap?.id ?: state.server.persistenceID,
                reducedMotion = inputs.reducedMotion,
                increasedContrast = inputs.increasedContrast,
                projects = projects,
            )
        }
    }
}

private data class FoldedRows(
    val visible: List<DrawerListRow>,
    val hiddenCount: Int,
    val hiddenMark: DrawerHiddenMark?,
)

private fun foldRows(entries: List<DrawerListRow>, collapsed: Boolean, keepSelected: Boolean): FoldedRows {
    if (!collapsed) return FoldedRows(entries, hiddenCount = 0, hiddenMark = null)
    val visible = mutableListOf<DrawerListRow>()
    var hiddenCount = 0
    var mark: DrawerHiddenMark? = null
    for (entry in entries) {
        if (keepSelected && entry.selected) {
            visible += entry
            continue
        }
        hiddenCount += 1
        if (entry.indicator == Indicator.attention) {
            mark = DrawerHiddenMark.Attention
        } else if ((entry.indicator == Indicator.unread || entry.unsent == DrawerListRow.Unsent.Failed) && mark != DrawerHiddenMark.Attention) {
            mark = DrawerHiddenMark.Unread
        } else if (entry.indicator == Indicator.running && mark == null) {
            mark = DrawerHiddenMark.Working
        }
    }
    return FoldedRows(visible, hiddenCount, mark)
}
