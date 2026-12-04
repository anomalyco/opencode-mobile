package ai.opencode.core.ui

import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Shapes
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlin.math.max
import kotlin.math.min

/**
 * Corner radii from the iOS app (SwiftUI continuous corners): capsules for controls, 10 for list
 * highlights, 14 for fields and cards, 18 for bubbles, 20–28 for panels, sheets and the composer.
 */
object OpenCodeRadius {
    /** Tiny marks: inline code, checkbox insets. */
    val xs: Dp = 6.dp
    /** Small fills and thumbnails, settings icon tiles (iOS 7). */
    val sm: Dp = 8.dp
    /** Row highlights and tertiary-fill boxes (iOS drawer row 10). */
    val fill: Dp = 10.dp
    /** Inline controls that aren't capsules: segmented tracks, trays (iOS 12). */
    val control: Dp = 12.dp
    /** Cards, fields and code cards (iOS 14). */
    val card: Dp = 14.dp
    /** Attachment chips, clipped media, settings tiles (iOS 14). */
    val tile: Dp = 14.dp
    /** The user's bubble (iOS 18). */
    val bubble: Dp = 18.dp
    /** Large panels: sheet cards, What's New cards (iOS 20). */
    val panel: Dp = 20.dp
    /** Inset grouped lists and connection cards (iOS 26 grouped sections, 26). */
    val group: Dp = 26.dp
    /** The composer and floating bars (iOS 28). */
    val composer: Dp = 28.dp
    /** Sheets, alerts and the scanner frame (iOS 26 sheets, 34). */
    val sheet: Dp = 34.dp
}

/** [capsule] and [circle] stay true. Controls are capsules, as iOS's glass buttons. */
object OpenCodeShape {
    val capsule = RoundedCornerShape(percent = 50)

    /** Buttons, pills and chips: a capsule, as iOS's `.glass`/`.glassProminent` buttons. */
    val control = RoundedCornerShape(percent = 50)
    val circle = CircleShape
    val card = RoundedCornerShape(OpenCodeRadius.card)
    val panel = RoundedCornerShape(OpenCodeRadius.panel)
    val group = RoundedCornerShape(OpenCodeRadius.group)
    val bubble = RoundedCornerShape(OpenCodeRadius.bubble)
    val composer = RoundedCornerShape(OpenCodeRadius.composer)
    val sheet = RoundedCornerShape(OpenCodeRadius.sheet)
    val fill = RoundedCornerShape(OpenCodeRadius.fill)

    /** Text fields (iOS 14 on `tertiarySystemFill`). */
    val field = RoundedCornerShape(OpenCodeRadius.card)

    /** Top-only rounding for bottom sheets. */
    val sheetTop = RoundedCornerShape(topStart = OpenCodeRadius.sheet, topEnd = OpenCodeRadius.sheet)
}

/**
 * Material shape scale from the iOS radii: extraSmall 10, small 12, medium 14, large 20,
 * extraLarge 34 (sheets, dialogs).
 */
val OpenCodeShapes = Shapes(
    extraSmall = RoundedCornerShape(OpenCodeRadius.fill),
    small = RoundedCornerShape(OpenCodeRadius.control),
    medium = RoundedCornerShape(OpenCodeRadius.card),
    large = RoundedCornerShape(OpenCodeRadius.panel),
    extraLarge = RoundedCornerShape(OpenCodeRadius.sheet),
)

/**
 * Port of `GlassGeometry`: a rounded rectangle's radius is at most half its height. Clamp
 * hand-computed animated shapes with this.
 */
object OpenCodeShapeGeometry {
    fun radius(radius: Float, height: Float): Float = min(max(0f, radius), max(0f, height) / 2)
}

/** Spacing values, in dp. Prefer these to literals so layouts stay on the same grid. */
object OpenCodeSpacing {
    val s1: Dp = 1.dp
    val s2: Dp = 2.dp
    val s4: Dp = 4.dp
    val s6: Dp = 6.dp
    val s8: Dp = 8.dp
    val s10: Dp = 10.dp
    val s12: Dp = 12.dp
    val s14: Dp = 14.dp
    val s16: Dp = 16.dp
    val s18: Dp = 18.dp
    val s20: Dp = 20.dp
    val s24: Dp = 24.dp
    val s32: Dp = 32.dp

    /** Screen and list-row horizontal inset. */
    val screenHorizontal: Dp = s16

    /** Default stack spacing between related items. */
    val stack: Dp = s8

    /** Between groups/sections. */
    val group: Dp = s12
}
