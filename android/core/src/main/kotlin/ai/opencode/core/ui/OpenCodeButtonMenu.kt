package ai.opencode.core.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.DropdownMenuPopup
import androidx.compose.material3.DropdownMenuPopupPositionProvider
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.roundToIntRect
import androidx.compose.ui.window.PopupProperties

/**
 * A Material menu that opens just above the button it's placed in (call it inside a box the
 * button's size), lined up with the button's leading edge. Its popup doesn't take focus, so the
 * keyboard stays up. [initialScroll] gets the height its rows scroll in, in px, and answers where
 * they start scrolled.
 *
 * [above] (window px) hangs it over that rect instead, [gap] above its top and lined up with its
 * leading edge: the composer's + menu sits above the whole composer, as iOS's. [shape], [padding]
 * and [width] style the panel (null [width]: as wide as its widest row).
 */
@Composable
fun OpenCodeButtonMenu(
    expanded: Boolean,
    onDismissRequest: () -> Unit,
    modifier: Modifier = Modifier,
    initialScroll: (viewportPx: Int) -> Int = { 0 },
    above: (() -> Rect?)? = null,
    gap: Dp = OpenCodeSpacing.s6,
    shape: Shape = OpenCodeSurfaces.popoverShape,
    padding: PaddingValues = PaddingValues(vertical = 8.dp),
    width: Dp? = null,
    content: @Composable ColumnScope.() -> Unit,
) {
    var button by remember { mutableStateOf(Rect.Zero) }
    val anchor = above?.invoke()?.takeIf { !it.isEmpty && !it.top.isNaN() } ?: button
    val density = LocalDensity.current
    val top = WindowInsets.statusBars.getTop(density)
    val room = (with(density) { (anchor.top - top).toDp() } - gap * 2).coerceAtLeast(OpenCodeMinTapTarget)
    val vertical = padding.calculateTopPadding() + padding.calculateBottomPadding()
    val viewport = with(density) { (room - vertical).roundToPx() }
    val gapPx = with(density) { gap.roundToPx() }
    // Room around the panel inside the popup, so its shadow isn't cut at the popup window's edge.
    val shadowRoom = with(density) { ShadowRoom.roundToPx() }
    val position = remember(gapPx, top, anchor, shadowRoom) { ButtonMenuPosition(anchor.roundToIntRect(), gapPx, top, shadowRoom) }
    Box(Modifier.fillMaxSize().onGloballyPositioned { button = it.boundsInWindow() }) {
        DropdownMenuPopup(
            expanded = expanded,
            onDismissRequest = onDismissRequest,
            popupPositionProvider = position,
            properties = PopupProperties(focusable = false),
        ) {
            Box(Modifier.padding(ShadowRoom)) {
                Surface(
                    shape = shape,
                    color = OpenCodeSurfaces.color,
                    tonalElevation = 0.dp,
                    shadowElevation = OpenCodeSurfaces.popoverShadow,
                    border = OpenCodeSurfaces.border,
                ) {
                    Column(
                        modifier
                            .heightIn(max = room)
                            .then(if (width != null) Modifier.width(width) else Modifier.width(IntrinsicSize.Max))
                            .verticalScroll(rememberScrollState(initialScroll(viewport)))
                            .padding(padding),
                        content = content,
                    )
                }
            }
        }
    }
}

private val ShadowRoom = 24.dp

/** Puts the menu's bottom a small gap above the button, and keeps its top clear of the status bar. */
private class ButtonMenuPosition(
    private val anchor: IntRect,
    private val gap: Int,
    private val top: Int,
    private val room: Int,
) : DropdownMenuPopupPositionProvider {
    override var transformOrigin = TransformOrigin(0f, 1f)
        private set

    override fun calculatePosition(
        anchorBounds: IntRect,
        windowSize: IntSize,
        layoutDirection: LayoutDirection,
        popupContentSize: IntSize,
    ): IntOffset {
        // The popup is the panel plus [room] on every side.
        var x = anchor.left - room
        transformOrigin = TransformOrigin(0f, 1f)
        if (layoutDirection == LayoutDirection.Rtl) {
            x = anchor.right - popupContentSize.width + room
            transformOrigin = TransformOrigin(1f, 1f)
        }
        x = x.coerceIn(-room, maxOf(-room, windowSize.width - popupContentSize.width + room))
        val y = maxOf(top + gap - room, anchor.top - gap - popupContentSize.height + room)
        return IntOffset(x, y)
    }
}
