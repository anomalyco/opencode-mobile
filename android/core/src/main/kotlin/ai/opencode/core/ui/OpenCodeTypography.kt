package ai.opencode.core.ui

import ai.opencode.core.R
import androidx.compose.material3.Typography
import androidx.compose.ui.text.ExperimentalTextApi
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontVariation
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.sp

/**
 * Inter (variable) for UI text, standing in for SF Pro, and OpenMono for code. Both OFL-1.1; the APK
 * carries the licence texts (`assets/licenses/`).
 */
object OpenCodeFonts {
    /**
     * Inter for UI text. Android design: the desktop's weights (Normal 440, Medium 530, SemiBold
     * 600, Bold 670). iOS design: SF's (400, 510, 590, 700), standing in for SF Pro.
     */
    val system: FontFamily get() = OpenCodeDesign.pick(FontFamilies.desktop, FontFamilies.ios)

    @OptIn(ExperimentalTextApi::class)
    internal fun inter(vararg axes: Int): FontFamily = FontFamily(
        listOf(FontWeight.Light, FontWeight.Normal, FontWeight.Medium, FontWeight.SemiBold, FontWeight.Bold, FontWeight.ExtraBold)
            .zip(axes.toList())
            .map { (weight, axis) ->
                Font(R.font.inter, weight = weight, variationSettings = FontVariation.Settings(FontVariation.weight(axis)))
            },
    )

    /**
     * OpenMono for code, tool output and paths (desktop `--font-family-mono`). It has two weights:
     * Regular also serves Medium and Bold also serves SemiBold, so no weight is synthesized.
     * Italic is the system's slant of these upright faces.
     */
    val monospace: FontFamily = FontFamily(
        Font(R.font.openmono_regular, FontWeight.Normal),
        Font(R.font.openmono_regular, FontWeight.Medium),
        Font(R.font.openmono_bold, FontWeight.SemiBold),
        Font(R.font.openmono_bold, FontWeight.Bold),
    )
}

/**
 * The text styles under Dynamic Type names. Android design: the desktop scale stretched for a phone
 * (body 15, titles medium with tight tracking). iOS design: iOS's default sizes (body 17, headline
 * 17 semibold, largeTitle 34 bold) with SF's tracking. All in sp, so font scaling works.
 */
object OpenCodeTextStyles {
    val largeTitle: TextStyle get() = OpenCodeDesign.pick(Desktop.largeTitle, IOS.largeTitle)
    val title1: TextStyle get() = OpenCodeDesign.pick(Desktop.title1, IOS.title1)
    val title2: TextStyle get() = OpenCodeDesign.pick(Desktop.title2, IOS.title2)
    val title3: TextStyle get() = OpenCodeDesign.pick(Desktop.title3, IOS.title3)
    val headline: TextStyle get() = OpenCodeDesign.pick(Desktop.headline, IOS.headline)
    val body: TextStyle get() = OpenCodeDesign.pick(Desktop.body, IOS.body)
    val callout: TextStyle get() = OpenCodeDesign.pick(Desktop.callout, IOS.callout)
    val subheadline: TextStyle get() = OpenCodeDesign.pick(Desktop.subheadline, IOS.subheadline)
    val footnote: TextStyle get() = OpenCodeDesign.pick(Desktop.footnote, IOS.footnote)
    val caption1: TextStyle get() = OpenCodeDesign.pick(Desktop.caption1, IOS.caption1)
    val caption2: TextStyle get() = OpenCodeDesign.pick(Desktop.caption2, IOS.caption2)

    private fun style(family: FontFamily, size: Int, lineHeight: Int, weight: FontWeight = FontWeight.Normal, tracking: Double = 0.0) = TextStyle(
        fontFamily = family,
        fontWeight = weight,
        fontSize = size.sp,
        lineHeight = lineHeight.sp,
        letterSpacing = if (tracking == 0.0) TextUnit.Unspecified else tracking.sp,
    )

    private object Desktop {
        private val family = FontFamilies.desktop
        val largeTitle = style(family, 28, 34, FontWeight.Medium, -0.4)
        val title1 = style(family, 24, 30, FontWeight.Medium, -0.32)
        val title2 = style(family, 20, 26, FontWeight.Medium, -0.32)
        val title3 = style(family, 18, 24, FontWeight.Medium, -0.16)
        val headline = style(family, 16, 22, FontWeight.Medium, -0.16)
        val body = style(family, 15, 23)
        val callout = style(family, 15, 21)
        val subheadline = style(family, 14, 20)
        val footnote = style(family, 13, 18)
        val caption1 = style(family, 12, 16)
        val caption2 = style(family, 11, 13)
    }

    // Inter sets a little wider than SF, so tracking leans slightly tighter than Apple's table.
    private object IOS {
        private val family = FontFamilies.ios
        val largeTitle = style(family, 34, 41, FontWeight.Bold, 0.2)
        val title1 = style(family, 28, 34, FontWeight.Normal, 0.2)
        val title2 = style(family, 22, 28, FontWeight.Normal, -0.3)
        val title3 = style(family, 20, 25, FontWeight.Normal, -0.45)
        val headline = style(family, 17, 22, FontWeight.SemiBold, -0.45)
        val body = style(family, 17, 22, FontWeight.Normal, -0.45)
        val callout = style(family, 16, 21, FontWeight.Normal, -0.35)
        val subheadline = style(family, 15, 20, FontWeight.Normal, -0.25)
        val footnote = style(family, 13, 18, FontWeight.Normal, -0.1)
        val caption1 = style(family, 12, 16)
        val caption2 = style(family, 11, 13, FontWeight.Normal, 0.06)
    }
}

/** Material 3 type roles mapped onto the text styles. */
val OpenCodeTypography: Typography get() = with(OpenCodeTextStyles) {
    Typography(
        displayLarge = largeTitle,
        displayMedium = largeTitle,
        displaySmall = title1,
        headlineLarge = title1,
        headlineMedium = title2,
        headlineSmall = title3,
        titleLarge = title3,
        titleMedium = headline,
        titleSmall = subheadline.copy(fontWeight = OpenCodeDesign.pick(FontWeight.Medium, FontWeight.SemiBold)),
        bodyLarge = body,
        bodyMedium = subheadline,
        bodySmall = footnote,
        labelLarge = OpenCodeDesign.pick(subheadline.copy(fontWeight = FontWeight.Medium), body.copy(fontWeight = FontWeight.SemiBold)),
        labelMedium = caption1.copy(fontWeight = FontWeight.Medium),
        labelSmall = caption2.copy(fontWeight = FontWeight.Medium),
    )
}

/** Inter at each design's weights. */
private object FontFamilies {
    val desktop = OpenCodeFonts.inter(340, 440, 530, 600, 670, 760)
    val ios = OpenCodeFonts.inter(300, 400, 510, 590, 700, 800)
}
