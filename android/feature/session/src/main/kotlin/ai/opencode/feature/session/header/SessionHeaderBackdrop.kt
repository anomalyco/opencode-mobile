package ai.opencode.feature.session.header

import ai.opencode.core.ui.OpenCodeTheme
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlin.math.max

/**
 * The soft edge behind the session header, as resolved for this phone. Place it at the top of the
 * session screen, under the header controls and over the transcript, drawing up through the status
 * bar.
 *
 * iOS's header has no bar: a wash of the canvas that is solid over the controls and eases out below
 * them, shown as content scrolls under it. That is [appBlur]'s band here; [backdrop] draws a
 * curated wash (Reduce Transparency's solid band, or a tuned one) over the same stops when the
 * style carries it. There is never a hairline under it.
 *
 * It takes no touches and is hidden from TalkBack. Scroll is read in the draw phase, so it never
 * recomposes the screen.
 *
 * @param backdrop the wash to draw, or null (`Resolved.backdrop`).
 * @param appBlur the edge band, or null (`Resolved.appBlur`).
 * @param header the header row's height below [safeTop] (dp; `Resolved.header`).
 * @param safeTop the screen's top inset (status bar) above the header; 0 in an inset card.
 * @param scrolledUnderHeader how far content has scrolled under the header (dp), read per frame.
 */
@Composable
fun SessionHeaderBackdrop(
    backdrop: SessionHeaderStyle.Appearance?,
    appBlur: SessionHeaderStyle.Resolved.AppBlur?,
    header: Float,
    safeTop: Dp,
    scrolledUnderHeader: () -> Float,
    modifier: Modifier = Modifier,
) {
    if (backdrop == null && appBlur == null) return
    val canvas = OpenCodeTheme.colors.canvas
    /** iOS's `SessionHeaderStyle.Appearance` for the app blur: the canvas, solid over the header. */
    val edge = remember(appBlur, header) {
        appBlur?.takeIf { it.radius > 0 }?.let {
            // No backdrop blur here, so the wash stays solid behind the controls and fades just below them.
            SessionHeaderStyle.Appearance(
                opacity = 1.0,
                fadeStart = max(it.fadeStart, header - 6f),
                fadeEnd = max(it.fadeEnd, header + 28f),
                fadeIn = it.fadeIn,
            )
        }
    }
    val top = safeTop.value
    val barHeight = top + max(header, 0f)
    val fadeEnd = max(edge?.fadeEnd ?: 0f, backdrop?.fadeEnd ?: 0f)
    val height = max(barHeight, top + fadeEnd)
    val revealed = {
        // iOS: the band appears as content scrolls under it, so a transcript at rest isn't washed.
        (edge ?: backdrop)?.revealed(scrolledUnderHeader())?.toFloat() ?: 0f
    }
    Spacer(
        modifier
            .fillMaxWidth()
            .height(height.dp)
            .clearAndSetSemantics {}
            .drawBehind {
                val alpha = revealed()
                if (alpha <= 0f) return@drawBehind
                if (edge != null) drawBand(edge.stops(top, canvas, 1.0), top + edge.fadeEnd, alpha)
                if (backdrop != null) {
                    if (backdrop.blur != null) drawBand(backdrop.stops(top, canvas, 1.0), top + backdrop.fadeEnd, alpha)
                    if (backdrop.opacity > 0) drawBand(backdrop.stops(top, canvas, backdrop.opacity), top + backdrop.fadeEnd, alpha)
                }
            },
    )
}

/** A vertical gradient band from the top to [heightDp], at [alpha]. */
private fun DrawScope.drawBand(stops: List<Pair<Float, Color>>, heightDp: Float, alpha: Float) {
    if (stops.size < 2 || heightDp <= 0) return
    val height = heightDp.dp.toPx()
    drawRect(
        brush = Brush.verticalGradient(*stops.toTypedArray(), startY = 0f, endY = height),
        size = Size(size.width, height),
        alpha = alpha,
    )
}
