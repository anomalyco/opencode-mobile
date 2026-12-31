package ai.opencode.feature.drawer.list

import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.feature.drawer.InboxSidebarRow
import ai.opencode.feature.drawer.R
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.onLongClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.testTag
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import java.time.Instant

/**
 * One archived session: a tap opens it (or, while selecting, chooses it) and a hold chooses it, as
 * on the drawer's rows ([drawerRowInteraction]). A sideways swipe is left to the drawer, so a left
 * swipe closes it.
 */
@Composable
internal fun InboxSidebarSessionRow(
    row: InboxSidebarRow,
    now: Instant,
    selected: Boolean,
    checked: Boolean?,
    select: () -> Unit,
    held: () -> Unit,
) {
    val colors = OpenCodeTheme.colors
    val hold = remember(row.id) { DrawerRowHoldState() }
    val currentSelect by rememberUpdatedState(select)
    val currentHeld by rememberUpdatedState(held)
    // While the drawer selects, the chosen rows' tint stands in for the open session's.
    val openTint = if (checked == null && selected) colors.text.copy(alpha = 0.08f) else Color.Transparent
    val checkedTint = checkedRowTint()
    val checkedTintAlpha = rememberCheckedTintAlpha(checked == true)
    val selectLabel = stringResource(R.string.drawer_row_select_action)
    val selectedText = stringResource(R.string.drawer_row_selected)
    val notSelectedText = stringResource(R.string.drawer_row_not_selected)
    Box(
        Modifier
            .fillMaxWidth()
            .background(openTint)
            .drawBehind {
                val tintAlpha = checkedTintAlpha()
                if (tintAlpha > 0f) drawRect(checkedTint.copy(alpha = checkedTint.alpha * tintAlpha))
            }
            .drawerRowInteraction(
                interaction = DrawerRowInteraction(
                    sessionID = row.id,
                    reorderable = false,
                    select = { currentSelect() },
                    pressed = {},
                    held = { currentHeld() },
                ),
                hold = hold,
                list = { null },
                row = { null },
            )
            .semantics(mergeDescendants = true) {
                testTag = "inbox-row-${row.id}"
                role = Role.Button
                onClick { currentSelect(); true }
                if (checked == null) onLongClick(selectLabel) { currentHeld(); true }
                when (checked) {
                    true -> stateDescription = selectedText
                    false -> stateDescription = notSelectedText
                    null -> Unit
                }
            },
    ) {
        InboxSidebarRowView(row, now, checked)
    }
}

/** Title and age, then project, with the leading slot for selection mode's check. */
@Composable
internal fun InboxSidebarRowView(row: InboxSidebarRow, now: Instant, checked: Boolean?) {
    val colors = OpenCodeTheme.colors
    val age = InboxSidebarRow.age(row.updatedAt, now)
    val description = buildList {
        row.project?.let(::add)
        add(age)
    }.joinToString(", ")
    Row(
        Modifier
            .fillMaxWidth()
            .padding(horizontal = InboxSidebarMetrics.edge, vertical = 10.dp)
            .clearAndSetSemantics {
                contentDescription = row.title
                stateDescription = description
            },
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        SelectionLead(
            checked = checked,
            restWidth = 8.dp,
            selectWidth = 18.dp,
            checkSize = 18.dp,
            modifier = Modifier.padding(top = 2.dp).height(18.dp),
        ) {
            Spacer(Modifier.size(8.dp))
        }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    row.title,
                    style = OpenCodeTextStyles.body,
                    fontWeight = FontWeight.Normal,
                    color = colors.text,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                Spacer(Modifier.width(8.dp))
                Text(age, style = OpenCodeTextStyles.footnote.copy(fontFeatureSettings = "tnum"), color = colors.secondaryText)
            }
            row.project?.let { project ->
                Text(project, style = OpenCodeTextStyles.subheadline, color = colors.secondaryText, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

internal object InboxSidebarMetrics {
    val edge = 20.dp
}
