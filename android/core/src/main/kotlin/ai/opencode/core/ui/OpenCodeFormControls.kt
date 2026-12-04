package ai.opencode.core.ui

import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.wrapContentSize
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.BottomSheetDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp

/**
 * A drop-in for Material's `Switch` inside a 48 dp target. Android design: the desktop's switch
 * (`forms/switch`, a 40 × 24 dp track, 18 dp thumb, outlined off track). iOS design: iOS's (51 × 31
 * dp capsule, systemGreen on, white 27 dp thumb that stretches while pressed).
 */
@Composable
fun OpenCodeSwitch(
    checked: Boolean,
    onCheckedChange: ((Boolean) -> Unit)?,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    interactionSource: MutableInteractionSource? = null,
) {
    if (OpenCodeDesign.isIOS) {
        IOSSwitch(checked, onCheckedChange, modifier, enabled, interactionSource)
    } else {
        DesktopSwitch(checked, onCheckedChange, modifier, enabled, interactionSource)
    }
}

@Composable
private fun DesktopSwitch(
    checked: Boolean,
    onCheckedChange: ((Boolean) -> Unit)?,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    interactionSource: MutableInteractionSource? = null,
) {
    val source = interactionSource ?: remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    val colors = desktopSwitchColors()

    var toggle: Modifier = Modifier
    if (onCheckedChange != null) {
        toggle = Modifier
            .minimumInteractiveComponentSize()
            .toggleable(
                value = checked,
                interactionSource = source,
                indication = null,
                enabled = enabled,
                role = Role.Switch,
                onValueChange = onCheckedChange,
            )
    }

    val thumbWidthTarget = if (pressed && enabled) DesktopSwitchMetrics.pressedThumbWidth else DesktopSwitchMetrics.thumbSize
    val thumbXTarget = if (checked) {
        DesktopSwitchMetrics.trackWidth - DesktopSwitchMetrics.thumbInset - thumbWidthTarget
    } else {
        DesktopSwitchMetrics.thumbInset
    }
    val duration = DesktopSwitchMetrics.ANIMATION_MILLIS
    val thumbWidth by animateDpAsState(thumbWidthTarget, tween(duration), label = "switchThumbWidth")
    val thumbX by animateDpAsState(thumbXTarget, tween(duration), label = "switchThumbX")
    val trackColor by animateColorAsState(
        if (checked) colors.checkedTrack else colors.uncheckedTrack,
        tween(duration),
        label = "switchTrack",
    )
    val borderColor by animateColorAsState(
        if (checked) colors.checkedTrack else colors.uncheckedBorder,
        tween(duration),
        label = "switchBorder",
    )
    val thumbColor by animateColorAsState(
        if (checked) colors.checkedThumb else colors.uncheckedThumb,
        tween(duration),
        label = "switchThumb",
    )

    val trackShape = DesktopSwitchMetrics.trackShape
    val thumbShape = DesktopSwitchMetrics.thumbShape
    var thumbEdge: Modifier = Modifier
    if (colors.thumbEdge != Color.Transparent) {
        thumbEdge = Modifier
            .shadow(DesktopSwitchMetrics.thumbElevation, thumbShape, clip = false, ambientColor = colors.thumbShadow, spotColor = colors.thumbShadow)
            .border(DesktopSwitchMetrics.thumbEdgeWidth, colors.thumbEdge, thumbShape)
    }
    Box(
        modifier
            .then(toggle)
            .wrapContentSize(Alignment.Center)
            .requiredSize(DesktopSwitchMetrics.trackWidth, DesktopSwitchMetrics.trackHeight)
            .alpha(if (enabled) 1f else DesktopSwitchMetrics.DISABLED_ALPHA)
            .background(trackColor, trackShape)
            .border(DesktopSwitchMetrics.borderWidth, borderColor, trackShape),
        contentAlignment = Alignment.CenterStart,
    ) {
        Box(
            Modifier
                .offset { IntOffset(thumbX.roundToPx(), 0) }
                .size(thumbWidth, DesktopSwitchMetrics.thumbSize)
                .then(thumbEdge)
                .background(thumbColor, thumbShape),
        )
    }
}

