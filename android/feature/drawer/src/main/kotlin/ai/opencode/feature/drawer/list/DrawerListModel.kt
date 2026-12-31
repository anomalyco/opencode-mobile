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
import ai.opencode.feature.drawer.SidebarHideRules
import ai.opencode.feature.drawer.SidebarHiddenEntry
import ai.opencode.feature.drawer.SidebarProjection
import ai.opencode.feature.drawer.SidebarSection
import ai.opencode.feature.drawer.SidebarSectionID
import ai.opencode.feature.drawer.SidebarSort
import ai.opencode.feature.drawer.archivedSearchResults
import ai.opencode.feature.drawer.effectiveHiddenEntries
import ai.opencode.feature.drawer.isPinned
import ai.opencode.feature.drawer.placeholderSession
import ai.opencode.feature.drawer.recentSessionsFirst
import ai.opencode.feature.drawer.statusSnapshot
import ai.opencode.feature.drawer.style.DrawerSectionHeaderKind
import ai.opencode.server.OpenCodeServer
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
    data class UserSectionHeader(val sectionID: String) : DrawerListItem

    /** A stable `LazyColumn` key. */
    val key: String
        get() = when (this) {
            CatchUp -> "catch-up"
            WhatsNew -> "whats-new"
            is Header -> "header-${kind.name}"
            is Session -> "session-$id"
            Empty -> "empty"
            Footer -> "footer"
            is Ghost -> "ghost-$index"
            ServerNote -> "server-note"
            is ProjectHeader -> "project-$projectID"
            is ShowMore -> "show-more-$projectID"
            is UserSectionHeader -> "header-section-$sectionID"
        }
}

/** The most important status mark among a folded section's hidden rows. */
enum class DrawerHiddenMark { Attention, Unread, Working }

