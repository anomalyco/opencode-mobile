package ai.opencode.feature.drawer.list

import ai.opencode.core.R as CoreR
import ai.opencode.core.store.StoreOf
import ai.opencode.core.store.observe
import ai.opencode.core.strings.localized
import ai.opencode.core.ui.AlertTextFields
import ai.opencode.core.ui.OpenCodeAlertDialog
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodeMinTapTarget
import ai.opencode.core.ui.OpenCodeSurfaces
import ai.opencode.core.ui.OpenCodeTextField
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.feature.composer.OpenCodeBottomSheet
import ai.opencode.feature.drawer.HomeFeature
import ai.opencode.feature.drawer.R
import ai.opencode.feature.drawer.SidebarAction
import ai.opencode.feature.drawer.SidebarHideChoice
import ai.opencode.feature.drawer.SidebarHideTarget
import ai.opencode.feature.drawer.SidebarPrompt
import ai.opencode.feature.drawer.SidebarSection
import ai.opencode.feature.drawer.sidebarSectionID
import ai.opencode.feature.drawer.style.DrawerMetrics
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.clickable
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

@Composable
internal fun HomeSidebarOverlays(store: StoreOf<HomeFeature.State, HomeFeature.Action>) {
    val current by store.observe { it.sidebar.prompt }
    val send = { action: SidebarAction -> store.send(HomeFeature.Action.Sidebar(action)) }
    val dismiss = { send(SidebarAction.DismissPrompt) }
    when (val prompt = current) {
        null -> Unit
        is SidebarPrompt.Hide -> SidebarHideSheet(prompt.target, onPick = { send(SidebarAction.Hide(prompt.target, it)) }, onDismiss = dismiss)
        is SidebarPrompt.PickSection -> {
            val sections by store.observe { it.sidebar.sections }
            val assigned by store.observe { state -> prompt.sessionIDs.map { state.sidebarSectionID(it) }.toSet() }
            SidebarSectionPickerSheet(
                sections = sections,
                assigned = assigned,
                onAssign = { send(SidebarAction.AssignToSection(prompt.sessionIDs, it)) },
                onNewSection = { send(SidebarAction.ShowPrompt(SidebarPrompt.CreateSection(prompt.sessionIDs))) },
                onDismiss = dismiss,
            )
        }
        is SidebarPrompt.CreateSection -> key(prompt) {
            SidebarSectionPromptDialog(
                title = stringResource(R.string.drawer_sidebar_new_section),
                confirm = stringResource(R.string.drawer_sidebar_create),
                initial = "",
                onSubmit = { send(SidebarAction.CreateSection(it, prompt.sessionIDs)) },
                onDismiss = dismiss,
            )
        }
        is SidebarPrompt.RenameSection -> key(prompt) {
            SidebarSectionPromptDialog(
                title = stringResource(R.string.drawer_sidebar_rename_section),
                confirm = stringResource(CoreR.string.common_rename),
                initial = prompt.name,
                onSubmit = { send(SidebarAction.RenameSection(prompt.sectionID, it)) },
                onDismiss = dismiss,
            )
        }
    }
}

internal fun hideAllItems(serverID: String, sectionID: String, ids: List<String>, send: (SidebarAction) -> Unit): List<DrawerRowMenuItem> =
    if (ids.isEmpty()) emptyList() else listOf(
        DrawerRowMenuItem(localized(R.string.drawer_sidebar_hide_all), SFSymbol.EyeSlash) {
            send(SidebarAction.ShowPrompt(SidebarPrompt.Hide(SidebarHideTarget.Section(serverID, sectionID, ids))))
        },
    )

internal fun userSectionItems(section: DrawerUserSection, send: (SidebarAction) -> Unit): List<DrawerRowMenuItem> = listOf(
    DrawerRowMenuItem(localized(R.string.drawer_sidebar_rename_section), SFSymbol.Pencil) {
        send(SidebarAction.ShowPrompt(SidebarPrompt.RenameSection(section.id, section.name)))
    },
    DrawerRowMenuItem(localized(R.string.drawer_sidebar_remove_section), SFSymbol.Trash, destructive = true) {
        send(SidebarAction.DeleteSection(section.id))
    },
)

