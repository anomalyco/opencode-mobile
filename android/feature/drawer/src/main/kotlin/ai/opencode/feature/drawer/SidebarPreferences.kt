package ai.opencode.feature.drawer

import ai.opencode.core.sharing.FileDirectory
import ai.opencode.core.sharing.InstantSerializer
import ai.opencode.core.sharing.SessionListGrouping
import ai.opencode.core.sharing.SharedKey
import ai.opencode.core.sharing.shared
import ai.opencode.core.strings.localized
import ai.opencode.core.ui.SFSymbol
import androidx.annotation.StringRes
import java.time.Instant
import kotlin.time.Duration
import kotlin.time.Duration.Companion.days
import kotlin.time.Duration.Companion.hours
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

@Serializable
enum class SidebarSort(@StringRes private val titleRes: Int) {
    @SerialName("recent") Recent(R.string.drawer_sidebar_sort_recent),
    @SerialName("manual") Manual(R.string.drawer_sidebar_sort_manual),
    ;

    val title: String get() = localized(titleRes)

    val groupings: List<SessionListGrouping>
        get() = when (this) {
            Recent -> SessionListGrouping.entries
            Manual -> listOf(SessionListGrouping.None, SessionListGrouping.Project)
        }
}

enum class SidebarHideChoice(
    val duration: Duration?,
    @StringRes private val titleRes: Int,
    val symbol: SFSymbol,
) {
    OneHour(1.hours, R.string.drawer_sidebar_hide_1h, SFSymbol.Clock),
    FourHours(4.hours, R.string.drawer_sidebar_hide_4h, SFSymbol.Clock),
    OneDay(1.days, R.string.drawer_sidebar_hide_1d, SFSymbol.Clock),
    OneWeek(7.days, R.string.drawer_sidebar_hide_1w, SFSymbol.Clock),
    UntilReply(null, R.string.drawer_sidebar_hide_until_reply, SFSymbol.ArrowUturnBackward),
    Forever(null, R.string.drawer_sidebar_hide_forever, SFSymbol.EyeSlash),
    ;

    val title: String get() = localized(titleRes)
}

@Serializable
data class SidebarPreferences(
    val sort: SidebarSort = SidebarSort.Recent,
    val manualGrouping: SessionListGrouping = SessionListGrouping.None,
) {
    fun grouping(recent: SessionListGrouping): SessionListGrouping = when (sort) {
        SidebarSort.Recent -> recent
        SidebarSort.Manual -> if (manualGrouping in sort.groupings) manualGrouping else SessionListGrouping.None
    }
}

@Serializable
data class SidebarSection(
    val id: String,
    val name: String,
    val sessionKeys: List<String>,
)

@Serializable
sealed interface SidebarHiddenEntry {
    @Serializable @SerialName("until")
    data class Until(@Serializable(with = InstantSerializer::class) val deadline: Instant) : SidebarHiddenEntry

    @Serializable @SerialName("untilReply")
    data class UntilReply(val hiddenAtMilliseconds: Long) : SidebarHiddenEntry

    @Serializable @SerialName("forever")
    data object Forever : SidebarHiddenEntry
}

object SidebarSectionID {
    const val hidden = "hidden"

    fun user(id: String): String = "section:$id"

    /** Hidden starts folded, so its membership in [toggled] means unfolded. */
    fun isCollapsed(id: String, toggled: Set<String>): Boolean = (id in toggled) != (id == hidden)
}

sealed interface SidebarHideTarget {
    val sessionIDs: List<String>

    data class Sessions(override val sessionIDs: List<String>) : SidebarHideTarget
    data class Section(val serverID: String, val sectionID: String, override val sessionIDs: List<String>) : SidebarHideTarget
}

sealed interface SidebarPrompt {
    val sessionIDs: List<String> get() = emptyList()

    data class Hide(val target: SidebarHideTarget) : SidebarPrompt {
        override val sessionIDs: List<String> get() = if (target is SidebarHideTarget.Sessions) target.sessionIDs else emptyList()
    }
    data class PickSection(override val sessionIDs: List<String>) : SidebarPrompt
    data class CreateSection(override val sessionIDs: List<String>) : SidebarPrompt
    data class RenameSection(val sectionID: String, val name: String) : SidebarPrompt
}

data class SidebarState(
    val preferences: SidebarPreferences = SidebarPreferences(),
    val sections: List<SidebarSection> = emptyList(),
    val hiddenEntries: Map<String, SidebarHiddenEntry> = emptyMap(),
    val manualOrder: Map<String, List<String>> = emptyMap(),
    val prompt: SidebarPrompt? = null,
) {
    companion object {
        fun stored() = SidebarState(
            preferences = shared(SidebarSharedKeys.preferences).value,
            sections = shared(SidebarSharedKeys.sections).value,
            hiddenEntries = shared(SidebarSharedKeys.hiddenEntries).value,
            manualOrder = shared(SidebarSharedKeys.manualOrder).value,
        )
    }
}

object SidebarSharedKeys {
    val preferences =
        SharedKey.fileStorage(FileDirectory.Documents, "sidebar-preferences.json", SidebarPreferences())
    val sections =
        SharedKey.fileStorage<List<SidebarSection>>(FileDirectory.Documents, "sidebar-sections.json", emptyList())
    val hiddenEntries =
        SharedKey.fileStorage<Map<String, SidebarHiddenEntry>>(FileDirectory.Documents, "sidebar-hidden-entries.json", emptyMap())
    val manualOrder =
        SharedKey.fileStorage<Map<String, List<String>>>(FileDirectory.Documents, "sidebar-manual-order.json", emptyMap())
}
