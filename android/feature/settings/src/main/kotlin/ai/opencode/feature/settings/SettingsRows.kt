package ai.opencode.feature.settings

import ai.opencode.core.motion.MotionPhase
import ai.opencode.core.motion.MotionRole
import ai.opencode.core.motion.rememberReduceMotion
import ai.opencode.core.ui.OpenCodeDesign
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodeRadius
import ai.opencode.core.ui.OpenCodeSwitch
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.OpenCodeTypography
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.fieldFill
import ai.opencode.core.ui.openCodeTapTarget
import ai.opencode.feature.settings.ui.LocalSettingsRowLeadingWidth
import ai.opencode.feature.settings.ui.SettingsDisclosureChevron
import ai.opencode.feature.settings.ui.SettingsGroupCard
import ai.opencode.feature.settings.ui.SettingsGroupDivider
import ai.opencode.feature.settings.ui.SettingsGroupFooter
import ai.opencode.feature.settings.ui.SettingsGroupHeader
import ai.opencode.feature.settings.ui.SettingsGroupMetrics
import ai.opencode.feature.settings.ui.SettingsGroupRow
import ai.opencode.feature.settings.ui.SettingsGroupValue
import ai.opencode.feature.settings.ui.SettingsIconTile
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.VisibilityThreshold
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.Typography
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt

/**
 * A page is a `LazyColumn` of [settingsSection]s, each a rounded card on the grouped canvas with an
 * optional header and footer.
 *
 * Android design: the desktop's card (flat fill inside a hairline border, small radius) parted by
 * hairlines, plain Material icons, the value under the title, no chevron on navigation rows, section
 * headers in the accent colour, and the desktop-derived type scale.
 *
 * iOS design: iOS's inset grouped list. Each section is one rounded card, rows use the body size,
 * carry a tinted 29 × 29 tile on the root page, end in a chevron and part with hairlines inset to
 * the title's start.
 */

/** Settings' type: the desktop-derived scale (Android design), or iOS's Dynamic Type styles (iOS). */
object SettingsText {
    /** Desktop list item (`list.css` 530) at phone size, or iOS's body 17. */
    val title: TextStyle get() = OpenCodeDesign.pick(
        OpenCodeTextStyles.callout.copy(fontWeight = FontWeight.Medium),
        OpenCodeTextStyles.body,
    )

    /** Secondary text under a row, and a section's footer. */
    val summary: TextStyle get() = OpenCodeTextStyles.footnote

    /** The desktop's section header (accent, medium), or iOS's footnote. */
    val header: TextStyle get() = OpenCodeDesign.pick(
        OpenCodeTextStyles.subheadline.copy(fontWeight = FontWeight.Medium),
        OpenCodeTextStyles.footnote,
    )

    /** The app's (Inter) scale, with a larger headline for the Settings top app bar's large title. */
    val typography: Typography get() = OpenCodeTypography.copy(
        headlineMedium = OpenCodeTextStyles.title1,
        headlineLarge = OpenCodeTextStyles.largeTitle,
    )
}

/** System tints for [SettingsIcon] tiles, light and dark. */
enum class SettingsTint(private val light: Long, private val dark: Long) {
    Red(0xFFFF3B30, 0xFFFF453A),
    Orange(0xFFFF9500, 0xFFFF9F0A),
    Yellow(0xFFFFCC00, 0xFFFFD60A),
    Green(0xFF34C759, 0xFF30D158),
    Mint(0xFF00C7BE, 0xFF63E6E2),
    Teal(0xFF30B0C7, 0xFF40CBE0),
    Cyan(0xFF32ADE6, 0xFF64D2FF),
    Blue(0xFF007AFF, 0xFF0A84FF),
    Indigo(0xFF5856D6, 0xFF5E5CE6),
    Purple(0xFFAF52DE, 0xFFBF5AF2),
    Pink(0xFFFF2D55, 0xFFFF375F),
    Brown(0xFFA2845E, 0xFFAC8E68),
    Gray(0xFF8E8E93, 0xFF8E8E93),
    ;