/** A header's label: a tap folds it unless [foldState] is null, a hold or TalkBack's actions offer [items]. */
@Composable
internal fun DrawerHeaderLabel(
    title: String,
    foldState: String?,
    onToggle: () -> Unit,
    items: List<DrawerRowMenuItem>,
    modifier: Modifier,
    clip: Modifier,
    padding: Modifier,
    content: @Composable () -> Unit,
) {
    var open by remember { mutableStateOf(false) }
    Box(modifier) {
        Box(
            Modifier
                .fillMaxWidth()
                .then(clip)
                .then(
                    if (foldState == null) Modifier
                    else Modifier.combinedClickable(role = Role.Button, onLongClick = if (items.isEmpty()) null else ({ open = true }), onClick = onToggle),
                )
                .clearAndSetSemantics {
                    contentDescription = title
                    heading()
                    if (foldState != null) {
                        stateDescription = foldState
                        role = Role.Button
                        onClick { onToggle(); true }
                        if (items.isNotEmpty()) customActions = items.map { item -> CustomAccessibilityAction(item.title) { item.action(); true } }
                    }
                }
                .then(padding),
            contentAlignment = Alignment.CenterStart,
        ) { content() }
        if (open && items.isNotEmpty()) {
            DropdownMenu(
                expanded = true,
                onDismissRequest = { open = false },
                shape = OpenCodeSurfaces.popoverShape,
                containerColor = OpenCodeSurfaces.color,
                tonalElevation = 0.dp,
                shadowElevation = OpenCodeSurfaces.popoverShadow,
                border = OpenCodeSurfaces.border,
            ) {
                for (item in items) {
                    val tint = if (item.destructive) OpenCodeTheme.colors.destructive else OpenCodeTheme.colors.text
                    DropdownMenuItem(
                        text = { Text(item.title, color = tint) },
                        leadingIcon = { OpenCodeIcon(item.symbol, contentDescription = null, tint = tint) },
                        onClick = {
                            open = false
                            item.action()
                        },
                    )
                }
            }
        }
    }
}

