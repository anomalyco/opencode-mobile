package ai.opencode.feature.composer

import ai.opencode.core.ui.OpenCodeDesign
import ai.opencode.core.ui.OpenCodeSurfaces
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.glassRim
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.material3.DropdownMenu
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp

/**
 * A menu hanging off a composer control. Android design: Material's own menu surface. iOS design: a
 * 20 dp glass rounded rect (no grey outline) instead of Material's small surface. The popup's
 * placement, motion, dismissal and semantics stay Material's in both.
 */
@Composable
internal fun ComposerMenuPopup(
    expanded: Boolean,
    onDismissRequest: () -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable ColumnScope.() -> Unit,
) {
    if (!OpenCodeDesign.isIOS) {
        DropdownMenu(
            expanded = expanded,
            onDismissRequest = onDismissRequest,
            modifier = modifier,
            content = content,
        )
        return
    }
    DropdownMenu(
        expanded = expanded,
        onDismissRequest = onDismissRequest,
        modifier = modifier,
        shape = OpenCodeSurfaces.popoverShape,
        containerColor = OpenCodeSurfaces.color,
        tonalElevation = 0.dp,
        shadowElevation = OpenCodeSurfaces.popoverShadow,
        border = BorderStroke(OpenCodeSurfaces.hairline, OpenCodeTheme.colors.glassRim),
        content = content,
    )
}
