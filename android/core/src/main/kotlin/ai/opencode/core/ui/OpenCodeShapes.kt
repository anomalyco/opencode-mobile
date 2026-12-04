package ai.opencode.core.ui

import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Shapes
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlin.math.max
import kotlin.math.min

/**
 * Corner radii. Android design: the OpenCode desktop's (`--radius-sm` 4 … `-xl` 10, sheets 16). iOS
 * design: the iOS app's continuous corners (capsule controls, 14 fields and cards, 18 bubbles, 26
 * groups, 28 composer, 34 sheets).
 */
object OpenCodeRadius {
    /** Tiny marks: inline code, checkbox insets. */
    val xs: Dp get() = OpenCodeDesign.pick(4.dp, 6.dp)
    /** Small fills and thumbnails, settings icon tiles. */
    val sm: Dp get() = OpenCodeDesign.pick(6.dp, 8.dp)
    /** Tertiary-fill fields and rows, row highlights. */
    val fill: Dp get() = OpenCodeDesign.pick(8.dp, 10.dp)
    /** Inline controls and trays. */
    val control: Dp get() = OpenCodeDesign.pick(8.dp, 12.dp)
    /** Cards and glass cards, fields. */
    val card: Dp get() = OpenCodeDesign.pick(10.dp, 14.dp)
    /** Attachment chips, clipped media, settings tiles. */
    val tile: Dp get() = OpenCodeDesign.pick(10.dp, 14.dp)
    /** The user's bubble. */
    val bubble: Dp get() = OpenCodeDesign.pick(10.dp, 18.dp)
    /** Large panels: connect, server details, What's New cards, sheet cards. */
    val panel: Dp get() = OpenCodeDesign.pick(12.dp, 20.dp)
    /** Grouped lists and connection cards. */
    val group: Dp get() = OpenCodeDesign.pick(10.dp, 26.dp)
    /** The composer and floating bars. */
    val composer: Dp get() = OpenCodeDesign.pick(12.dp, 28.dp)
    /** Sheets, alerts, scanner frame, model list, voice panel. */
    val sheet: Dp get() = OpenCodeDesign.pick(16.dp, 34.dp)
}

/** [capsule] and [circle] stay true. In the iOS design controls are capsules, as iOS's glass buttons. */
object OpenCodeShape {
    val capsule = RoundedCornerShape(percent = 50)
    val circle = CircleShape

    /** Buttons, pills and fields: 8 dp (Android design) or a capsule (iOS design). */
    val control: Shape get() = OpenCodeDesign.pick(androidControl, capsule)
    val card: Shape get() = RoundedCornerShape(OpenCodeRadius.card)
    val panel: Shape get() = RoundedCornerShape(OpenCodeRadius.panel)
    val group: Shape get() = RoundedCornerShape(OpenCodeRadius.group)
    val bubble: Shape get() = RoundedCornerShape(OpenCodeRadius.bubble)
    val composer: Shape get() = RoundedCornerShape(OpenCodeRadius.composer)
    val sheet: Shape get() = RoundedCornerShape(OpenCodeRadius.sheet)
    val fill: Shape get() = RoundedCornerShape(OpenCodeRadius.fill)

    /** Text fields: 8 dp (Android design) or 14 dp (iOS design). */
    val field: Shape get() = OpenCodeDesign.pick(androidControl, RoundedCornerShape(14.dp))

    /** Top-only rounding for bottom sheets. */
    val sheetTop: Shape get() = RoundedCornerShape(topStart = OpenCodeRadius.sheet, topEnd = OpenCodeRadius.sheet)

    private val androidControl = RoundedCornerShape(8.dp)
}

/** Material's shape scale from the radii. */
val OpenCodeShapes: Shapes get() = OpenCodeDesign.pick(AndroidShapes, IOSShapes)

/** Android design: extraSmall 6, small 6, medium 8, large 10, extraLarge 16 (the desktop's). */
private val AndroidShapes = Shapes(
    extraSmall = RoundedCornerShape(6.dp),
    small = RoundedCornerShape(6.dp),
    medium = RoundedCornerShape(8.dp),
    large = RoundedCornerShape(10.dp),
    extraLarge = RoundedCornerShape(16.dp),
)

/** iOS design: extraSmall 10, small 12, medium 14, large 20, extraLarge 34 (sheets, dialogs). */
private val IOSShapes = Shapes(
    extraSmall = RoundedCornerShape(10.dp),
    small = RoundedCornerShape(12.dp),
    medium = RoundedCornerShape(14.dp),
    large = RoundedCornerShape(20.dp),
    extraLarge = RoundedCornerShape(34.dp),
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
