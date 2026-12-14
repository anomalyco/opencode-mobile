package ai.opencode.feature.session

import ai.opencode.core.ui.OpenCodeTheme
import android.widget.FrameLayout
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView

@Composable
internal fun rememberTerminalDisplay(): TerminalDisplay {
    val display = remember { TerminalDisplay() }
    DisposableEffect(display) {
        onDispose { display.release() }
    }
    return display
}

@Composable
internal fun TerminalSurface(
    display: TerminalDisplay,
    modifier: Modifier,
    inputEnabled: Boolean,
    onTap: () -> Unit,
    onInput: (String) -> Unit,
    onNeedsReplay: () -> Unit,
) {
    val colors = OpenCodeTheme.colors
    val density = LocalDensity.current
    // A CSS pixel in the page is one dp.
    val fontPx = with(density) { 12.sp.toDp().value }
    val theme = remember(colors) { terminalTheme(colors) }
    val background = colors.canvas.toArgb()
    SideEffect {
        display.configure(fontPx, theme, background)
        display.onInput = onInput
        display.onNeedsReplay = onNeedsReplay
        display.onTap = onTap
        display.enableInput(inputEnabled)
    }
    AndroidView(
        factory = { context ->
            val frame = FrameLayout(context)
            display.attach(frame)
            frame
        },
        modifier = modifier,
        onRelease = { frame -> display.detach(frame) },
    )
}