@Composable
internal fun ArchivedSearchRow(sessionID: String, onUnarchive: () -> Unit, row: @Composable (Modifier) -> Unit) {
    Row(Modifier.fillMaxWidth().padding(end = DrawerMetrics.rowEdge), verticalAlignment = Alignment.CenterVertically) {
        row(Modifier.weight(1f))
        TextButton(
            onClick = onUnarchive,
            modifier = Modifier.heightIn(min = OpenCodeMinTapTarget).testTag("drawer-unarchive-$sessionID"),
        ) {
            Text(
                stringResource(R.string.drawer_unarchive),
                style = OpenCodeTextStyles.footnote.copy(fontWeight = FontWeight.SemiBold),
                color = OpenCodeTheme.colors.signal,
                maxLines = 1,
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SidebarSheet(title: String, tag: String, onDismiss: () -> Unit, content: @Composable () -> Unit) {
    val colors = OpenCodeTheme.colors
    OpenCodeBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(
            Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(start = 16.dp, end = 16.dp, bottom = 20.dp)
                .testTag(tag),
        ) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(
                    text = title,
                    style = OpenCodeTextStyles.headline.copy(fontWeight = FontWeight.SemiBold),
                    color = colors.text,
                    modifier = Modifier.weight(1f),
                )
                TextButton(onClick = onDismiss, modifier = Modifier.heightIn(min = OpenCodeMinTapTarget)) {
                    Text(
                        text = stringResource(CoreR.string.common_cancel),
                        style = OpenCodeTextStyles.subheadline.copy(fontWeight = FontWeight.SemiBold),
                        color = colors.secondaryText,
                    )
                }
            }
            content()
        }
    }
}

@Composable
internal fun SidebarSheetRow(title: String, symbol: SFSymbol, selected: Boolean? = null, onClick: () -> Unit) {
    val colors = OpenCodeTheme.colors
    Row(
        Modifier
            .fillMaxWidth()
            .heightIn(min = OpenCodeMinTapTarget)
            .then(
                if (selected == null) Modifier.clickable(role = Role.Button, onClick = onClick)
                else Modifier.selectable(selected = selected, role = Role.RadioButton, onClick = onClick),
            ),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        OpenCodeIcon(symbol, contentDescription = null, size = 18.dp, tint = colors.secondaryText)
        Text(title, style = OpenCodeTextStyles.subheadline, color = colors.text, maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
        if (selected == true) OpenCodeIcon(SFSymbol.Checkmark, contentDescription = null, size = 18.dp, tint = colors.text)
    }
}

@Composable
private fun SidebarHideSheet(target: SidebarHideTarget, onPick: (SidebarHideChoice) -> Unit, onDismiss: () -> Unit) {
    val title = when {
        target is SidebarHideTarget.Section -> R.string.drawer_sidebar_hide_all
        target.sessionIDs.size == 1 -> R.string.drawer_sidebar_hide_session
        else -> R.string.drawer_whats_new_hide
    }
    SidebarSheet(stringResource(title), "drawer-hide-sheet", onDismiss) {
        for (choice in SidebarHideChoice.entries) {
            if (choice == SidebarHideChoice.UntilReply) HorizontalDivider(color = OpenCodeTheme.colors.rowDivider)
            SidebarSheetRow(choice.title, choice.symbol) { onPick(choice) }
        }
    }
}

@Composable
private fun SidebarSectionPickerSheet(
    sections: List<SidebarSection>,
    assigned: Set<String?>,
    onAssign: (String?) -> Unit,
    onNewSection: () -> Unit,
    onDismiss: () -> Unit,
) {
    SidebarSheet(stringResource(R.string.drawer_sidebar_move_to_section), "drawer-section-picker-sheet", onDismiss) {
        for (section in sections) {
            SidebarSheetRow(section.name, SFSymbol.Folder, selected = assigned.singleOrNull() == section.id) { onAssign(section.id) }
        }
        HorizontalDivider(color = OpenCodeTheme.colors.rowDivider)
        if (assigned.any { it != null }) {
            SidebarSheetRow(stringResource(R.string.drawer_sidebar_remove_from_section), SFSymbol.Xmark) { onAssign(null) }
        }
        SidebarSheetRow(stringResource(R.string.drawer_sidebar_new_section_ellipsis), SFSymbol.FolderBadgePlus, onClick = onNewSection)
    }
}

@Composable
private fun SidebarSectionPromptDialog(title: String, confirm: String, initial: String, onSubmit: (String) -> Unit, onDismiss: () -> Unit) {
    var draft by remember { mutableStateOf(initial) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { focus.requestFocus() }
    val valid = draft.isNotBlank()
    OpenCodeAlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = {
            OpenCodeTextField(
                value = draft,
                onValueChange = { draft = it },
                placeholder = stringResource(R.string.drawer_sidebar_section_name_placeholder),
                trailingIcon = AlertTextFields.clearButton(draft) { draft = "" },
                singleLine = true,
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { if (valid) onSubmit(draft) }),
                modifier = Modifier.fillMaxWidth().focusRequester(focus),
            )
        },
        confirmButton = {
            TextButton(onClick = { onSubmit(draft) }, enabled = valid, modifier = Modifier.heightIn(min = OpenCodeMinTapTarget)) { Text(confirm) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss, modifier = Modifier.heightIn(min = OpenCodeMinTapTarget)) { Text(stringResource(CoreR.string.common_cancel)) }
        },
        modifier = Modifier.testTag("drawer-section-prompt"),
    )
}