/** How a session row lays out. */
data class DrawerRowDesign(
    val showTime: Boolean,
    val showProject: Boolean,
    val twoLine: Boolean,
    val showTile: Boolean,
) {
    companion object {
        fun of(options: DrawerSessionListOptions, underProject: Boolean): DrawerRowDesign {
            val showProject = options.showsProject && !underProject
            return DrawerRowDesign(
                showTime = options.showsTime,
                showProject = showProject,
                twoLine = showProject,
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
    /** Shown in the Hidden section, or found by a search. */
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
    /** First or last item behind a project's rail, for its end insets. */
    val isFirstInGroup: Boolean = false,
    val isLastInGroup: Boolean = false,
    /** Row layout. */
    val design: DrawerRowDesign,
    val hiddenUntilReply: Boolean = false,
    val canHide: Boolean = false,
    val canUnhide: Boolean = hidden,
    val isPinned: Boolean = isPinnedSection,
    val canMoveUp: Boolean = false,
    val canMoveDown: Boolean = false,
    val archived: Boolean = false,
) {
    enum class Unsent { Sending, Failed }

    val groupID: String? get() = project?.id

    /** What the row's mark and status group show: a failed unsent message outranks all but attention. */
    internal val shownIndicator: Indicator
        get() = if (unsent == Unsent.Failed && indicator != Indicator.attention) Indicator.failed else indicator

    /** TalkBack's state for the row. */
    val accessibilityValue: String
        get() {
            val parts = mutableListOf<String>()
            if (isPinned) parts += localized(R.string.drawer_row_pinned_state)
            if (muted) parts += localized(R.string.drawer_row_muted_state)
            if (hidden) parts += localized(if (hiddenUntilReply) R.string.drawer_sidebar_hidden_until_reply else R.string.drawer_row_hidden_state)
            if (archived) parts += localized(R.string.drawer_archived)
            if (unsent == Unsent.Failed) parts += localized(R.string.drawer_row_unsent_failed_state)
            if (unsent == Unsent.Sending) parts += localized(R.string.drawer_row_unsent_sending_state)
            val status = when (indicator) {
                Indicator.attention -> localized(R.string.drawer_row_needs_input_state)
                Indicator.running -> if (unsent == null) localized(R.string.drawer_row_working_state) else ""
                Indicator.failed -> localized(R.string.drawer_row_failed_state)
                Indicator.unread -> localized(R.string.drawer_row_unread_state)
                Indicator.none -> ""
            }
            if (status.isNotEmpty()) parts += status
            if (design.showProject && project != null) parts += project.name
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
    /** Server Flow: the server the drawer shows, which may still be connecting. */
    val serverSwap: ServerSwapTarget? = null,
    /** The rows chosen in selection mode ([DrawerSelection]). */
    val checkedIDs: Set<String> = emptySet(),
    val sessionList: DrawerSessionListOptions = DrawerSessionListOptions(),
)

data class DrawerSessionListOptions(
    val grouping: SessionListGrouping = SessionListGrouping.None,
    val showsTime: Boolean = false,
    val showsProject: Boolean = false,
    val showsCount: Boolean = true,
    val collapsedSections: Set<String> = emptySet(),
    val expandedProjects: Set<String> = emptySet(),
)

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
    val manual: Boolean = false,
    val hideableIDs: List<String> = emptyList(),
)

data class DrawerUserSection(val id: String, val name: String, val header: DrawerSectionHeaderState)

/** A project over its sessions. */
data class DrawerProjectGroup(
    val project: OpenCodeProject,
    val server: OpenCodeServer,
    val sectionID: String,
    val isFirst: Boolean = false,
    val collapsed: Boolean = false,
    val hiddenCount: Int = 0,
    val showsCount: Boolean = true,
    val hiddenMark: DrawerHiddenMark? = null,
    val hideableIDs: List<String> = emptyList(),
)

data class DrawerListModel(
    val sections: Map<DrawerListSection, List<DrawerListItem>> = emptyMap(),
    val rows: Map<String, DrawerListRow> = emptyMap(),
    val headers: Map<DrawerSectionHeaderKind, DrawerSectionHeaderState> = emptyMap(),
    val shortcuts: DrawerListShortcuts = DrawerListShortcuts(),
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
    val userSections: Map<String, DrawerUserSection> = emptyMap(),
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
        const val SECTION_ARCHIVED = "archived"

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
                if (swap.isConnecting) {
                    // Ghost rows hold the other server's place until it answers.
                    return DrawerListModel(
                        sections = mapOf(
                            DrawerListSection.top to emptyList(),
                            DrawerListSection.pinned to emptyList(),
                            DrawerListSection.recents to listOf(DrawerListItem.Header(DrawerSectionHeaderKind.Recent)) +
                                (0 until ghostCount).map { DrawerListItem.Ghost(it) },
                        ),
                        headers = mapOf(
                            DrawerSectionHeaderKind.Recent to DrawerSectionHeaderState(
                                sectionID = SECTION_RECENT,
                                isFirst = true,
                                isStatic = true,
                            ),
                        ),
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
                canMarkAllRead = catchUpSessions.any { status.indicator(it).isUnreadLike },
                showsWhatsNew = state.showsWhatsNewButton,
            )
            val searching = state.search.isNotEmpty()

            val top = buildList {
                if (serverNote != null && !searching) add(DrawerListItem.ServerNote)
                if (!searching) {
                    add(DrawerListItem.CatchUp)
                    add(DrawerListItem.WhatsNew)
                }
            }

            val hidden = state.effectiveHiddenEntries
            val sort = state.sidebar.preferences.sort
            val manual = !searching && sort == SidebarSort.Manual
            val sessions = state.drawerSessions(includingHidden = hidden.isNotEmpty())
            val rows = LinkedHashMap<String, DrawerListRow>()
            val headers = HashMap<DrawerSectionHeaderKind, DrawerSectionHeaderState>()
            val options = inputs.sessionList
            val grouping = if (searching) SessionListGrouping.None else state.sidebar.preferences.grouping(options.grouping)
            val flatDesign = DrawerRowDesign.of(options, underProject = false)
            val projectDesign = DrawerRowDesign.of(options, underProject = true)

            fun hides(session: OpenCodeSession) =
                hidden.isNotEmpty() && SidebarProjection.isHidden(session.id, hidden, status, sort)
            val hiddenSessions = if (hidden.isEmpty() || searching) emptyList() else
                (sessions.pinned + sessions.recents).filter(::hides).sortedWith(recentSessionsFirst)
            val pinned = if (hiddenSessions.isEmpty()) sessions.pinned else sessions.pinned.filterNot(::hides)
            val recents = if (hiddenSessions.isEmpty()) sessions.recents else sessions.recents.filterNot(::hides)
            val (claimed, unclaimed) = if (searching) emptyList<Pair<SidebarSection, List<OpenCodeSession>>>() to recents else
                SidebarProjection.claimSections(state.sidebar.sections, state.server.persistenceID, recents, sort) { it.id }

            val canDragPins = !searching &&
                !manual &&
                claimed.isEmpty() &&
                grouping == SessionListGrouping.None &&
                SECTION_PINNED !in options.collapsedSections &&
                SECTION_RECENT !in options.collapsedSections

            fun row(session: OpenCodeSession, pinned: Boolean, isHidden: Boolean = searching && session.id in hidden): DrawerListRow {
                val untilReply = isHidden && hidden[session.id] is SidebarHiddenEntry.UntilReply
                return DrawerListRow(
                    session = session,
                    isPinnedSection = pinned,
                    selected = inputs.selectedSessionID == session.id,
                    indicator = status.indicator(session),
                    muted = status.isMuted(session.id),
                    hidden = isHidden,
                    unread = status.isUnread(session),
                    isLifted = liftedID == session.id,
                    time = timestamp(session.updatedAt, now),
                    project = project(session, state.projects),
                    server = state.server,
                    reducedMotion = inputs.reducedMotion,
                    increasedContrast = inputs.increasedContrast,
                    checked = if (inputs.checkedIDs.isEmpty()) null else session.id in inputs.checkedIDs,
                    draggable = canDragPins,
                    design = if (untilReply) flatDesign.copy(twoLine = true) else flatDesign,
                    hiddenUntilReply = untilReply,
                    canHide = sort == SidebarSort.Recent && session.id !in hidden,
                    canUnhide = session.id in hidden,
                )
            }

            val pinnedIDs = HashSet<String>()
            val pinnedRows = mutableListOf<DrawerListRow>()
            for (session in pinned) {
                pinnedIDs += session.id
                pinnedRows += row(session, pinned = true)
            }

            // Unsent sessions lead Recent: they wait on you, and the server can't order them.
            val open = if (state.catchUp == null) state.sessionDetail else null
            val unsentRows = mutableListOf<DrawerListRow>()
            for (draft in state.unsentDrafts) {
                val session = draft.placeholderSession
                if (session.id in pinnedIDs || state.sessions.any { it.id == session.id }) continue
                if (searching && !session.title.contains(state.search.trim(), ignoreCase = true)) continue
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
                    design = flatDesign,
                )
            }

            val pinnedItems = mutableListOf<DrawerListItem>()
            val recentItems = mutableListOf<DrawerListItem>()
            val projects = HashMap<String, DrawerProjectGroup>()
            val userSections = HashMap<String, DrawerUserSection>()

            val history = mutableListOf<DrawerListRow>()
            history += unsentRows
            val ordered = if (manual) unclaimed.sortedWith(SidebarProjection.manualComparator(state.sidebar.manualOrder[state.server.persistenceID].orEmpty())) else unclaimed
            for (session in ordered) {
                if (session.id !in pinnedIDs) history += row(session, pinned = false)
            }

            fun movable(entries: List<DrawerListRow>): List<DrawerListRow> {
                if (!manual) return entries
                val first = entries.indexOfFirst { it.unsent == null }
                return entries.mapIndexed { i, entry ->
                    if (entry.unsent != null) entry else entry.copy(canMoveUp = i > first, canMoveDown = i < entries.lastIndex)
                }
            }

            fun hideable(entries: List<DrawerListRow>): List<String> {
                if (searching || manual) return emptyList()
                return entries.filter {
                    it.unsent == null && it.canHide && it.session.id !in status.busy && it.session.id !in status.attention &&
                        SidebarHideRules.canHideInBulk(it.indicator, grouping)
                }.map { it.session.id }
            }

            fun fold(entries: List<DrawerListRow>, collapsed: Boolean, keepSelected: Boolean): FoldedRows {
                val folded = foldRows(entries, collapsed, keepSelected)
                return if (manual && collapsed && entries.any { !it.selected && it.shownIndicator == Indicator.running }) {
                    folded.copy(hiddenMark = DrawerHiddenMark.Working)
                } else {
                    folded
                }
            }

            var firstSection = pinnedRows.isEmpty()
            var placedOptions = false

            fun header(
                sectionID: String,
                folded: FoldedRows,
                collapsed: Boolean,
                hideableIDs: List<String> = emptyList(),
                hasOptions: Boolean = false,
            ) =
                DrawerSectionHeaderState(
                    sectionID = sectionID,
                    isFirst = firstSection,
                    isStatic = searching,
                    collapsed = collapsed,
                    hiddenCount = folded.hiddenCount,
                    showsCount = options.showsCount,
                    hiddenMark = folded.hiddenMark,
                    hasOptions = hasOptions,
                    manual = manual,
                    hideableIDs = hideableIDs,
                )

            fun place(folded: FoldedRows) {
                firstSection = false
                for (entry in folded.visible) {
                    rows[entry.session.id] = entry
                    recentItems += DrawerListItem.Session(entry.session.id)
                }
            }

            fun addSection(
                kind: DrawerSectionHeaderKind,
                sectionID: String,
                entries: List<DrawerListRow>,
                keepSelected: Boolean,
            ) {
                if (entries.isEmpty()) return
                val collapsed = !searching && sectionID in options.collapsedSections
                val folded = fold(movable(entries), collapsed, keepSelected)
                val hideableIDs = if (kind == DrawerSectionHeaderKind.Recent) hideable(entries) else emptyList()
                headers[kind] = header(sectionID, folded, collapsed, hideableIDs, hasOptions = !searching && !placedOptions)
                recentItems += DrawerListItem.Header(kind)
                placedOptions = true
                place(folded)
            }

            for ((section, members) in claimed) {
                val sectionID = SidebarSectionID.user(section.id)
                val collapsed = sectionID in options.collapsedSections
                val folded = fold(movable(members.map { row(it, pinned = false) }), collapsed, keepSelected = true)
                userSections[section.id] = DrawerUserSection(section.id, section.name, header(sectionID, folded, collapsed))
                recentItems += DrawerListItem.UserSectionHeader(section.id)
                place(folded)
            }

            when (grouping) {
                SessionListGrouping.None -> {
                    addSection(DrawerSectionHeaderKind.Recent, SECTION_RECENT, history, keepSelected = true)
                }
                SessionListGrouping.Status -> {
                    val unread = mutableListOf<DrawerListRow>()
                    val running = mutableListOf<DrawerListRow>()
                    val idle = mutableListOf<DrawerListRow>()
                    for (entry in history) {
                        when (entry.shownIndicator) {
                            Indicator.attention, Indicator.failed, Indicator.unread -> unread += entry
                            Indicator.running -> running += entry
                            Indicator.none -> idle += entry
                        }
                    }
                    val questions = state.questionSessionIDs
                    unread.sortWith(compareBy<DrawerListRow> { UnreadTier.of(it, questions) }.thenBy(recentSessionsFirst) { it.session })
                    running.sortWith(compareBy<DrawerListRow> { busyStart(it.session) }.thenBy { it.session.id })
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
                            .thenBy { it },
                    )
                    if (sortedIDs.isNotEmpty()) {
                        headers[DrawerSectionHeaderKind.Projects] = DrawerSectionHeaderState(
                            sectionID = SECTION_PROJECTS,
                            isFirst = firstSection,
                            isStatic = true,
                            hasOptions = true,
                        )
                        recentItems += DrawerListItem.Header(DrawerSectionHeaderKind.Projects)
                        placedOptions = true
                        firstSection = false
                    }
                    for (i in sortedIDs.indices) {
                        val groupID = sortedIDs[i]
                        val entries = movable(groups.getValue(groupID))
                        val sample = groupMeta.getValue(groupID)
                        val groupProject = sample.project ?: continue
                        val sectionID = projectSectionID(sample.server.persistenceID, groupProject.id)
                        val collapsed = sectionID in options.collapsedSections
                        val folded = fold(entries, collapsed, keepSelected = true)
                        projects[groupID] = DrawerProjectGroup(
                            project = groupProject,
                            server = sample.server,
                            sectionID = sectionID,
                            isFirst = i == 0,
                            collapsed = collapsed,
                            hiddenCount = folded.hiddenCount,
                            showsCount = options.showsCount,
                            hiddenMark = folded.hiddenMark,
                            hideableIDs = hideable(entries),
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
                                rows[entry.session.id] = entry.copy(
                                    design = projectDesign,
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
                val collapsed = !searching && SECTION_PINNED in options.collapsedSections
                val folded = fold(pinnedRows, collapsed, keepSelected = true)
                headers[DrawerSectionHeaderKind.Pinned] = DrawerSectionHeaderState(
                    sectionID = SECTION_PINNED,
                    isFirst = true,
                    isStatic = searching,
                    collapsed = collapsed,
                    hiddenCount = folded.hiddenCount,
                    showsCount = options.showsCount,
                    hiddenMark = folded.hiddenMark,
                    hasOptions = !searching && !placedOptions,
                )
                placedOptions = true
                pinnedItems += DrawerListItem.Header(DrawerSectionHeaderKind.Pinned)
                for (entry in folded.visible) {
                    rows[entry.session.id] = entry
                    pinnedItems += DrawerListItem.Session(entry.session.id)
                }
            }

            if (!placedOptions && (claimed.isNotEmpty() || hiddenSessions.isNotEmpty())) {
                val kind = if (grouping == SessionListGrouping.Project) DrawerSectionHeaderKind.Projects else DrawerSectionHeaderKind.Recent
                headers[kind] = DrawerSectionHeaderState(
                    sectionID = if (kind == DrawerSectionHeaderKind.Projects) SECTION_PROJECTS else SECTION_RECENT,
                    isFirst = firstSection,
                    isStatic = true,
                    hasOptions = true,
                    manual = manual,
                )
                recentItems += DrawerListItem.Header(kind)
                firstSection = false
            }

            if (hiddenSessions.isNotEmpty()) {
                val collapsed = SidebarSectionID.isCollapsed(SidebarSectionID.hidden, options.collapsedSections)
                val entries = hiddenSessions.map {
                    row(it, pinned = false, isHidden = true).copy(draggable = false, isPinned = state.isPinned(it.id))
                }
                val folded = foldRows(entries, collapsed, keepSelected = false).copy(hiddenMark = null)
                headers[DrawerSectionHeaderKind.Hidden] = header(SidebarSectionID.hidden, folded, collapsed)
                recentItems += DrawerListItem.Header(DrawerSectionHeaderKind.Hidden)
                place(folded)
            }

            val archived = if (searching) state.archivedSearchResults().filter { it.id !in rows } else emptyList()
            if (archived.isNotEmpty()) {
                headers[DrawerSectionHeaderKind.Archived] = DrawerSectionHeaderState(SECTION_ARCHIVED, isFirst = firstSection, isStatic = true)
                recentItems += DrawerListItem.Header(DrawerSectionHeaderKind.Archived)
                place(
                    FoldedRows(
                        archived.map {
                            row(it, pinned = false, isHidden = false).copy(
                                indicator = Indicator.none,
                                muted = false,
                                unread = false,
                                design = flatDesign,
                                canHide = false,
                                canUnhide = false,
                                archived = true,
                            )
                        },
                        hiddenCount = 0,
                        hiddenMark = null,
                    ),
                )
            }

            if (pinnedRows.isEmpty() && recentItems.isEmpty() && (searching || state.hasConnected) && state.drawerListFooter == null) {
                recentItems += DrawerListItem.Empty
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
                headers = headers,
                shortcuts = shortcuts,
                serverNote = serverNote,
                search = state.search,
                footer = footer,
                pagesRead = if (footer != null) state.sessionPages.pagesRead else 0,
                serverID = swap?.id ?: state.server.persistenceID,
                reducedMotion = inputs.reducedMotion,
                increasedContrast = inputs.increasedContrast,
                projects = projects,
                userSections = userSections,
            )
        }
    }
}

private enum class UnreadTier {
    Question, Approval, Unread;

    companion object {
        fun of(row: DrawerListRow, questions: Set<String>): UnreadTier = when {
            row.indicator != Indicator.attention -> Unread
            row.session.id in questions -> Question
            else -> Approval
        }
    }
}

private fun busyStart(session: OpenCodeSession): Long {
    val busy = session.busyMilliseconds ?: return Long.MAX_VALUE
    val idle = session.idleMilliseconds
    return if (idle != null && busy < idle) Long.MAX_VALUE else busy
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
        when (entry.shownIndicator) {
            Indicator.attention -> mark = DrawerHiddenMark.Attention
            Indicator.failed, Indicator.unread -> if (mark != DrawerHiddenMark.Attention) mark = DrawerHiddenMark.Unread
            Indicator.running -> if (mark == null) mark = DrawerHiddenMark.Working
            Indicator.none -> Unit
        }
    }
    return FoldedRows(visible, hiddenCount, mark)
}
