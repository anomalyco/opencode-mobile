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
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp

/**
 * iOS's switch: a 51 × 31 dp capsule track (systemGreen on, grey off) and a white 27 dp thumb that
 * stretches while pressed, inside a 48 dp target. A drop-in for Material's `Switch`.
 */
@Composable
fun OpenCodeSwitch(
    checked: Boolean,
    onCheckedChange: ((Boolean) -> Unit)?,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    interactionSource: MutableInteractionSource? = null,
) {
    val source = interactionSource ?: remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    val colors = switchColors()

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

    val thumbWidthTarget = if (pressed && enabled) SwitchMetrics.pressedThumbWidth else SwitchMetrics.thumbSize
    val thumbXTarget = if (checked) {
        SwitchMetrics.trackWidth - SwitchMetrics.thumbInset - thumbWidthTarget
    } else {
        SwitchMetrics.thumbInset
    }
    val duration = SwitchMetrics.ANIMATION_MILLIS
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

    val trackShape = SwitchMetrics.trackShape
    val thumbShape = SwitchMetrics.thumbShape
    var thumbEdge: Modifier = Modifier
    if (colors.thumbEdge != Color.Transparent) {
        thumbEdge = Modifier
            .shadow(SwitchMetrics.thumbElevation, thumbShape, clip = false, ambientColor = colors.thumbShadow, spotColor = colors.thumbShadow)
            .border(SwitchMetrics.thumbEdgeWidth, colors.thumbEdge, thumbShape)
    }
    Box(
        modifier
            .then(toggle)
            .wrapContentSize(Alignment.Center)
            .requiredSize(SwitchMetrics.trackWidth, SwitchMetrics.trackHeight)
            .alpha(if (enabled) 1f else SwitchMetrics.DISABLED_ALPHA)
            .background(trackColor, trackShape),
        contentAlignment = Alignment.CenterStart,
    ) {
        Box(
            Modifier
                .offset { IntOffset(thumbX.roundToPx(), 0) }
                .size(thumbWidth, SwitchMetrics.thumbSize)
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
private fun switchColors(): SwitchColors {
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
 * A sheet's drag handle as iOS's grabber: a 36 × 5 dp pill over Material's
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
    val width: Dp = 36.dp
    val height: Dp = 5.dp

    val color: Color
        @Composable @ReadOnlyComposable get() = OpenCodeTheme.colors.tertiaryText
}

/** [OpenCodeSwitch]'s geometry: iOS's UISwitch (51 × 31, 27 thumb, 2 inset). */
private object SwitchMetrics {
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
