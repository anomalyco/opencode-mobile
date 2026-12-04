package ai.opencode.feature.settings.ui

import ai.opencode.core.ui.LocalOpenCodeGroupedLeadingWidth
import ai.opencode.core.ui.OpenCodeDisclosureChevron
import ai.opencode.core.ui.OpenCodeGroupedCard
import ai.opencode.core.ui.OpenCodeGroupedDivider
import ai.opencode.core.ui.OpenCodeGroupedFooter
import ai.opencode.core.ui.OpenCodeGroupedHeader
import ai.opencode.core.ui.OpenCodeGroupedIconTile
import ai.opencode.core.ui.OpenCodeGroupedMetrics
import ai.opencode.core.ui.OpenCodeGroupedRow
import ai.opencode.core.ui.OpenCodeGroupedSwitch
import ai.opencode.core.ui.OpenCodeGroupedValue
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.RowScope
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.Dp

/** Settings' names for `:core`'s inset grouped list ([OpenCodeGroupedCard] and friends). */
typealias SettingsGroupMetrics = OpenCodeGroupedMetrics

val LocalSettingsRowLeadingWidth = LocalOpenCodeGroupedLeadingWidth

@Composable
fun SettingsGroupCard(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) = OpenCodeGroupedCard(modifier, content)

@Composable
fun SettingsGroupHeader(text: String, modifier: Modifier = Modifier) = OpenCodeGroupedHeader(text, modifier)

@Composable
fun SettingsGroupFooter(text: String, modifier: Modifier = Modifier) = OpenCodeGroupedFooter(text, modifier)

@Composable
fun SettingsGroupDivider(startInset: Dp = OpenCodeGroupedMetrics.rowInset) = OpenCodeGroupedDivider(startInset)

@Composable
fun SettingsGroupRow(
    modifier: Modifier = Modifier,
    onClick: (() -> Unit)? = null,
    enabled: Boolean = true,
    role: Role? = Role.Button,
    content: @Composable RowScope.() -> Unit,
) = OpenCodeGroupedRow(modifier, onClick, enabled, role, content)

@Composable
fun SettingsIconTile(symbol: String, color: Color, modifier: Modifier = Modifier) = OpenCodeGroupedIconTile(symbol, color, modifier)

@Composable
fun SettingsDisclosureChevron(modifier: Modifier = Modifier) = OpenCodeDisclosureChevron(modifier)

@Composable
fun SettingsGroupValue(text: String, modifier: Modifier = Modifier, maxLines: Int = 1) = OpenCodeGroupedValue(text, modifier, maxLines)

@Composable
fun SettingsGroupSwitch(checked: Boolean, onCheckedChange: ((Boolean) -> Unit)?, enabled: Boolean) =
    OpenCodeGroupedSwitch(checked, onCheckedChange, enabled)