@Composable
private fun IOSSwitch(
    checked: Boolean,
    onCheckedChange: ((Boolean) -> Unit)?,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    interactionSource: MutableInteractionSource? = null,
) {
    val source = interactionSource ?: remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    val colors = iosSwitchColors()

    var toggle: Modifier = Modifier
    if (onCheckedChange != null) {
        toggle = Modifier
            .minimumInteractiveComponentSize()
            .toggleable(
                value = checked,
                interactionSource = source,
                indication = null,
                enabled = enabled,
                role = Role.Switch,
                onValueChange = onCheckedChange,
            )
    }

    val thumbWidthTarget = if (pressed && enabled) IOSSwitchMetrics.pressedThumbWidth else IOSSwitchMetrics.thumbSize
    val thumbXTarget = if (checked) {
        IOSSwitchMetrics.trackWidth - IOSSwitchMetrics.thumbInset - thumbWidthTarget
    } else {
        IOSSwitchMetrics.thumbInset
    }
    val duration = IOSSwitchMetrics.ANIMATION_MILLIS
    val thumbWidth by animateDpAsState(thumbWidthTarget, tween(duration), label = "switchThumbWidth")
    val thumbX by animateDpAsState(thumbXTarget, tween(duration), label = "switchThumbX")
    val trackColor by animateColorAsState(
        if (checked) colors.checkedTrack else colors.uncheckedTrack,
        tween(duration),
        label = "switchTrack",
    )
    val thumbColor by animateColorAsState(
        if (checked) colors.checkedThumb else colors.uncheckedThumb,
        tween(duration),
        label = "switchThumb",
    )

    val trackShape = IOSSwitchMetrics.trackShape
    val thumbShape = IOSSwitchMetrics.thumbShape
    var thumbEdge: Modifier = Modifier
    if (colors.thumbEdge != Color.Transparent) {
        thumbEdge = Modifier
            .shadow(IOSSwitchMetrics.thumbElevation, thumbShape, clip = false, ambientColor = colors.thumbShadow, spotColor = colors.thumbShadow)
            .border(IOSSwitchMetrics.thumbEdgeWidth, colors.thumbEdge, thumbShape)
    }
    Box(
        modifier
            .then(toggle)
            .wrapContentSize(Alignment.Center)
            .requiredSize(IOSSwitchMetrics.trackWidth, IOSSwitchMetrics.trackHeight)
            .alpha(if (enabled) 1f else IOSSwitchMetrics.DISABLED_ALPHA)
            .background(trackColor, trackShape),
        contentAlignment = Alignment.CenterStart,
    ) {
        Box(
            Modifier
                .offset { IntOffset(thumbX.roundToPx(), 0) }
                .size(thumbWidth, IOSSwitchMetrics.thumbSize)
                .then(thumbEdge)
                .background(thumbColor, thumbShape),
        )
    }
}

/** [OpenCodeSwitch]'s resolved colours for the current theme and appearance. */
private class SwitchColors(
    val checkedTrack: Color,
    val checkedThumb: Color,
    val uncheckedTrack: Color,
    val uncheckedBorder: Color,
    val uncheckedThumb: Color,
    /** A faint edge and shadow that lift a light thumb off a light track; transparent in dark. */
    val thumbEdge: Color,
    val thumbShadow: Color,
)

@Composable
private fun desktopSwitchColors(): SwitchColors {
    val colors = OpenCodeTheme.colors
    val scheme = MaterialTheme.colorScheme
    // Off reads through its outline: the row colour mixed most of the way to the muted text
    // colour is 3:1 or more on the row in every theme (full strength under high contrast).
    val outlineStrength = if (colors.strongBorders) 1f else DesktopSwitchMetrics.OUTLINE_STRENGTH
    val outline = if (colors.theme == AppTheme.System) {
        scheme.outline
    } else {
        lerp(colors.groupedCard, colors.tertiaryText, outlineStrength)
    }
    val lightThumb = if (colors.isDark) colors.secondaryText else scheme.surfaceContainerLowest
    val edge = if (colors.isDark) Color.Transparent else Color.Black.copy(alpha = 0.10f)
    return SwitchColors(
        checkedTrack = colors.selection,
        checkedThumb = colors.onSelection,
        uncheckedTrack = scheme.surfaceContainerHighest,
        uncheckedBorder = outline,
        uncheckedThumb = lightThumb,
        thumbEdge = edge,
        thumbShadow = Color.Black.copy(alpha = 0.35f),
    )
}

