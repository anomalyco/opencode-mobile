package ai.opencode.feature.session

import ai.opencode.core.R as CoreR
import ai.opencode.core.ui.OpenCodeAlertDialog
import ai.opencode.core.ui.OpenCodeFonts
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodeIconButton
import ai.opencode.core.ui.OpenCodeIconButtonStyle
import ai.opencode.core.ui.OpenCodeShape
import ai.opencode.core.ui.OpenCodeSurfaces
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.floating
import ai.opencode.feature.composer.OpenCodeBottomSheet
import ai.opencode.server.SessionTerminal
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TerminalPicker(
    terminals: List<SessionTerminal>,
    selectedID: String?,
    onChoose: (SessionTerminal) -> Unit,
    onNew: () -> Unit,
    onEnd: (SessionTerminal) -> Unit,
    onDismiss: () -> Unit,
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val scope = rememberCoroutineScope()
    var ending by remember { mutableStateOf<SessionTerminal?>(null) }

    fun closeThen(action: () -> Unit) {
        scope.launch {
            sheetState.hide()
            if (!sheetState.isVisible) action()
        }
    }

    OpenCodeBottomSheet(onDismissRequest = onDismiss, sheetState = sheetState) {
        Column(Modifier.fillMaxWidth().padding(bottom = 8.dp)) {
            Row(
                Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(start = 20.dp, end = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    stringResource(R.string.session_terminal_list),
                    style = OpenCodeTextStyles.headline,
                    color = OpenCodeTheme.colors.text,
                    modifier = Modifier.weight(1f).semantics { heading() },
                )
                OpenCodeIconButton(
                    SFSymbol.Xmark,
                    contentDescription = stringResource(CoreR.string.common_close),
                    onClick = { closeThen(onDismiss) },
                    style = OpenCodeIconButtonStyle.Standard,
                )
            }
            Column(
                Modifier.fillMaxWidth().weight(1f, fill = false).verticalScroll(rememberScrollState()).padding(horizontal = 8.dp),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                for (terminal in terminals) {
                    TerminalRow(
                        terminal = terminal,
                        selected = terminal.id == selectedID,
                        onChoose = { closeThen { onChoose(terminal) } },
                        onEnd = { ending = terminal },
                    )
                }
            }
            HorizontalDivider(
                Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
                thickness = OpenCodeSurfaces.hairline,
                color = OpenCodeTheme.colors.rowDivider,
            )
            Row(
                Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 8.dp)
                    .clickable(role = Role.Button) { closeThen(onNew) }
                    .heightIn(min = 48.dp)
                    .padding(horizontal = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                OpenCodeIcon(SFSymbol.Plus, contentDescription = null, size = 20.dp, tint = OpenCodeTheme.colors.text)
                Text(stringResource(R.string.session_terminal_new), style = OpenCodeTextStyles.subheadline, color = OpenCodeTheme.colors.text)
            }
        }

        val confirming = ending
        if (confirming != null) {
            OpenCodeAlertDialog(
                onDismissRequest = { ending = null },
                title = { Text(stringResource(R.string.session_terminal_confirm, confirming.title)) },
                text = { Text(stringResource(R.string.session_terminal_warning)) },
                confirmButton = {
                    TextButton(
                        onClick = {
                            ending = null
                            closeThen { onEnd(confirming) }
                        },
                        shape = OpenCodeShape.control,
                    ) {
                        Text(stringResource(R.string.session_terminal_end), color = OpenCodeTheme.colors.destructive)
                    }
                },
                dismissButton = {
                    TextButton(onClick = { ending = null }, shape = OpenCodeShape.control) {
                        Text(stringResource(CoreR.string.common_cancel))
                    }
                },
            )
        }
    }
}

