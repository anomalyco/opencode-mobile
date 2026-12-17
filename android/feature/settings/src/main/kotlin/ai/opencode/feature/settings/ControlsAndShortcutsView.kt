package ai.opencode.feature.settings

import ai.opencode.core.store.observe
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.SFSymbol
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource

/**
 * Settings › Controls & Shortcuts: the app's Quick Settings tiles and home screen widgets, each
 * with a button that asks Android to add it, then its launcher shortcuts and share target.
 */
@Composable
fun ControlsAndShortcutsView(store: SettingsStore) {
    val notificationPermission by store.observe { it.notifications.permission }
    val tilesHeader = stringResource(R.string.settings_controls_quick_settings_header)
    val tilesFooter = stringResource(R.string.settings_controls_quick_settings_footer)
    val widgetsHeader = stringResource(R.string.settings_controls_widgets_header)
    val widgetsFooter = stringResource(R.string.settings_controls_widgets_footer)
    val shortcutsHeader = stringResource(R.string.settings_controls_shortcuts_header)
    val notificationsHeader = stringResource(R.string.settings_notifications_title)
    val notificationsFooter = stringResource(R.string.settings_controls_notifications_footer)

    SettingsPageScaffold(title = stringResource(R.string.settings_controls_title), store = store) {
        settingsSection(key = "tiles", header = tilesHeader, footer = footerText(tilesFooter)) {
            for ((index, tile) in ControlTile.entries.withIndex()) {
                if (index > 0) SettingsDivider()
                AddRow(stringResource(tile.title), stringResource(tile.summary)) {
                    store.send(SettingsFeature.Action.Settings(HomeSettingsFeature.Action.AddTileTapped(tile)))
                }
            }
        }
        settingsSection(key = "widgets", header = widgetsHeader, footer = footerText(widgetsFooter)) {
            for ((index, widget) in HomeWidget.entries.withIndex()) {
                if (index > 0) SettingsDivider()
                AddRow(stringResource(widget.title), stringResource(widget.summary)) {
                    store.send(SettingsFeature.Action.Settings(HomeSettingsFeature.Action.AddWidgetTapped(widget)))
                }
            }
        }
        settingsSection(key = "shortcuts", header = shortcutsHeader) {
            SettingsValueRow(stringResource(R.string.settings_controls_app_shortcuts_title), stringResource(R.string.settings_controls_app_shortcuts_summary))
            SettingsDivider()
            SettingsValueRow(stringResource(R.string.settings_controls_share_title), stringResource(R.string.settings_controls_share_summary))
        }
        if (notificationPermission != null) {
            settingsSection(key = "notifications", header = notificationsHeader, footer = footerText(notificationsFooter)) {
                SettingsButtonRow(
                    stringResource(R.string.settings_controls_notification_settings),
                    onClick = {
                        store.send(SettingsFeature.Action.Delegate(SettingsFeature.SettingsDelegate.AndroidNotificationSettingsTapped))
                    },
                )
            }
        }
    }
}

/** A tile or widget: its name and what it does, with an add icon at the end. */
@Composable
private fun AddRow(title: String, summary: String, onClick: () -> Unit) {
    SettingsRowFrame(onClick = onClick) {
        SettingsRowText(title, summary, Modifier.weight(1f))
        OpenCodeIcon(SFSymbol.Plus, contentDescription = stringResource(R.string.settings_controls_add), tint = MaterialTheme.colorScheme.primary)
    }
}