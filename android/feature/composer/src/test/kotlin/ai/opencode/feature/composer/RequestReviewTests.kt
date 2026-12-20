package ai.opencode.feature.composer

import ai.opencode.core.ui.OpenCodeAppTheme
import ai.opencode.server.model.OpenCodeFormOption
import ai.opencode.server.model.OpenCodeFormValue
import ai.opencode.server.model.OpenCodePermissionReply
import ai.opencode.server.model.OpenCodePermissionRequest
import android.os.Looper
import androidx.activity.ComponentActivity
import androidx.compose.ui.node.RootForTest
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getAllSemanticsNodes
import androidx.compose.ui.semantics.getOrNull
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** The answer-reading helpers the dock owns, and its permission actions. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class RequestReviewTests {
    // MARK: Reading answers

    @Test fun dockAnswersReadOtherAndReadiness() {
        val options = listOf(OpenCodeFormOption(value = "Parking", label = "Parking"))
        assertEquals("7:50", RequestDockAnswer.customText(OpenCodeFormValue.Str("7:50"), options))
        assertEquals("", RequestDockAnswer.customText(OpenCodeFormValue.Str("Parking"), options))
        assertEquals("Sam", RequestDockAnswer.customText(OpenCodeFormValue.Strings(listOf("Parking", "Sam")), options))
        assertFalse(RequestDockAnswer.hasAnswer(OpenCodeFormValue.Str("  ")))
        assertFalse(RequestDockAnswer.hasAnswer(OpenCodeFormValue.Strings(emptyList())))
        assertFalse(RequestDockAnswer.hasAnswer(null))
        assertTrue(RequestDockAnswer.hasAnswer(OpenCodeFormValue.Strings(listOf("Parking"))))
        assertTrue(RequestDockAnswer.isSelected("true", OpenCodeFormValue.Boolean(true)))
    }

    // MARK: Permission actions

    @Test fun alwaysAllowSendsImmediatelyAndExposesScopeValue() {
        val permission = OpenCodePermissionRequest(id = "per_1", sessionID = "ses_1", action = "bash", resources = listOf("ls -la"), save = listOf("ls *", "git status *"))
        val dock = RequestDockFeature.State<Unit>(permissionRequests = listOf(permission), parkedComposer = Unit)
        val sent = mutableListOf<RequestDockFeature.Action>()
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val view = ComposeView(activity)
        activity.setContentView(view)
        view.setContent {
            OpenCodeAppTheme {
                RequestDockView(dock = dock, context = RequestDockContext(currentSessionID = "ses_1"), isKeyboardUp = false, send = { sent += it })
            }
        }
        shadowOf(Looper.getMainLooper()).idle()
        val nodes = (view.getChildAt(0) as RootForTest).semanticsOwner.getAllSemanticsNodes(mergingEnabled = true)
        val always = nodes.single { it.config.getOrNull(SemanticsProperties.TestTag) == "request-always" }
        assertEquals("ls *, git status *", always.config.getOrNull(SemanticsProperties.StateDescription))
        always.config[SemanticsActions.OnClick].action?.invoke()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf(RequestDockFeature.Action.PermissionReplyTapped("per_1", OpenCodePermissionReply.Always)), sent)
    }
}