    fun color(isDark: Boolean): Color = Color(if (isDark) dark else light)

    @Composable
    fun color(): Color = color(OpenCodeTheme.colors.isDark)
}

/**
 * The icon in front of a settings row. Android draws a plain 24 dp Material icon in the secondary
 * colour, as Material lists do; iOS draws its tinted tile. [tint] isn't drawn on Android.
 */
@Composable
fun SettingsIcon(symbol: String, tint: SettingsTint, modifier: Modifier = Modifier) {
    if (!LocalSettingsRowIcons.current) return
    if (OpenCodeDesign.isIOS) {
        SettingsIconTile(symbol, tint.color(), modifier)
    } else {
        OpenCodeIcon(symbol, contentDescription = null, modifier = modifier, size = SettingsIconSize, tint = OpenCodeTheme.colors.secondaryText)
    }
}

/**
 * Whether settings rows here draw their leading [SettingsIcon]. The Settings root does, as iOS's
 * settings list and the desktop's settings sidebar do; detail pages don't.
 */
val LocalSettingsRowIcons = staticCompositionLocalOf { false }

/** A settings row's icon size: Material's 24 dp list icon, or iOS's 29 dp tile. */
val SettingsIconSize: Dp get() = OpenCodeDesign.pick(24.dp, SettingsGroupMetrics.iconSize)

@Composable
fun SettingsIcon(symbol: SFSymbol, tint: SettingsTint, modifier: Modifier = Modifier) =
    SettingsIcon(symbol.sfName, tint, modifier)

/** The accessibility text sizes start at AX1, whose body is 28 pt against the default 17 pt. */
@Composable
internal fun isAccessibilitySize(): Boolean = LocalDensity.current.fontScale >= 28f / 17f

/** Minimum row height: 56 dp, or iOS's 52 dp. */
val SettingsRowMinHeight: Dp get() = OpenCodeDesign.pick(56.dp, SettingsGroupMetrics.rowMinHeight)

/**
 * One section of a Settings list: a header (sentence case, in the accent colour as Android's
 * Settings shows one), a [description] line under it, the rows on a card, and a footer.
 */
fun LazyListScope.settingsSection(
    key: Any,
    header: String? = null,
    description: String? = null,
    footer: (@Composable ColumnScope.() -> Unit)? = null,
    rows: @Composable ColumnScope.() -> Unit,
) {
    item(key = key, contentType = "settings-section") {
        val reduceMotion = rememberReduceMotion()
        SettingsSection(
            modifier = Modifier.animateItem(
                // Waits until the sections below have mostly made room, so they don't slide over it.
                fadeInSpec = MotionRole.MicroIn.animation(reduceMotion = reduceMotion, delaySeconds = MotionRole.Layout.curve().duration / 2),
                placementSpec = MotionRole.Layout.animation(reduceMotion = reduceMotion, visibilityThreshold = IntOffset.VisibilityThreshold),
                fadeOutSpec = MotionRole.MicroOut.animation(MotionPhase.Exit, reduceMotion),
            ),
            header = header,
            description = description,
            footer = footer,
            rows = rows,
        )
    }
}

/** Plain-text footer convenience for [settingsSection]. */
fun footerText(text: String): @Composable ColumnScope.() -> Unit = { SettingsFooterText(text) }

@Composable
fun SettingsFooterText(text: String, modifier: Modifier = Modifier) {
    if (OpenCodeDesign.isIOS) {
        SettingsGroupFooter(text, modifier)
    } else {
        Text(
            text,
            style = SettingsText.summary,
            color = OpenCodeTheme.colors.secondaryText,
            modifier = modifier,
        )
    }
}

