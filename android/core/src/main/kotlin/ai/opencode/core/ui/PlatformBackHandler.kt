package ai.opencode.core.ui

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.os.Build
import androidx.activity.OnBackPressedCallback
import androidx.activity.OnBackPressedDispatcherOwner
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.platform.LocalContext

/**
 * Back handling that works on every supported Android version: platform OnBackInvoked on 33+,
 * OnBackPressedDispatcher below that. [overlay] maps to PRIORITY_OVERLAY (or the newest dispatcher
 * callback below 33).
 */
@Composable
fun PlatformBackHandler(enabled: Boolean = true, overlay: Boolean = false, onBack: () -> Unit) {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        PlatformBackHandlerTiramisu(enabled, overlay, onBack)
    } else {
        PlatformBackHandlerLegacy(enabled, onBack)
    }
}

@androidx.annotation.RequiresApi(Build.VERSION_CODES.TIRAMISU)
@Composable
private fun PlatformBackHandlerTiramisu(enabled: Boolean, overlay: Boolean, onBack: () -> Unit) {
    val activity = LocalContext.current.findActivity() ?: return
        val currentOnBack by rememberUpdatedState(onBack)
    DisposableEffect(activity, enabled) {
        if (!enabled) return@DisposableEffect onDispose { }
        val callback = android.window.OnBackInvokedCallback { currentOnBack() }
        val priority = if (overlay) android.window.OnBackInvokedDispatcher.PRIORITY_OVERLAY else android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT
        activity.onBackInvokedDispatcher.registerOnBackInvokedCallback(priority, callback)
        onDispose { activity.onBackInvokedDispatcher.unregisterOnBackInvokedCallback(callback) }
    }
}

@Composable
private fun PlatformBackHandlerLegacy(enabled: Boolean, onBack: () -> Unit) {
    val activity = LocalContext.current.findActivity() ?: return
    val currentOnBack by rememberUpdatedState(onBack)
    DisposableEffect(activity, enabled) {
        if (!enabled) return@DisposableEffect onDispose { }
        val owner = activity as? OnBackPressedDispatcherOwner ?: return@DisposableEffect onDispose { }
        val callback = object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() { currentOnBack() }
        }
        owner.onBackPressedDispatcher.addCallback(callback)
        onDispose { callback.remove() }
    }
}

private tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}
