package ai.opencode.core.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/**
 * Settings → Appearance → Design: the app's look. [Android] is the OpenCode desktop design system
 * (flat surfaces, hairlines, small radii); [IOS] follows the iOS app (glass, capsules, iOS radii and
 * type scale, inset grouped lists). Behaviour is the same in both.
 */
@Serializable
enum class AppDesign(val title: String) {
    @SerialName("android") Android("Android"),
    @SerialName("ios") IOS("iOS"),
}

/**
 * The design the window draws, read by the design-system tokens. Set once per window before its
 * content composes ([OpenCodeAppTheme]); a change recreates the activity, so values cached
 * outside composition pick it up too.
 */
object OpenCodeDesign {
    var current: AppDesign by mutableStateOf(AppDesign.Android)

    val isIOS: Boolean get() = current == AppDesign.IOS

    /** [ios] in the iOS design, else [android]. */
    fun <T> pick(android: T, ios: T): T = if (isIOS) ios else android
}
