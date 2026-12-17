package ai.opencode.feature.settings

import ai.opencode.core.dependencies.AppContext
import ai.opencode.core.dependencies.DependencyKey
import ai.opencode.core.dependencies.dependency
import ai.opencode.feature.system.widgets.NewSessionTileService
import ai.opencode.feature.system.widgets.OpenSessionTileService
import ai.opencode.feature.system.widgets.StartCallTileService
import ai.opencode.feature.system.widgets.home.AskWidgetReceiver
import ai.opencode.feature.system.widgets.home.NeedsYouWidgetReceiver
import ai.opencode.feature.system.widgets.home.SessionsWidgetReceiver
import android.app.StatusBarManager
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.graphics.drawable.Icon
import ai.opencode.feature.system.R as SystemR

/** A Quick Settings tile Settings › Controls & Shortcuts offers to add. */
enum class ControlTile(val title: Int, val summary: Int, val icon: Int, val service: Class<*>) {
    NewSession(SystemR.string.system_new_session, R.string.settings_controls_new_session_summary, ai.opencode.core.R.drawable.ms_edit_square, NewSessionTileService::class.java),
    OpenSession(SystemR.string.system_open_session, R.string.settings_controls_open_session_summary, ai.opencode.core.R.drawable.ms_chat_bubble, OpenSessionTileService::class.java),
    StartCall(SystemR.string.system_start_call, R.string.settings_controls_start_call_summary, ai.opencode.core.R.drawable.ms_graphic_eq, StartCallTileService::class.java),
}

/** A home screen widget Settings › Controls & Shortcuts offers to add. */
enum class HomeWidget(val title: Int, val summary: Int, val receiver: Class<*>) {
    Ask(SystemR.string.system_ask_title, SystemR.string.system_home_widget_ask_description, AskWidgetReceiver::class.java),
    NeedsYou(SystemR.string.system_home_widget_needs_you_name, SystemR.string.system_home_widget_needs_you_description, NeedsYouWidgetReceiver::class.java),
    Sessions(SystemR.string.system_home_widget_sessions_title, SystemR.string.system_home_widget_sessions_description, SessionsWidgetReceiver::class.java),
}

/** Asks Android to add one of the app's Quick Settings tiles or home screen widgets. */
class ControlsAndShortcutsClient(
    val addTile: (ControlTile) -> Unit = {},
    val addWidget: (HomeWidget) -> Unit = {},
) {
    companion object Key : DependencyKey<ControlsAndShortcutsClient> {
        override val liveValue: ControlsAndShortcutsClient by lazy {
            val context = dependency(AppContext)
            ControlsAndShortcutsClient(
                addTile = { tile ->
                    val statusBar = context.getSystemService(StatusBarManager::class.java)
                    statusBar.requestAddTileService(
                        ComponentName(context, tile.service),
                        context.getString(tile.title),
                        Icon.createWithResource(context, tile.icon),
                        context.mainExecutor,
                    ) {}
                },
                addWidget = { widget ->
                    AppWidgetManager.getInstance(context).requestPinAppWidget(ComponentName(context, widget.receiver), null, null)
                },
            )
        }
        override val testValue: ControlsAndShortcutsClient = ControlsAndShortcutsClient()
    }
}