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
 * Floating surfaces. Android design: the OpenCode desktop's flat fill a step off the canvas, a 1 dp
 * hairline and a small shadow. iOS design: Liquid Glass without a backdrop blur, an opaque glass
 * fill, a faint rim instead of a grey line and a soft wide shadow.
 */
object OpenCodeSurfaces {
    /** Dialogs and alerts. */
    val dialogShape: Shape get() = RoundedCornerShape(OpenCodeDesign.pick(12.dp, OpenCodeRadius.sheet))

    /** Popovers, menus and floating panels. */
    val popoverShape: Shape get() = RoundedCornerShape(OpenCodeDesign.pick(10.dp, OpenCodeRadius.panel))

    /** The hairline (or rim) every floating surface wears. */
    val hairline: Dp get() = OpenCodeDesign.pick(1.dp, 0.75.dp)

    /** A shadow under surfaces that float over content. */
    val raisedShadow: Dp get() = OpenCodeDesign.pick(1.5.dp, 10.dp)

    /** Popovers and menus. */
    val popoverShadow: Dp get() = OpenCodeDesign.pick(4.dp, 18.dp)

    /** The floating fill. */
    val color: Color
        @Composable @ReadOnlyComposable get() = OpenCodeTheme.colors.floating

    /** Neutral and secondary buttons' fill: `surfaceContainerHighest` (Android) or glass (iOS). */
    val neutralFill: Color
        @Composable @ReadOnlyComposable get() =
            if (OpenCodeDesign.isIOS) OpenCodeTheme.colors.glassFill else MaterialTheme.colorScheme.surfaceContainerHighest

    /** Copy-command and terminal boxes, clearly set off from the canvas. */
    val commandFill: Color
        @Composable @ReadOnlyComposable get() = OpenCodeTheme.colors.let { if (it.isDark) it.userBubble else it.variant.surfaceStrong.color }

    /** The floating surface's hairline (Android) or rim (iOS). */
    val border: BorderStroke
        @Composable @ReadOnlyComposable get() = BorderStroke(hairline, OpenCodeTheme.colors.glassRim)

    /** iOS `tertiarySystemFill`: text fields, search fields and quiet wells. */
    val fieldFill: Color
        @Composable @ReadOnlyComposable get() = OpenCodeTheme.colors.fieldFill
}

/**
 * The floating fill. Android design: the canvas in light (desktop popovers are white), a raised step
 * in dark. iOS design: opaque white in light, a raised grey in dark (a translucent fill would show
 * the surface's own shadow through it).
 */
val OpenCodeColors.floating: Color
    get() = when {
        OpenCodeDesign.isIOS && !isDark -> Color.White
        OpenCodeDesign.isIOS && theme == AppTheme.System -> Color(0xFF2C2C2E)
        !isDark -> canvas
        theme == AppTheme.System -> codeBand.copy(alpha = 1f)
        else -> variant.darkFloatingFill().color
    }

/** Glass control fill (iOS secondary buttons, icon circles, pills). */
val OpenCodeColors.glassFill: Color
    get() = when {
        !isDark -> Color(0xFFF2F2F7)
        theme == AppTheme.System -> Color(0xFF2C2C2E)
        else -> variant.darkFloatingFill().color
    }

/** The edge of a floating surface: the hairline [border] (Android), or glass's faint rim (iOS). */
val OpenCodeColors.glassRim: Color
    get() = when {
        !OpenCodeDesign.isIOS || strongBorders -> border
        isDark -> Color.White.copy(alpha = 0.10f)
        else -> Color.Black.copy(alpha = 0.05f)
    }

/** iOS `tertiarySystemFill`. */
val OpenCodeColors.fieldFill: Color
    get() = if (isDark) Color(0x3D767680) else Color(0x1F767680)

/** iOS `systemGreen`: a switch's on track in the iOS design. */
val OpenCodeColors.switchOn: Color
    get() = if (isDark) Color(0xFF30D158) else Color(0xFF34C759)

/**
 * Dark floating fill: the code band lifted about a third of the way to the user bubble, so floating
 * panels read as raised.
 */
internal fun ThemeVariant.darkFloatingFill(): ThemeRGBA =
    codeBand.composited(canvas).mixedInOklab(userBubble.composited(canvas), 0.35)

/** A hairline (Android) or glass rim (iOS) in [shape]. */
@Composable
fun Modifier.openCodeHairline(shape: Shape): Modifier =
    border(OpenCodeSurfaces.hairline, OpenCodeTheme.colors.glassRim, shape)

/**
 * A floating control or panel in [shape]: a shadow, the floating fill and its edge. [tint] fills it
 * instead (prominent). iOS design: glass's soft shadow and rim; Android design: the desktop's small
 * shadow and hairline.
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
 * Material's [AlertDialog] on the floating fill with its edge: the desktop's dialog (12 dp, Android
 * design) or an iOS alert (34 dp, iOS design).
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
        containerColor = if (!OpenCodeDesign.isIOS || OpenCodeTheme.colors.isDark) OpenCodeSurfaces.color else OpenCodeTheme.colors.canvas,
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
