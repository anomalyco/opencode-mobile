package ai.opencode.feature.composer

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.TestClock
import ai.opencode.core.dependencies.withDependencies
import ai.opencode.core.ui.OpenCodeAppTheme
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.OpenCodeFormOption
import ai.opencode.server.model.OpenCodeFormValue
import ai.opencode.server.model.OpenCodePermissionReply
import ai.opencode.server.model.OpenCodePermissionRequest
import android.os.Looper
import androidx.activity.ComponentActivity
import androidx.compose.runtime.BroadcastFrameClock
import androidx.compose.runtime.Recomposer
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.node.RootForTest
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getAllSemanticsNodes
import androidx.compose.ui.semantics.getOrNull
import kotlin.time.Duration.Companion.milliseconds
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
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

    @Test fun allowSendsAlwaysWhenSavePresentAndOnceWhenEmpty() {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        fun tapAllow(save: List<String>?): Pair<String?, List<RequestDockFeature.Action>> {
            val permission = OpenCodePermissionRequest(id = "per_1", sessionID = "ses_1", action = "bash", resources = listOf("ls -la"), save = save)
            val dock = RequestDockFeature.State<Unit>(permissionRequests = listOf(permission), parkedComposer = Unit)
            val sent = mutableListOf<RequestDockFeature.Action>()
            val view = ComposeView(activity)
            activity.setContentView(view)
            view.setContent {
                OpenCodeAppTheme {
                    RequestDockView(dock = dock, context = RequestDockContext(currentSessionID = "ses_1"), isKeyboardUp = false, send = { sent += it })
                }
            }
            shadowOf(Looper.getMainLooper()).idle()
            val nodes = (view.getChildAt(0) as RootForTest).semanticsOwner.getAllSemanticsNodes(mergingEnabled = true)
            val allow = nodes.single { it.config.getOrNull(SemanticsProperties.TestTag) == "request-allow" }
            val scope = allow.config.getOrNull(SemanticsProperties.StateDescription)
            allow.config[SemanticsActions.OnClick].action?.invoke()
            shadowOf(Looper.getMainLooper()).idle()
            return scope to sent
        }

        val (savedScope, savedSent) = tapAllow(listOf("ls *", "git status *"))
        assertEquals("ls *, git status *", savedScope)
        assertEquals(listOf(RequestDockFeature.Action.PermissionReplyTapped("per_1", OpenCodePermissionReply.Always)), savedSent)

        val (emptyScope, emptySent) = tapAllow(emptyList())
        assertEquals(null, emptyScope)
        assertEquals(listOf(RequestDockFeature.Action.PermissionReplyTapped("per_1", OpenCodePermissionReply.Once)), emptySent)
    }

    @Test fun permissionFormattingUsesPlainTitlesAndHidesWildcardPlaceholders() {
        assertEquals("Run this command?", permissionQuestionTitle("shell", 1))
        assertEquals("Run these commands?", permissionQuestionTitle("bash", 2))
        assertEquals("Edit this file?", permissionQuestionTitle("edit", 1))
        assertEquals("Edit these files?", permissionQuestionTitle("edit", 3))
        assertEquals("Read this file?", permissionQuestionTitle("read", 1))
        assertEquals("Fetch this URL?", permissionQuestionTitle("webfetch", 1))
        assertEquals("Call the OpenCode API?", permissionQuestionTitle("opencode_api", 1))
        assertEquals("Allow github.create_pr?", permissionQuestionTitle("github.create_pr", 1))
        assertEquals(emptyList<String>(), permissionVisibleResources("github.create_pr", listOf("*")))
        assertEquals(emptyList<String>(), permissionVisibleResources("webfetch", listOf("*")))
        assertEquals(listOf("*"), permissionVisibleResources("external_directory", listOf("*")))
        assertEquals(listOf("*"), permissionVisibleResources("glob", listOf("*")))
        assertEquals(listOf("https://example.com"), permissionVisibleResources("webfetch", listOf("https://example.com")))
    }

    @Test fun settledPermissionShowsDismissButtonAndClearsViaReject() {
        val permission = OpenCodePermissionRequest(id = "per_1", sessionID = "ses_1", action = "webfetch", resources = listOf("https://example.com"))
        val dock = RequestDockFeature.State<Unit>(
            permissionRequests = listOf(permission),
            parkedComposer = Unit,
            requestErrors = mapOf("per_1" to "No longer waiting"),
            requestFailures = mapOf("per_1" to RequestDockFeature.State.RequestFailure.Settled),
        )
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
        assertTrue(nodes.none { it.config.getOrNull(SemanticsProperties.TestTag) == "request-allow" })
        val dismiss = nodes.single { it.config.getOrNull(SemanticsProperties.TestTag) == "request-dismiss-settled" }
        dismiss.config[SemanticsActions.OnClick].action?.invoke()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf(RequestDockFeature.Action.PermissionReplyTapped("per_1", OpenCodePermissionReply.Reject)), sent)
    }

    @Test fun progressShowsOnlyOnTheButtonWhoseApprovalIsSending() {
        val permission = OpenCodePermissionRequest(id = "per_1", sessionID = "ses_1", action = "bash", resources = listOf("ls -la"), save = listOf("ls *"))
        val server = OpenCodeServer(url = "http://127.0.0.1:4105", username = "", password = "")
        val clock = TestClock()
        var dock by mutableStateOf(
            RequestDockFeature.State<Unit>(
                permissionRequests = listOf(permission),
                parkedComposer = Unit,
                arrivalGuard = RequestArrivalGuard.Guarding(permission.id, 800.milliseconds),
            ),
        )
        val send: (RequestDockFeature.Action) -> Unit = { action ->
            withDependencies({ this[Clock] = clock }) {
                dock = when (action) {
                    is RequestDockFeature.Action.PermissionReplyTapped -> RequestReplies.replyPermission(dock, action.id, action.reply, action.message, server).state
                    RequestDockFeature.Action.DismissTapped -> RequestReplies.dismissRequest(dock, null, server, null).state
                    else -> dock
                }
            }
        }
        val frames = BroadcastFrameClock()
        val recomposer = Recomposer(Dispatchers.Unconfined + frames)
        val recomposing = CoroutineScope(Dispatchers.Unconfined + frames).launch { recomposer.runRecomposeAndApplyChanges() }
        var frameTime = 0L
        val controller = Robolectric.buildActivity(ComponentActivity::class.java).setup()
        val view = ComposeView(controller.get())
        view.setParentCompositionContext(recomposer)
        controller.get().setContentView(view)
        fun settle() = repeat(4) {
            Snapshot.sendApplyNotifications()
            frameTime += 16_000_000L
            frames.sendFrame(frameTime)
            shadowOf(Looper.getMainLooper()).idle()
        }
        fun button(tag: String) = (view.getChildAt(0) as RootForTest).semanticsOwner.getAllSemanticsNodes(mergingEnabled = true)
            .single { it.config.getOrNull(SemanticsProperties.TestTag) == tag }
        fun tap(tag: String) {
            button(tag).config[SemanticsActions.OnClick].action?.invoke()
            settle()
        }
        fun hasSpinner(node: SemanticsNode): Boolean =
            node.config.getOrNull(SemanticsProperties.ContentDescription)?.contains("Sending") == true || node.children.any(::hasSpinner)
        fun spinning() = (view.getChildAt(0) as RootForTest).semanticsOwner.getAllSemanticsNodes(mergingEnabled = false)
            .filter { it.config.getOrNull(SemanticsProperties.TestTag) in setOf("request-deny", "request-allow") && hasSpinner(it) }
            .map { it.config[SemanticsProperties.TestTag] }
        fun fail() {
            dock = RequestReplies.responseFinished(dock, "ses_1", "per_1", OpenCodeClientError("Offline"), emptySet(), dismissal = true)!!.state
            settle()
        }
        try {
            view.setContent {
                OpenCodeAppTheme {
                    RequestDockView(dock = dock, context = RequestDockContext(currentSessionID = "ses_1"), isKeyboardUp = false, send = send)
                }
            }
            settle()
            tap("request-allow")
            assertTrue(dock.respondingRequestIDs.isEmpty())
            send(RequestDockFeature.Action.DismissTapped)
            settle()
            assertEquals(setOf("per_1"), dock.respondingRequestIDs)
            assertEquals(listOf("request-deny"), spinning())

            fail()
            runBlocking { clock.advance(800.milliseconds) }
            tap("request-allow")
            assertEquals(mapOf("per_1" to OpenCodePermissionReply.Always), dock.sendingApprovals)
            assertEquals(listOf("request-allow"), spinning())
        } finally {
            view.disposeComposition()
            recomposer.cancel()
            recomposing.cancel()
            controller.pause().stop().destroy()
            shadowOf(Looper.getMainLooper()).idle()
        }
    }

    @Test fun permissionMessageRendersAboveSummaryAndHidesWhenBlank() {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()

        fun render(message: String?): List<androidx.compose.ui.semantics.SemanticsNode> {
            val view = ComposeView(activity)
            activity.setContentView(view)
            val permission = OpenCodePermissionRequest(
                id = "per_1",
                sessionID = "ses_1",
                action = "shell",
                resources = listOf("rm -rf dist && npm run build"),
                message = message,
            )
            val dock = RequestDockFeature.State<Unit>(permissionRequests = listOf(permission), parkedComposer = Unit)
            view.setContent {
                OpenCodeAppTheme {
                    RequestDockView(dock = dock, context = RequestDockContext(currentSessionID = "ses_1"), isKeyboardUp = false, send = {})
                }
            }
            shadowOf(Looper.getMainLooper()).idle()
            return (view.getChildAt(0) as RootForTest).semanticsOwner.getAllSemanticsNodes(mergingEnabled = false)
        }

        val nodes = render("  Shell commands need approval outside the sandbox.  ")
        val messageNode = nodes.single { node ->
            node.config.getOrNull(SemanticsProperties.Text)?.any { it.text == "Shell commands need approval outside the sandbox." } == true
        }
        val commandNode = nodes.single { it.config.getOrNull(SemanticsProperties.TestTag) == "request-command" }
        assertTrue(messageNode.boundsInRoot.top < commandNode.boundsInRoot.top)
        assertTrue(nodes.none { it.config.getOrNull(SemanticsProperties.TestTag) == "request-summary" })

        assertTrue(render("   ").none { it.config.getOrNull(SemanticsProperties.TestTag) == "request-permission-message" })
        assertTrue(render(null).none { it.config.getOrNull(SemanticsProperties.TestTag) == "request-permission-message" })
    }
}
