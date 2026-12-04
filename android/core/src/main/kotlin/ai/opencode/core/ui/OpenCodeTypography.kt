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
     * Inter, the closest open face to SF Pro, at SF's weights: Normal 400, Medium 510,
     * SemiBold 590, Bold 700.
     */
    @OptIn(ExperimentalTextApi::class)
    val system: FontFamily = FontFamily(
        listOf(
            FontWeight.Light to 300,
            FontWeight.Normal to 400,
            FontWeight.Medium to 510,
            FontWeight.SemiBold to 590,
            FontWeight.Bold to 700,
            FontWeight.ExtraBold to 800,
        ).map { (weight, axis) ->
            Font(
                R.font.inter,
                weight = weight,
                variationSettings = FontVariation.Settings(FontVariation.weight(axis)),
            )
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

/** iOS's Dynamic Type styles at their default (Large) sizes, with SF's tracking. All in sp. */
object OpenCodeTextStyles {
    private fun style(size: Int, lineHeight: Int, weight: FontWeight = FontWeight.Normal, tracking: Double = 0.0) = TextStyle(
        fontFamily = OpenCodeFonts.system,
        fontWeight = weight,
        fontSize = size.sp,
        lineHeight = lineHeight.sp,
        letterSpacing = if (tracking == 0.0) TextUnit.Unspecified else tracking.sp,
    )

    // Inter sets a little wider than SF, so tracking leans slightly tighter than Apple's table.

    /** `.largeTitle`: 34/41 bold. */
    val largeTitle = style(34, 41, FontWeight.Bold, 0.2)
    /** `.title` (title1): 28/34. */
    val title1 = style(28, 34, FontWeight.Normal, 0.2)
    /** `.title2`: 22/28. */
    val title2 = style(22, 28, FontWeight.Normal, -0.3)
    /** `.title3`: 20/25. */
    val title3 = style(20, 25, FontWeight.Normal, -0.45)
    /** `.headline`: 17/22 semibold. */
    val headline = style(17, 22, FontWeight.SemiBold, -0.45)
    /** `.body`: 17/22. */
    val body = style(17, 22, FontWeight.Normal, -0.45)
    /** `.callout`: 16/21. */
    val callout = style(16, 21, FontWeight.Normal, -0.35)
    /** `.subheadline`: 15/20. */
    val subheadline = style(15, 20, FontWeight.Normal, -0.25)
    /** `.footnote`: 13/18. */
    val footnote = style(13, 18, FontWeight.Normal, -0.1)
    /** `.caption` (caption1): 12/16. */
    val caption1 = style(12, 16)
    /** `.caption2`: 11/13. */
    val caption2 = style(11, 13, FontWeight.Normal, 0.06)
}

/** Material 3 type roles mapped onto the text styles. */
val OpenCodeTypography: Typography = with(OpenCodeTextStyles) {
    Typography(
        displayLarge = largeTitle,
        displayMedium = largeTitle,
        displaySmall = title1,
        headlineLarge = title1,
        headlineMedium = title2,
        headlineSmall = title3,
        titleLarge = title3,
        titleMedium = headline,
        titleSmall = subheadline.copy(fontWeight = FontWeight.SemiBold),
        bodyLarge = body,
        bodyMedium = subheadline,
        bodySmall = footnote,
        labelLarge = body.copy(fontWeight = FontWeight.SemiBold),
        labelMedium = caption1.copy(fontWeight = FontWeight.Medium),
        labelSmall = caption2.copy(fontWeight = FontWeight.Medium),
    )
}
