package ai.opencode.core.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

/**
 * iOS's inset grouped list (Settings, the Project sheet): rows on rounded `groupedCard` cards on the
 * `groupedCanvas`, footnote headers and footers, separators inset to the title. Used by the iOS
 * design; its radius follows [OpenCodeRadius.group].
 */
/** The geometry of iOS's inset grouped list. */
object OpenCodeGroupedMetrics {
    /** The card's inset from the screen edge. */
    val sideInset: Dp = 16.dp
    /** iOS 26's grouped section radius. */
    val cardRadius: Dp get() = OpenCodeRadius.group
    /** A row's leading and trailing inset inside its card. */
    val rowInset: Dp = 16.dp
    /** A row's minimum height; the body's line height and padding usually set more. */
    val rowMinHeight: Dp = 52.dp
    /** The icon tile iOS puts before a Settings row. */
    val iconSize: Dp = 29.dp
    val iconRadius: Dp = 7.dp
    /** Between a row's tile and its text. */
    val iconSpacing: Dp = 12.dp
    /** Where a row's text starts: the row inset, the tile and its gap. */
    val textStart: Dp = rowInset + iconSize + iconSpacing
    /** Section headers and footers sit one row inset in from the card's edge. */
    val chromeInset: Dp = rowInset
}

/**
 * The text extent before a row's title on the current page: none on pages without leading tiles,
 * a tile and a gap where they have them. Separators inset to the title's start.
 */
val LocalOpenCodeGroupedLeadingWidth = staticCompositionLocalOf { 0.dp }

/** An inset grouped section: rows on one rounded card, with no border or shadow. */
@Composable
fun OpenCodeGroupedCard(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    val shape = RoundedCornerShape(OpenCodeGroupedMetrics.cardRadius)
    Column(
        modifier
            .fillMaxWidth()
            .clip(shape)
            .background(OpenCodeTheme.colors.groupedCard, shape),
        content = content,
    )
}

/** A section header above its card: footnote in the secondary colour. */
@Composable
fun OpenCodeGroupedHeader(text: String, modifier: Modifier = Modifier) {
    Text(
        text,
        style = OpenCodeTextStyles.footnote,
        color = OpenCodeTheme.colors.secondaryText,
        modifier = modifier.semantics { heading() },
    )
}

/** A section footer under its card: footnote in the secondary colour. */
@Composable
fun OpenCodeGroupedFooter(text: String, modifier: Modifier = Modifier) {
    Text(text, style = OpenCodeTextStyles.footnote, color = OpenCodeTheme.colors.secondaryText, modifier = modifier)
}

/** The rule between two rows, inset to where the title starts. */
@Composable
fun OpenCodeGroupedDivider(startInset: Dp = OpenCodeGroupedMetrics.rowInset) {
    HorizontalDivider(
        Modifier.padding(start = startInset),
        thickness = 0.5.dp,
        color = OpenCodeTheme.colors.rowDivider,
    )
}

/** One row: at least 52 dp tall, 16 dp in from its card's edges. */
@Composable
fun OpenCodeGroupedRow(
    modifier: Modifier = Modifier,
    onClick: (() -> Unit)? = null,
    enabled: Boolean = true,
    role: Role? = Role.Button,
    content: @Composable RowScope.() -> Unit,
) {
    val clickable = if (onClick != null) Modifier.clickable(enabled = enabled, role = role, onClick = onClick) else Modifier
    Row(
        modifier
            .fillMaxWidth()
            .then(clickable)
            .heightIn(min = OpenCodeGroupedMetrics.rowMinHeight)
            .padding(horizontal = OpenCodeGroupedMetrics.rowInset, vertical = 11.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OpenCodeGroupedMetrics.iconSpacing),
        content = content,
    )
}

/** The 29 × 29 tinted tile before a Settings row, its symbol in white. */
@Composable
fun OpenCodeGroupedIconTile(symbol: String, color: Color, modifier: Modifier = Modifier) {
    Box(
        modifier
            .size(OpenCodeGroupedMetrics.iconSize)
            .background(color, RoundedCornerShape(OpenCodeGroupedMetrics.iconRadius)),
        contentAlignment = Alignment.Center,
    ) {
        OpenCodeIcon(symbol, contentDescription = null, size = 17.dp, tint = Color.White)
    }
}

/** A navigation row's small chevron, in the tertiary colour. */
@Composable
fun OpenCodeDisclosureChevron(modifier: Modifier = Modifier) {
    OpenCodeIcon(SFSymbol.ChevronRight, contentDescription = null, size = 13.dp, tint = OpenCodeTheme.colors.tertiaryText, modifier = modifier)
}

/** A row's trailing value: body text in the secondary colour. */
@Composable
fun OpenCodeGroupedValue(text: String, modifier: Modifier = Modifier, maxLines: Int = 1) {
    Text(
        text,
        style = OpenCodeTextStyles.body,
        color = OpenCodeTheme.colors.secondaryText,
        maxLines = maxLines,
        overflow = TextOverflow.Ellipsis,
        modifier = modifier,
    )
}

/** The switch at the end of a toggle row. */
@Composable
fun OpenCodeGroupedSwitch(checked: Boolean, onCheckedChange: ((Boolean) -> Unit)?, enabled: Boolean) {
    OpenCodeSwitch(checked = checked, onCheckedChange = onCheckedChange, enabled = enabled)
}
