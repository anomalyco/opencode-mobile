package ai.opencode.feature.drawer

import ai.opencode.core.sharing.SessionListGrouping
import ai.opencode.feature.drawer.HomeFeature.State.Indicator
import ai.opencode.feature.drawer.HomeFeature.State.StatusSnapshot
import ai.opencode.feature.drawer.HomeFeature.State.StatusVisibility
import ai.opencode.feature.drawer.icons.OpenCodeProjectLookup
import ai.opencode.feature.drawer.list.DrawerListModel
import ai.opencode.server.model.OpenCodeSession
import java.time.Instant

object SidebarHideRules {
    data class WakeResult(val unhideKeys: List<String>, val markUnreadIDs: List<String>)

    fun activityMilliseconds(session: OpenCodeSession): Long =
        session.idleMilliseconds ?: session.updatedAt.toEpochMilli()

    /** Only a finished run moves `time.idle`; `time.updated` also moves on metadata edits. */
    private fun hasReplied(session: OpenCodeSession, since: Long): Boolean {
        val idle = session.idleMilliseconds ?: return false
        return idle > since
    }

    fun expiredOrReplied(
        serverID: String,
        entries: Map<String, SidebarHiddenEntry>,
        sessions: List<OpenCodeSession>,
        status: StatusSnapshot,
        selectedSessionID: String?,
        now: Instant,
    ): WakeResult {
        val prefix = "$serverID|"
        val byID by lazy { sessions.associateBy { it.id } }
        val unhide = mutableListOf<String>()
        val markUnread = mutableListOf<String>()
        for ((key, entry) in entries) {
            if (!key.startsWith(prefix)) continue
            val id = key.removePrefix(prefix)
            when (entry) {
                is SidebarHiddenEntry.Until -> if (!entry.deadline.isAfter(now)) unhide += key
                is SidebarHiddenEntry.UntilReply -> {
                    val session = byID[id] ?: continue
                    val hasNewRequest = id in status.attention && session.updatedAt.toEpochMilli() > entry.hiddenAtMilliseconds
                    val hasNewReply = hasReplied(session, entry.hiddenAtMilliseconds) && id !in status.busy
                    if (hasNewRequest || hasNewReply) {
                        unhide += key
                        if (id != selectedSessionID) markUnread += id
                    }
                }
                SidebarHiddenEntry.Forever -> Unit
            }
        }
        return WakeResult(unhide.sorted(), markUnread.sorted())
    }

    fun canHideInBulk(indicator: Indicator, grouping: SessionListGrouping): Boolean =
        indicator == Indicator.none || (indicator.isUnreadLike && grouping != SessionListGrouping.Status)
}

object SidebarProjection {
    fun isHidden(id: String, hidden: Map<String, SidebarHiddenEntry>, status: StatusSnapshot, sort: SidebarSort): Boolean =
        sort == SidebarSort.Recent && id in hidden && (status.visibility == StatusVisibility.Hidden || id !in status.attention)

    fun manualComparator(order: List<String>): Comparator<OpenCodeSession> {
        val rank = HashMap<String, Int>(order.size)
        for ((index, id) in order.withIndex()) rank.putIfAbsent(id, index)
        return compareBy<OpenCodeSession> { rank[it.id] ?: Int.MAX_VALUE }.then(recentSessionsFirst)
    }

    /** Each section's members among [sessions], which arrive newest first; a session shows in the first section claiming it. */
    fun <T> claimSections(
        sections: List<SidebarSection>,
        serverID: String,
        sessions: List<T>,
        sort: SidebarSort,
        id: (T) -> String,
    ): Pair<List<Pair<SidebarSection, List<T>>>, List<T>> {
        if (sections.isEmpty()) return emptyList<Pair<SidebarSection, List<T>>>() to sessions
        val prefix = "$serverID|"
        val position = HashMap<String, Int>(sessions.size)
        for ((index, session) in sessions.withIndex()) position.putIfAbsent(id(session), index)
        val claimed = HashSet<String>()
        val groups = mutableListOf<Pair<SidebarSection, List<T>>>()
        for (section in sections) {
            val members = section.sessionKeys.mapNotNull { key ->
                if (!key.startsWith(prefix)) return@mapNotNull null
                val memberID = key.removePrefix(prefix)
                position[memberID]?.takeIf { claimed.add(memberID) }
            }
            if (members.isEmpty()) continue
            val ordered = if (sort == SidebarSort.Manual) members else members.sorted()
            groups += section to ordered.map { sessions[it] }
        }
        return groups to sessions.filterNot { id(it) in claimed }
    }

    /** Moves [id] [delta] places among [siblings]; every other saved rank keeps its slot. */
    fun moved(order: List<String>, siblings: List<String>, id: String, delta: Int): List<String>? {
        val from = siblings.indexOf(id)
        if (from < 0 || delta == 0) return null
        val to = (from + delta).coerceIn(0, siblings.lastIndex)
        if (to == from) return null
        val reordered = siblings.toMutableList().apply { add(to, removeAt(from)) }.iterator()
        val moving = siblings.toHashSet()
        val ranked = (order + siblings).distinct()
        return ranked.map { if (it in moving) reordered.next() else it }
    }

    /** The sessions [id] sits among in Manual order, as the list projects them. */
    fun manualSiblings(state: HomeFeature.State, id: String): List<String> {
        val serverID = state.server.persistenceID
        val sidebar = state.sidebar
        val recents = state.drawerSessions(includingHidden = true).recents
        val (groups, rest) = claimSections(sidebar.sections, serverID, recents, SidebarSort.Manual) { it.id }
        groups.firstOrNull { (_, members) -> members.any { it.id == id } }?.let { (_, members) -> return members.map { it.id } }
        val sorted = rest.sortedWith(manualComparator(sidebar.manualOrder[serverID].orEmpty()))
        val session = sorted.firstOrNull { it.id == id } ?: return emptyList()
        if (sidebar.preferences.grouping(SessionListGrouping.None) != SessionListGrouping.Project) return sorted.map { it.id }
        val projects = OpenCodeProjectLookup(state.projects)
        val groupID = projects.resolved(session).id
        return sorted.filter { projects.resolved(it).id == groupID }.map { it.id }
    }

    /** What Hide all on [sectionID] may hide now. */
    fun hideable(state: HomeFeature.State, sectionID: String, grouping: SessionListGrouping): List<String> {
        if (state.search.isNotEmpty() || state.sidebar.preferences.sort != SidebarSort.Recent) return emptyList()
        val status = state.statusSnapshot()
        val (_, rest) = claimSections(state.sidebar.sections, state.server.persistenceID, state.drawerSessions.recents, SidebarSort.Recent) { it.id }
        val members = when (grouping) {
            SessionListGrouping.None, SessionListGrouping.Status -> if (sectionID == DrawerListModel.SECTION_RECENT) rest else emptyList()
            SessionListGrouping.Project -> {
                val projects = OpenCodeProjectLookup(state.projects)
                rest.filter { DrawerListModel.projectSectionID(state.server.persistenceID, projects.resolved(it).id) == sectionID }
            }
        }
        return members.filter {
            it.id !in status.busy && it.id !in status.attention && SidebarHideRules.canHideInBulk(status.indicator(it), grouping)
        }.map { it.id }
    }
}
