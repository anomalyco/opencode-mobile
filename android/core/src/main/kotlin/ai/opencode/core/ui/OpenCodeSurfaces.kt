package ai.opencode.core.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ProvideTextStyle
import androidx.compose.material3.SwitchColors
import androidx.compose.material3.SwitchDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties

/**
 * iOS's floating surfaces, standing in for Liquid Glass without a backdrop blur: a near-opaque
 * frosted fill, a faint light rim instead of a grey hairline, and a soft wide shadow.
 */
object OpenCodeSurfaces {
    /** Dialogs and alerts (iOS 26 alerts). */
    val dialogShape: Shape = RoundedCornerShape(OpenCodeRadius.sheet)

    /** Popovers, menus and floating panels (iOS menus). */
    val popoverShape: Shape = RoundedCornerShape(OpenCodeRadius.panel)

    /** The rim every floating surface wears. */
    val hairline: Dp = 0.75.dp

    /** A soft shadow under surfaces that float over content (glass controls, the composer). */
    val raisedShadow: Dp = 10.dp

    /** Popovers and menus. */
    val popoverShadow: Dp = 18.dp

    /** The floating (glass) fill: frosted white in light, raised grey in dark. */
    val color: Color
        @Composable @ReadOnlyComposable get() = OpenCodeTheme.colors.floating

    /** Neutral and secondary buttons' fill: iOS's glass, read as a light grey capsule. */
    val neutralFill: Color
        @Composable @ReadOnlyComposable get() = OpenCodeTheme.colors.glassFill

    /** Copy-command and terminal boxes, clearly set off from the canvas. */
    val commandFill: Color
        @Composable @ReadOnlyComposable get() = OpenCodeTheme.colors.let { if (it.isDark) it.userBubble else it.variant.surfaceStrong.color }

    /** The floating surface's rim. */
    val border: BorderStroke
        @Composable @ReadOnlyComposable get() = BorderStroke(hairline, OpenCodeTheme.colors.glassRim)

    /** iOS `tertiarySystemFill`: text fields, search fields and quiet wells. */
    val fieldFill: Color
        @Composable @ReadOnlyComposable get() = OpenCodeTheme.colors.fieldFill
}

/**
 * The floating fill: white in light (iOS glass over a light page), a raised grey in dark
 * (iOS `secondarySystemBackground` glass). Curated themes keep their raised step in dark.
 */
val OpenCodeColors.floating: Color
    get() = when {
        // Opaque: a translucent fill would show the surface's own shadow through it.
        !isDark -> Color.White
        theme == AppTheme.System -> Color(0xFF2C2C2E)
        else -> variant.darkFloatingFill().color
    }

/** Glass control fill (secondary buttons, icon circles, pills). */
val OpenCodeColors.glassFill: Color
    get() = when {
        !isDark -> Color(0xFFF2F2F7)
        theme == AppTheme.System -> Color(0xFF2C2C2E)
        else -> variant.darkFloatingFill().color
    }

/** Glass's rim: a light edge, never a grey outline. Strong under high contrast. */
val OpenCodeColors.glassRim: Color
    get() = when {
        strongBorders -> border
        isDark -> Color.White.copy(alpha = 0.10f)
        else -> Color.Black.copy(alpha = 0.05f)
    }

/** iOS `tertiarySystemFill`. */
val OpenCodeColors.fieldFill: Color
    get() = if (isDark) Color(0x3D767680) else Color(0x1F767680)

/** iOS `systemGreen`: a switch's on track. */
val OpenCodeColors.switchOn: Color
    get() = if (isDark) Color(0xFF30D158) else Color(0xFF34C759)

/**
 * Dark floating fill: the code band lifted about a third of the way to the user bubble, so floating
 * panels read as raised.
 */
internal fun ThemeVariant.darkFloatingFill(): ThemeRGBA =
    codeBand.composited(canvas).mixedInOklab(userBubble.composited(canvas), 0.35)

/** A glass rim in [shape]: a faint edge that separates a floating surface from what's under it. */
@Composable
fun Modifier.openCodeHairline(shape: Shape): Modifier =
    border(OpenCodeSurfaces.hairline, OpenCodeTheme.colors.glassRim, shape)

/**
 * iOS glass for a floating control or panel: soft shadow, frosted fill and a light rim in [shape].
 * [tint] fills it instead (prominent glass).
 */
@Composable
fun Modifier.openCodeGlass(shape: Shape, tint: Color? = null, elevation: Dp = OpenCodeSurfaces.raisedShadow): Modifier {
    val colors = OpenCodeTheme.colors
    val shadowColor = Color.Black.copy(alpha = if (colors.isDark) 0.5f else 0.12f)
    return this
        .shadow(elevation, shape, clip = false, ambientColor = shadowColor, spotColor = shadowColor)
        .background(tint ?: colors.floating, shape)
        .then(if (tint == null) Modifier.border(OpenCodeSurfaces.hairline, colors.glassRim, shape) else Modifier)
}

/**
 * Material's [AlertDialog] as an iOS alert: floating fill, glass rim, 34 dp corners.
 * Semantics, buttons and dismissal are Material's.
 */
@Composable
fun OpenCodeAlertDialog(
    onDismissRequest: () -> Unit,
    confirmButton: @Composable () -> Unit,
    modifier: Modifier = Modifier,
    dismissButton: (@Composable () -> Unit)? = null,
    icon: (@Composable () -> Unit)? = null,
    title: (@Composable () -> Unit)? = null,
    text: (@Composable () -> Unit)? = null,
    properties: DialogProperties = DialogProperties(),
) {
    val shape = OpenCodeSurfaces.dialogShape
    AlertDialog(
        onDismissRequest = onDismissRequest,
        confirmButton = confirmButton,
        modifier = modifier.openCodeHairline(shape),
        dismissButton = dismissButton,
        icon = icon,
        title = title?.let { content -> { ProvideTextStyle(OpenCodeTextStyles.headline) { content() } } },
        text = text?.let { content -> { ProvideTextStyle(OpenCodeTextStyles.subheadline) { content() } } },
        containerColor = if (OpenCodeTheme.colors.isDark) OpenCodeSurfaces.color else OpenCodeTheme.colors.canvas,
        shape = shape,
        tonalElevation = 0.dp,
        properties = properties,
    )
}

/**
 * Switch colours for the curated themes: off border and thumb in [OpenCodeColors.tertiaryText] for
 * 3:1 against every surface (WCAG 1.4.11).
 */
object OpenCodeSwitchDefaults {
    @Composable
    fun colors(): SwitchColors {
        val colors = OpenCodeTheme.colors
        if (colors.theme == AppTheme.System) return SwitchDefaults.colors()
        return SwitchDefaults.colors(
            uncheckedThumbColor = colors.tertiaryText,
            uncheckedBorderColor = colors.tertiaryText,
            uncheckedIconColor = MaterialTheme.colorScheme.surfaceContainerHighest,
        )
    }
}