@Composable
private fun TerminalRow(
    terminal: SessionTerminal,
    selected: Boolean,
    onChoose: () -> Unit,
    onEnd: () -> Unit,
) {
    val colors = OpenCodeTheme.colors
    Row(
        Modifier
            .fillMaxWidth()
            .background(if (selected) OpenCodeSurfaces.neutralFill else Color.Transparent, OpenCodeShape.control)
            .heightIn(min = 56.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Row(
            Modifier
                .weight(1f)
                .selectable(selected = selected, role = Role.Button, onClick = onChoose)
                .heightIn(min = 56.dp)
                .padding(start = 12.dp, end = 4.dp, top = 8.dp, bottom = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            OpenCodeIcon(SFSymbol.Terminal, contentDescription = null, size = 20.dp, tint = colors.secondaryText)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    terminal.title,
                    style = OpenCodeTextStyles.subheadline.copy(fontWeight = FontWeight.Medium),
                    color = colors.text,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    val detail = OpenCodeTextStyles.caption1.copy(fontFamily = OpenCodeFonts.monospace)
                    val process = terminal.process
                    if (!process.isNullOrBlank()) {
                        Text(process, style = detail, color = colors.secondaryText, maxLines = 1)
                        Text("·", style = detail, color = colors.tertiaryText, maxLines = 1)
                    }
                    Text(
                        terminal.cwd,
                        style = detail,
                        color = colors.secondaryText,
                        maxLines = 1,
                        overflow = TextOverflow.StartEllipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                }
            }
            if (selected) {
                OpenCodeIcon(SFSymbol.Checkmark, contentDescription = null, size = 18.dp, tint = colors.text)
            }
        }
        OpenCodeIconButton(
            SFSymbol.Trash,
            contentDescription = stringResource(R.string.session_terminal_end),
            onClick = onEnd,
            style = OpenCodeIconButtonStyle.Standard,
            iconSize = 18.dp,
        )
    }
}

@Composable
internal fun TerminalKeys(
    ctrl: Boolean,
    keyboardVisible: Boolean,
    onCtrl: () -> Unit,
    onKey: (TerminalKey) -> Unit,
    onKeyboard: () -> Unit,
) {
    val colors = OpenCodeTheme.colors
    Column(Modifier.fillMaxWidth().background(colors.floating)) {
        HorizontalDivider(thickness = OpenCodeSurfaces.hairline, color = colors.border)
        Row(
            Modifier.fillMaxWidth().height(48.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Row(
                Modifier.weight(1f).horizontalScroll(rememberScrollState()),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceEvenly,
            ) {
                TextKey(stringResource(R.string.session_terminal_esc)) { onKey(TerminalKey.Escape) }
                CtrlKey(ctrl, onCtrl)
                TextKey(stringResource(R.string.session_terminal_tab)) { onKey(TerminalKey.Tab) }
                ArrowKey(CoreR.drawable.ms_arrow_back, R.string.session_terminal_left) { onKey(TerminalKey.Left) }
                ArrowKey(SFSymbol.ArrowDown.drawable, R.string.session_terminal_down) { onKey(TerminalKey.Down) }
                ArrowKey(SFSymbol.ArrowUp.drawable, R.string.session_terminal_up) { onKey(TerminalKey.Up) }
                ArrowKey(SFSymbol.ArrowRight.drawable, R.string.session_terminal_right) { onKey(TerminalKey.Right) }
            }
            OpenCodeIconButton(
                if (keyboardVisible) SFSymbol.KeyboardChevronCompactDown else SFSymbol.Keyboard,
                contentDescription = stringResource(
                    if (keyboardVisible) R.string.session_terminal_hide_keyboard else R.string.session_terminal_keyboard,
                ),
                onClick = onKeyboard,
                style = OpenCodeIconButtonStyle.Standard,
                iconSize = 20.dp,
            )
        }
    }
}

private val keyModifier = Modifier.widthIn(min = 48.dp).height(48.dp)

@Composable
private fun TextKey(label: String, onClick: () -> Unit) {
    Box(
        keyModifier.clickable(role = Role.Button, onClick = onClick).padding(horizontal = 10.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(label, style = OpenCodeTextStyles.footnote.copy(fontWeight = FontWeight.Medium), color = OpenCodeTheme.colors.text, maxLines = 1)
    }
}

@Composable
private fun CtrlKey(on: Boolean, onCtrl: () -> Unit) {
    val colors = OpenCodeTheme.colors
    val face = if (on) {
        Modifier.background(OpenCodeSurfaces.neutralFill, OpenCodeShape.control).border(OpenCodeSurfaces.hairline, colors.border, OpenCodeShape.control)
    } else {
        Modifier
    }
    Box(
        keyModifier
            .then(face)
            .toggleable(value = on, role = Role.Switch, onValueChange = { onCtrl() })
            .padding(horizontal = 10.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            stringResource(R.string.session_terminal_ctrl),
            style = OpenCodeTextStyles.footnote.copy(fontWeight = if (on) FontWeight.SemiBold else FontWeight.Medium),
            color = if (on) colors.strongText else colors.text,
            maxLines = 1,
        )
    }
}

@Composable
private fun ArrowKey(drawable: Int, label: Int, onClick: () -> Unit) {
    Box(
        keyModifier.clickable(role = Role.Button, onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        Icon(painterResource(drawable), contentDescription = stringResource(label), modifier = Modifier.size(18.dp), tint = OpenCodeTheme.colors.text)
    }
}