@Composable
private fun iosSwitchColors(): SwitchColors {
    val colors = OpenCodeTheme.colors
    // iOS: systemGreen on (or a curated theme's own accent), systemFill-grey off, white thumb.
    val on = if (colors.theme == AppTheme.System || colors.theme == AppTheme.OpenCode) colors.switchOn else colors.selection
    val off = when {
        colors.strongBorders -> colors.tertiaryText
        colors.isDark -> Color(0xFF39393D)
        else -> Color(0xFFE9E9EA)
    }
    return SwitchColors(
        checkedTrack = on,
        checkedThumb = Color.White,
        uncheckedTrack = off,
        uncheckedBorder = off,
        uncheckedThumb = Color.White,
        thumbEdge = Color.Black.copy(alpha = 0.04f),
        thumbShadow = Color.Black.copy(alpha = 0.35f),
    )
}

/**
 * A sheet's drag handle: the desktop's 40 × 4 dp resize handle (Android) or iOS's 36 × 5 dp grabber, over Material's
 * `DragHandle`, which keeps its label and actions.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun OpenCodeSheetHandle(modifier: Modifier = Modifier) {
    BottomSheetDefaults.DragHandle(
        modifier = modifier,
        width = OpenCodeSheetHandleDefaults.width,
        height = OpenCodeSheetHandleDefaults.height,
        shape = OpenCodeShape.capsule,
        color = OpenCodeSheetHandleDefaults.color,
    )
}

/** The handle pill's size and colour, for sheets that draw their own grabber band. */
object OpenCodeSheetHandleDefaults {
    val width: Dp get() = OpenCodeDesign.pick(40.dp, 36.dp)
    val height: Dp get() = OpenCodeDesign.pick(4.dp, 5.dp)

    val color: Color
        @Composable @ReadOnlyComposable get() = OpenCodeTheme.colors.tertiaryText
}

/** [OpenCodeSwitch]'s geometry: the desktop switch's proportions at touch size. */
private object DesktopSwitchMetrics {
    val trackWidth: Dp = 40.dp
    val trackHeight: Dp = 24.dp
    val borderWidth: Dp = 1.dp
    val thumbInset: Dp = 3.dp
    val thumbSize: Dp = 18.dp
    val pressedThumbWidth: Dp = 21.dp
    val thumbElevation: Dp = 1.dp
    val thumbEdgeWidth: Dp = 0.5.dp
    val trackShape = RoundedCornerShape(7.dp)
    val thumbShape = RoundedCornerShape(OpenCodeRadius.xs)
    const val ANIMATION_MILLIS = 150
    const val DISABLED_ALPHA = 0.5f
    const val OUTLINE_STRENGTH = 0.85f
}

/** [OpenCodeSwitch]'s geometry: iOS's UISwitch (51 × 31, 27 thumb, 2 inset). */
private object IOSSwitchMetrics {
    val trackWidth: Dp = 51.dp
    val trackHeight: Dp = 31.dp
    val borderWidth: Dp = 0.dp
    val thumbInset: Dp = 2.dp
    val thumbSize: Dp = 27.dp
    val pressedThumbWidth: Dp = 33.dp
    val thumbElevation: Dp = 2.dp
    val thumbEdgeWidth: Dp = 0.5.dp
    val trackShape = RoundedCornerShape(percent = 50)
    val thumbShape = RoundedCornerShape(percent = 50)
    const val ANIMATION_MILLIS = 200
    const val DISABLED_ALPHA = 0.5f
}