@Composable
fun SettingsSection(
    modifier: Modifier = Modifier,
    header: String? = null,
    description: String? = null,
    footer: (@Composable ColumnScope.() -> Unit)? = null,
    rows: @Composable ColumnScope.() -> Unit,
) {
    if (OpenCodeDesign.isIOS) {
        IosSettingsSection(modifier, header, description, footer, rows)
    } else {
        AndroidSettingsSection(modifier, header, description, footer, rows)
    }
}

@Composable
private fun AndroidSettingsSection(
    modifier: Modifier = Modifier,
    header: String? = null,
    description: String? = null,
    footer: (@Composable ColumnScope.() -> Unit)? = null,
    rows: @Composable ColumnScope.() -> Unit,
) {
    Column(modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) {
        if (header != null) {
            Text(
                header,
                style = SettingsText.header,
                color = MaterialTheme.colorScheme.primary,
                modifier = Modifier
                    .padding(start = 16.dp, end = 16.dp, top = 8.dp, bottom = if (description != null) 2.dp else 8.dp)
                    .semantics { heading() },
            )
        }
        if (description != null) {
            SettingsFooterText(description, Modifier.padding(start = 16.dp, end = 16.dp, bottom = 8.dp))
        }
        // The desktop's card: flat fill inside a hairline border, small radius.
        Surface(
            color = OpenCodeTheme.colors.groupedCard,
            shape = RoundedCornerShape(OpenCodeRadius.card),
            border = BorderStroke(1.dp, OpenCodeTheme.colors.border),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(Modifier.animateContentSize(MotionRole.Layout.animation(reduceMotion = rememberReduceMotion())), content = rows)
        }
        if (footer != null) {
            Column(
                Modifier.padding(start = 16.dp, end = 16.dp, top = 8.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
                content = footer,
            )
        }
    }
}

@Composable
private fun IosSettingsSection(
    modifier: Modifier = Modifier,
    header: String? = null,
    description: String? = null,
    footer: (@Composable ColumnScope.() -> Unit)? = null,
    rows: @Composable ColumnScope.() -> Unit,
) {
    Column(
        modifier
            .fillMaxWidth()
            .padding(horizontal = SettingsGroupMetrics.sideInset)
            .padding(vertical = 8.dp),
    ) {
        if (header != null) {
            SettingsGroupHeader(
                header,
                Modifier.padding(start = SettingsGroupMetrics.chromeInset, end = SettingsGroupMetrics.chromeInset, bottom = 8.dp),
            )
        }
        if (description != null) {
            SettingsGroupFooter(
                description,
                Modifier.padding(start = SettingsGroupMetrics.chromeInset, end = SettingsGroupMetrics.chromeInset, bottom = 8.dp),
            )
        }
        SettingsGroupCard {
            Column(Modifier.animateContentSize(MotionRole.Layout.animation(reduceMotion = rememberReduceMotion())), content = rows)
        }
        if (footer != null) {
            Column(
                Modifier.padding(start = SettingsGroupMetrics.chromeInset, end = SettingsGroupMetrics.chromeInset, top = 8.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
                content = footer,
            )
        }
    }
}

/**
 * What parts two rows on a section card: the desktop's `settings-row` hairline inset to the card's
 * padding (at the text under an iconed row), or iOS's, inset to where the title starts.
 */
@Composable
fun SettingsDivider(inset: Boolean = false) {
    if (OpenCodeDesign.isIOS) {
        val start = if (inset) {
            SettingsGroupMetrics.rowInset + LocalSettingsRowLeadingWidth.current
        } else {
            SettingsGroupMetrics.rowInset
        }
        SettingsGroupDivider(startInset = start)
    } else {
        val start = if (inset && LocalSettingsRowIcons.current) 16.dp + SettingsIconSize + 16.dp else 16.dp
        HorizontalDivider(
            Modifier.padding(start = start, end = 16.dp),
            thickness = 0.5.dp,
            color = OpenCodeTheme.colors.rowDivider,
        )
    }
}

/** A row's frame: full-width target, 16 dp sides, at least [SettingsRowMinHeight] tall, 16 dp between its parts. */
@Composable
fun SettingsRowFrame(
    modifier: Modifier = Modifier,
    onClick: (() -> Unit)? = null,
    enabled: Boolean = true,
    role: Role? = Role.Button,
    content: @Composable RowScope.() -> Unit,
) {
    if (OpenCodeDesign.isIOS) {
        SettingsGroupRow(modifier, onClick = onClick, enabled = enabled, role = role, content = content)
    } else {
        val clickable = if (onClick != null) Modifier.clickable(enabled = enabled, role = role, onClick = onClick) else Modifier
        Row(
            modifier
                .fillMaxWidth()
                .then(clickable)
                .heightIn(min = SettingsRowMinHeight)
                .padding(horizontal = 16.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(16.dp),
            content = content,
        )
    }
}

/**
 * A row's title with an optional summary under it (Android's preference summary, or iOS's caption),
 * up to two lines.
 */
@Composable
fun SettingsRowText(title: String, summary: String?, modifier: Modifier = Modifier) {
    // Inter's tight line height sets the summary right against the title without a small gap.
    Column(modifier, verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(title, style = SettingsText.title, color = OpenCodeTheme.colors.text)
        if (summary != null) {
            Text(
                summary,
                style = SettingsText.summary,
                color = OpenCodeTheme.colors.secondaryText,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

/**
 * A symbol, the title, and a quiet value; with [onClick] it is a navigation row. Android puts the
 * value under the title and marks it with a [SettingsBadge], without a chevron; iOS shows it
 * trailing, ending in a disclosure chevron.
 */
@Composable
fun SettingsRow(
    title: String,
    symbol: String?,
    tint: SettingsTint = SettingsTint.Gray,
    value: String? = null,
    modifier: Modifier = Modifier,
    showsChevron: Boolean = true,
    badge: String? = null,
    onClick: (() -> Unit)? = null,
) {
    if (OpenCodeDesign.isIOS) {
        SettingsRowFrame(modifier, onClick = onClick) {
            if (symbol != null) SettingsIcon(symbol, tint)
            Text(
                title,
                style = SettingsText.title,
                color = OpenCodeTheme.colors.text,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            (value ?: badge)?.let { SettingsGroupValue(it) }
            if (onClick != null && showsChevron) SettingsDisclosureChevron()
        }
    } else {
        SettingsRowFrame(modifier, onClick = onClick) {
            if (symbol != null) SettingsIcon(symbol, tint)
            SettingsRowText(title, value, Modifier.weight(1f))
            if (badge != null) SettingsBadge(badge)
        }
    }
}

/** A row's status at its end: the desktop's small pill (subtle fill, hairline) or iOS's quiet value. */
@Composable
fun SettingsBadge(text: String, modifier: Modifier = Modifier) {
    if (OpenCodeDesign.isIOS) {
        SettingsGroupValue(text, modifier)
    } else {
        Text(
            text,
            style = OpenCodeTextStyles.caption1,
            color = OpenCodeTheme.colors.secondaryText,
            maxLines = 1,
            modifier = modifier
                .background(OpenCodeTheme.colors.inlineCodeFill, RoundedCornerShape(OpenCodeRadius.sm))
                .border(1.dp, OpenCodeTheme.colors.border, RoundedCornerShape(OpenCodeRadius.sm))
                .padding(horizontal = 6.dp, vertical = 2.dp),
        )
    }
}

/**
 * A choice that opens its own page (Voice › Voice, Delegator): laid out as a [SettingsMenuRow],
 * the title, then the value and the chevron at the row's end.
 */
@Composable
fun SettingsChoiceRow(title: String, value: String, modifier: Modifier = Modifier, onClick: () -> Unit) {
    SettingsRowFrame(modifier, onClick = onClick) {
        SettingsTitleAndValue(title, value)
    }
}

/** A non-interactive title/value row; on Android the value is the summary. */
@Composable
fun SettingsValueRow(title: String, value: String, modifier: Modifier = Modifier) {
    SettingsRowFrame(modifier.semantics(mergeDescendants = true) {}) {
        if (OpenCodeDesign.isIOS) {
            SettingsTitleAndValue(title, value)
        } else {
            SettingsRowText(title, value, Modifier.weight(1f))
        }
    }
}

/**
 * A `Toggle` row in a Settings list, optionally with a [SettingsIcon]. The whole row toggles. On
 * Android the switch shows a check while on; on iOS it's the green [OpenCodeSwitch].
 */
@Composable
fun SettingsToggleRow(
    title: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
    symbol: String? = null,
    tint: SettingsTint = SettingsTint.Gray,
    enabled: Boolean = true,
) {
    val stateText = if (checked) stringResource(R.string.settings_value_on) else stringResource(R.string.settings_value_off)
    SettingsRowFrame(
        modifier
            .toggleable(value = checked, enabled = enabled, role = Role.Switch, onValueChange = onCheckedChange)
            // Spelled out so the change is sent as a state description, which TalkBack speaks on the focused row.
            .semantics { stateDescription = stateText },
        onClick = null,
    ) {
        if (symbol != null) SettingsIcon(symbol, tint)
        if (OpenCodeDesign.isIOS) {
            Text(
                title,
                style = SettingsText.title,
                color = OpenCodeTheme.colors.text,
                modifier = Modifier.weight(1f),
            )
        } else {
            SettingsRowText(title, null, Modifier.weight(1f))
        }
        OpenCodeSwitch(checked = checked, onCheckedChange = null, enabled = enabled)
    }
}

/** A plain button row: accent text, or red for destructive. */
@Composable
fun SettingsButtonRow(
    title: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    symbol: SFSymbol? = null,
    destructive: Boolean = false,
    enabled: Boolean = true,
) {
    val color = when {
        !enabled -> OpenCodeTheme.colors.tertiaryText
        destructive -> OpenCodeTheme.colors.destructive
        else -> MaterialTheme.colorScheme.primary
    }
    SettingsRowFrame(modifier, onClick = onClick, enabled = enabled) {
        if (symbol != null) OpenCodeIcon(symbol, contentDescription = null, size = OpenCodeDesign.pick(22.dp, 18.dp), tint = color)
        Text(title, style = SettingsText.title, color = color, modifier = Modifier.weight(1f))
    }
}

/** One option of a [SettingsMenuRow]: its value, title and optional caption. */
data class SettingsMenuOption<T>(val value: T, val title: String, val caption: String? = null)

/**
 * A choice in a Settings list: the title, then the value at the row's end in the secondary colour.
 * Android uses the desktop select's thin chevron-down; iOS the up-and-down chevron. The whole row
 * opens the menu (a Material dropdown with checkmarks). [sections] groups options under headers
 * (Voice › Model's provider groups); a single unnamed section is a flat list.
 */
@Composable
fun <T> SettingsMenuRow(
    title: String,
    value: String,
    selection: T,
    sections: List<Pair<String?, List<SettingsMenuOption<T>>>>,
    onSelect: (T) -> Unit,
    modifier: Modifier = Modifier,
    accessibilityLabel: String = title,
) {
    var expanded by remember { mutableStateOf(false) }
    Box(modifier) {
        SettingsRowFrame(
            Modifier.semantics(mergeDescendants = true) {
                contentDescription = accessibilityLabel
                stateDescription = value
            },
            onClick = { expanded = true },
        ) {
            SettingsTitleAndValue(title, value)
        }
        TrailingDropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            sections.forEachIndexed { index, (header, options) ->
                if (index > 0) HorizontalDivider()
                if (header != null) {
                    Text(
                        header,
                        style = MaterialTheme.typography.labelMedium,
                        color = OpenCodeTheme.colors.secondaryText,
                        modifier = Modifier.padding(horizontal = 16.dp, vertical = 6.dp),
                    )
                }
                options.forEach { option ->
                    DropdownMenuItem(
                        text = {
                            Column {
                                Text(option.title)
                                if (option.caption != null) {
                                    Text(option.caption, style = MaterialTheme.typography.bodySmall, color = OpenCodeTheme.colors.secondaryText)
                                }
                            }
                        },
                        leadingIcon = {
                            Box(Modifier.width(20.dp)) {
                                if (option.value == selection) {
                                    OpenCodeIcon(SFSymbol.Checkmark, contentDescription = null, size = 18.dp, tint = OpenCodeTheme.colors.selection)
                                }
                            }
                        },
                        onClick = {
                            expanded = false
                            onSelect(option.value)
                        },
                    )
                }
            }
        }
    }
}

/**
 * A choice row's title, then its value at the end; at accessibility sizes the value goes under the
 * title.
 */
@Composable
private fun RowScope.SettingsTitleAndValue(title: String, value: String) {
    if (isAccessibilitySize()) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            SettingsRowText(title, summary = null)
            SettingsMenuValue(value)
        }
    } else if (OpenCodeDesign.isIOS) {
        // The title takes what's left; the value keeps to the end, ellipsized past its cap.
        Text(
            title,
            style = SettingsText.title,
            color = OpenCodeTheme.colors.text,
            modifier = Modifier.weight(1f),
        )
        SettingsMenuValue(value, Modifier.widthIn(max = SettingsMenuValueMaxWidth))
    } else {
        // The title takes what's left; the value keeps to the end, ellipsized past its cap.
        SettingsRowText(title, summary = null, modifier = Modifier.weight(1f))
        SettingsMenuValue(value, Modifier.widthIn(max = SettingsMenuValueMaxWidth))
    }
}

/** The widest a [SettingsMenuRow]'s value grows before it's ellipsized. */
private val SettingsMenuValueMaxWidth: Dp get() = OpenCodeDesign.pick(168.dp, 200.dp)

/** A [SettingsMenuRow]'s value and its chevron. */
@Composable
private fun SettingsMenuValue(value: String, modifier: Modifier = Modifier) {
    Row(
        modifier,
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OpenCodeDesign.pick(4.dp, 5.dp)),
    ) {
        Text(
            value,
            style = OpenCodeDesign.pick(SettingsText.summary, SettingsText.title),
            color = OpenCodeTheme.colors.secondaryText,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f, fill = false),
        )
        SettingsDropdownChevron()
    }
}

/** The chevron that ends a choice row: the desktop's muted chevron-down, or iOS's up-and-down. */
@Composable
fun SettingsDropdownChevron() {
    if (OpenCodeDesign.isIOS) {
        OpenCodeIcon(SFSymbol.ChevronUpChevronDown, contentDescription = null, size = 13.dp, tint = OpenCodeTheme.colors.tertiaryText)
    } else {
        OpenCodeIcon(SFSymbol.ChevronDown, contentDescription = null, size = 16.dp, tint = OpenCodeTheme.colors.secondaryText)
    }
}

/**
 * The menu a [SettingsMenuRow] opens, hanging from the row's trailing edge where its value sits.
 * Material's dropdown prefers its anchor's leading edge, so it's placed under the opposite layout
 * direction (which prefers the trailing one) while its options keep the row's own.
 */
@Composable
private fun TrailingDropdownMenu(expanded: Boolean, onDismissRequest: () -> Unit, content: @Composable ColumnScope.() -> Unit) {
    val direction = LocalLayoutDirection.current
    val trailing = if (direction == LayoutDirection.Ltr) LayoutDirection.Rtl else LayoutDirection.Ltr
    CompositionLocalProvider(LocalLayoutDirection provides trailing) {
        DropdownMenu(expanded = expanded, onDismissRequest = onDismissRequest) {
            val menu = this
            CompositionLocalProvider(LocalLayoutDirection provides direction) { menu.content() }
        }
    }
}

/** Flat-list overload of [SettingsMenuRow]. */
@Composable
fun <T> SettingsMenuRow(
    title: String,
    value: String,
    selection: T,
    options: List<SettingsMenuOption<T>>,
    onSelect: (T) -> Unit,
    modifier: Modifier = Modifier,
) = SettingsMenuRow(title, value, selection, listOf(null to options), onSelect, modifier)

/** Leading spacer matching a row with an icon, for rows that line up under iconed rows. */
@Composable
fun RowScope.SettingsIconSpacer() {
    if (!LocalSettingsRowIcons.current) return
    Spacer(Modifier.width(SettingsIconSize))
}

/**
 * A settings segmented choice. Android draws the desktop's segmented control
 * (`navigation/segmented-control`); iOS a rounded track on the field fill with a raised white thumb.
 * Each segment is a radio button for TalkBack and fills a 48 dp tap height.
 */
@Composable
fun <T> SettingsSegmentedControl(
    options: List<T>,
    selected: T,
    title: (T) -> String,
    onSelect: (T) -> Unit,
    modifier: Modifier = Modifier,
) {
    if (OpenCodeDesign.isIOS) {
        IosSegmentedControl(options, selected, title, onSelect, modifier)
    } else {
        AndroidSegmentedControl(options, selected, title, onSelect, modifier)
    }
}

@Composable
private fun <T> AndroidSegmentedControl(
    options: List<T>,
    selected: T,
    title: (T) -> String,
    onSelect: (T) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OpenCodeTheme.colors
    val shape = RoundedCornerShape(OpenCodeRadius.sm)
    // Desktop: track bg-layer-01, chosen segment bg-base, edges border-base / border-strong.
    val trackFill = if (colors.isDark) Color.Transparent else colors.groupedCanvas
    val indicatorFill = colors.canvas
    val indicatorEdge = when {
        colors.strongBorders -> colors.border
        colors.isDark -> Color.White.copy(alpha = 0.2f)
        else -> Color.Black.copy(alpha = 0.2f)
    }
    val reduceMotion = rememberReduceMotion()
    val position = animateFloatAsState(
        options.indexOf(selected).toFloat(),
        MotionRole.MicroOut.animation(),
        label = "segmentIndicator",
    )
    Box(modifier.fillMaxWidth().height(SegmentTapHeight), contentAlignment = Alignment.Center) {
        Box(
            Modifier
                .fillMaxWidth()
                .height(AndroidSegmentHeight)
                .background(trackFill, shape)
                .border(SegmentEdge, colors.rowDivider, shape),
        )
        if (!reduceMotion) {
            Box(
                Modifier
                    .align(Alignment.CenterStart)
                    .layout { measurable, constraints ->
                        val placeable = measurable.measure(constraints)
                        layout(placeable.width, placeable.height) {
                            placeable.placeRelative((position.value * placeable.width).roundToInt(), 0)
                        }
                    }
                    .fillMaxWidth(1f / options.size)
                    .height(AndroidSegmentHeight)
                    .background(indicatorFill, shape)
                    .border(SegmentEdge, indicatorEdge, shape),
            )
        }
        Row(Modifier.fillMaxWidth().selectableGroup()) {
            for (option in options) {
                val isSelected = option == selected
                val emphasis = animateFloatAsState(
                    if (isSelected) 1f else 0f,
                    MotionRole.MicroOut.animation(reduceMotion = reduceMotion),
                    label = "segmentEmphasis",
                )
                Box(
                    Modifier
                        .weight(1f)
                        .height(SegmentTapHeight)
                        .selectable(selected = isSelected, role = Role.RadioButton, onClick = { onSelect(option) }),
                    contentAlignment = Alignment.Center,
                ) {
                    if (reduceMotion) {
                        Box(
                            Modifier
                                .fillMaxWidth()
                                .height(AndroidSegmentHeight)
                                .graphicsLayer { alpha = emphasis.value }
                                .background(indicatorFill, shape)
                                .border(SegmentEdge, indicatorEdge, shape),
                        )
                    }
                    val labelStyle = MaterialTheme.typography.labelLarge
                    BasicText(
                        title(option),
                        style = labelStyle,
                        color = { lerp(colors.secondaryText, colors.text, emphasis.value) },
                        maxLines = 1,
                        softWrap = false,
                        overflow = TextOverflow.Ellipsis,
                        autoSize = TextAutoSize.StepBased(minFontSize = labelStyle.fontSize * 0.8f, maxFontSize = labelStyle.fontSize),
                        modifier = Modifier.padding(horizontal = 8.dp),
                    )
                }
            }
        }
    }
}

@Composable
private fun <T> IosSegmentedControl(
    options: List<T>,
    selected: T,
    title: (T) -> String,
    onSelect: (T) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OpenCodeTheme.colors
    val shape = RoundedCornerShape(SegmentRadius)
    val trackFill = colors.fieldFill
    val indicatorFill = if (colors.isDark) colors.variant.surfaceStrong.color else Color.White
    val reduceMotion = rememberReduceMotion()
    val position = animateFloatAsState(
        options.indexOf(selected).toFloat(),
        MotionRole.MicroOut.animation(),
        label = "segmentIndicator",
    )
    Box(modifier.fillMaxWidth().height(SegmentTapHeight), contentAlignment = Alignment.Center) {
        Box(
            Modifier
                .fillMaxWidth()
                .height(IosSegmentHeight)
                .background(trackFill, shape),
        )
        if (!reduceMotion) {
            Box(
                Modifier
                    .align(Alignment.CenterStart)
                    .layout { measurable, constraints ->
                        val placeable = measurable.measure(constraints)
                        layout(placeable.width, placeable.height) {
                            placeable.placeRelative((position.value * placeable.width).roundToInt(), 0)
                        }
                    }
                    .fillMaxWidth(1f / options.size)
                    .height(IosSegmentHeight)
                    .padding(SegmentInset)
                    .shadow(SegmentThumbShadow, shape, clip = false)
                    .background(indicatorFill, shape),
            )
        }
        Row(Modifier.fillMaxWidth().selectableGroup()) {
            for (option in options) {
                val isSelected = option == selected
                val emphasis = animateFloatAsState(
                    if (isSelected) 1f else 0f,
                    MotionRole.MicroOut.animation(reduceMotion = reduceMotion),
                    label = "segmentEmphasis",
                )
                Box(
                    Modifier
                        .weight(1f)
                        .height(SegmentTapHeight)
                        .selectable(selected = isSelected, role = Role.RadioButton, onClick = { onSelect(option) })
                        .openCodeTapTarget(),
                    contentAlignment = Alignment.Center,
                ) {
                    if (reduceMotion) {
                        Box(
                            Modifier
                                .fillMaxWidth()
                                .height(IosSegmentHeight)
                                .padding(SegmentInset)
                                .graphicsLayer { alpha = emphasis.value }
                                .background(indicatorFill, shape),
                        )
                    }
                    val labelStyle = OpenCodeTextStyles.subheadline.copy(
                        fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Medium,
                    )
                    BasicText(
                        title(option),
                        style = labelStyle,
                        color = { lerp(colors.secondaryText, colors.text, emphasis.value) },
                        maxLines = 1,
                        softWrap = false,
                        overflow = TextOverflow.Ellipsis,
                        autoSize = TextAutoSize.StepBased(minFontSize = labelStyle.fontSize * 0.8f, maxFontSize = labelStyle.fontSize),
                        modifier = Modifier.padding(horizontal = 8.dp),
                    )
                }
            }
        }
    }
}

private val AndroidSegmentHeight = 40.dp
private val IosSegmentHeight = 34.dp
private val SegmentTapHeight = 48.dp
private val SegmentRadius = 9.dp
private val SegmentInset = 2.dp
private val SegmentThumbShadow = 2.dp

/** The desktop control's 0.5 px edges. */
private val SegmentEdge = 0.5.dp
