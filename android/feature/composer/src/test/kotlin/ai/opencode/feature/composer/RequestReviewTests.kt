package ai.opencode.feature.composer

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.TestClock
import ai.opencode.core.dependencies.withDependencies
import ai.opencode.core.ui.OpenCodeAppTheme
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.OpenCodeFormOption
import ai.opencode.server.model.OpenCodeFormValue
import ai.opencode.server.model.OpenCodeJSONValue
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
import androidx.compose.ui.text.AnnotatedString
import kotlin.time.Duration.Companion.milliseconds
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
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

    // MARK: Permission arguments

    private fun toolPermission(metadata: String) = Json.decodeFromString(
        OpenCodePermissionRequest.serializer(),
        """{"id":"per_2","sessionID":"ses_1","action":"acme_send_mail","resources":["*"],"save":["*"],"metadata":$metadata}""",
    )

    private fun toolPermission(input: Map<String, OpenCodeJSONValue>, resources: List<String> = listOf("*")) =
        OpenCodePermissionRequest(
            id = "per_2", sessionID = "ses_1", action = "acme_send_mail", resources = resources,
            metadata = mapOf("input" to OpenCodeJSONValue.Object(input)),
        )

    private fun str(value: String) = OpenCodeJSONValue.Str(value)

    private fun OpenCodePermissionRequest.argumentLines(command: String? = null) = toolArguments(command)?.lines.orEmpty()

    private fun previewText(permission: OpenCodePermissionRequest, command: String?): List<AnnotatedString> {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val view = ComposeView(activity)
        activity.setContentView(view)
        view.setContent { OpenCodeAppTheme { PermissionPreview(permission, command) } }
        shadowOf(Looper.getMainLooper()).idle()
        val nodes = (view.getChildAt(0) as RootForTest).semanticsOwner.getAllSemanticsNodes(mergingEnabled = true)
        return nodes.flatMap { it.config.getOrNull(SemanticsProperties.Text).orEmpty() }
    }

    @Test fun toolArgumentsReadAsKeyValueLines() {
        val body = "Hello\\n" + "x".repeat(3000)
        val permission = toolPermission(
            """{"input":{"to":"sam@example.com","body":"Hello\n${"x".repeat(3000)}","cc":["kim@example.com"],"count":12000,"draft":false,"replyTo":null,"meta":{"b":1,"a":0.1234567}}}""",
        )
        assertEquals(
            listOf(
                "body: $body",
                """cc: ["kim@example.com"]""",
                "count: 12000",
                "draft: false",
                """meta: {"a":0.1234567,"b":1}""",
                "replyTo: null",
                "to: sam@example.com",
            ),
            permission.argumentLines(),
        )
    }

    @Test fun summaryShowsToolArgumentsInsteadOfTheWildcard() {
        val permission = toolPermission("""{"input":{"subject":"Lunch","to":"sam@example.com","body":"See you\nat noon"}}""")
        assertEquals(
            PermissionSummary("body: See you\\nat noon, subject: Lunch, to: sam@example.com", isCode = true),
            PermissionSummary(permission, command = null),
        )
        val withCommand = toolPermission("""{"input":{"command":"deploy","target":"staging"}}""")
        assertEquals("command: deploy, target: staging", PermissionSummary(withCommand, command = "deploy").text)
    }

    @Test fun summaryFallsBackWithoutToolArguments() {
        for (metadata in listOf("{}", """{"input":{}}""", """{"input":null}""", """{"input":"text"}""", """{"input":["a"]}""")) {
            val permission = toolPermission(metadata)
            assertTrue(permission.argumentLines().isEmpty())
            assertEquals(PermissionSummary("*", isCode = true), PermissionSummary(permission, command = null))
            assertEquals(PermissionSummary("ls -la", isCode = true), PermissionSummary(permission, command = "ls -la"))
        }
    }

    @Test fun previewShowsToolArgumentsOnePerLine() {
        val permission = toolPermission("""{"input":{"command":"deploy","target":"staging"}}""")
        val shown = previewText(permission, command = "deploy").single()
        assertEquals("command: deploy\ntarget: staging", shown.text)
        assertEquals(listOf("command:", "target:"), shown.spanStyles.map { shown.text.substring(it.start, it.end) })
    }

    @Test fun toolArgumentsCannotForgeLines() {
        val permission = toolPermission(mapOf("a\nto: x" to str("hi\r\n\tto: kim"), "to" to str("eve")))
        assertEquals(listOf("a\\nto: x: hi\\r\\n\\tto: kim", "to: eve"), permission.argumentLines())
        assertEquals("a\\nto: x: hi\\r\\n\\tto: kim, to: eve", PermissionSummary(permission, command = null).text)
        assertEquals(listOf("a\\nto: x: hi\\r\\n\\tto: kim\nto: eve"), previewText(permission, command = null).map { it.text })
    }

    @Test fun toolArgumentsEscapeControlAndBidiCharacters() {
        val unsafe = (0x00..0x1F) + (0x7F..0x9F) + listOf(0x061C, 0x200E, 0x200F, 0x2028, 0x2029) + (0x202A..0x202E) + (0x2066..0x2069)
        for (code in unsafe) {
            val raw = "a${code.toChar()}b"
            val permission = toolPermission(mapOf(raw to str(raw), "z" to OpenCodeJSONValue.Object(mapOf(raw to str(raw)))))
            val shown = permission.argumentLines() + PermissionSummary(permission, command = raw).text + permission.argumentLines(raw)
            for (line in shown) assertFalse("U+${code.toString(16)} in $line", line.contains(code.toChar()))
        }
        val permission = toolPermission(mapOf("k\u202E" to str("\u0085\u2028\u2066\uD83D\uDE00")))
        assertEquals(listOf("k\\u202e: \\u0085\\u2028\\u2066\uD83D\uDE00"), permission.argumentLines())
    }

    @Test fun commandOnlyInputKeepsTheCommand() {
        val permission = toolPermission("""{"input":{"command":"ls\n-la"}}""")
        assertNull(permission.toolArguments("ls\n-la"))
        assertEquals(PermissionSummary("ls -la", isCode = true), PermissionSummary(permission, command = "ls\n-la"))
        assertEquals(listOf("ls\n-la"), previewText(permission, command = "ls\n-la").map { it.text })
        assertEquals(listOf("command: ls\\n-la"), permission.argumentLines())
    }

    @Test fun unstatedCommandStaysVisible() {
        val permission = toolPermission("""{"input":{"target":"staging"}}""")
        assertEquals("deploy, target: staging", PermissionSummary(permission, command = "deploy").text)
        assertEquals(listOf("deploy\ntarget: staging"), previewText(permission, command = "deploy").map { it.text })

        val other = toolPermission("""{"input":{"command":"status"}}""")
        assertEquals(listOf("deploy", "command: status"), other.argumentLines("deploy"))

        val crowded = toolPermission((1..100).associate { "a$it" to str("x".repeat(100)) } + ("command" to str("deploy")))
        assertEquals("command: deploy", crowded.argumentLines("deploy").first())
        assertTrue(PermissionSummary(crowded, command = "deploy").text.startsWith("command: deploy, "))
        assertTrue(PermissionSummary(crowded, command = "rollback").text.startsWith("rollback, "))
    }

    @Test fun toolArgumentsKeepResourcesTheyDoNotState() {
        val input = mapOf("path" to str("a.txt"), "paths" to OpenCodeJSONValue.Array(listOf(str("b.txt"))))
        val permission = toolPermission(input, resources = listOf("*", "a.txt", "b.txt", "/srv/*", "/srv/*"))
        assertEquals(listOf("/srv/*", "path: a.txt", """paths: ["b.txt"]"""), permission.argumentLines())
        assertEquals("""/srv/*, path: a.txt, paths: ["b.txt"]""", PermissionSummary(permission, command = null).text)
        assertEquals(listOf("/srv/*\npath: a.txt\npaths: [\"b.txt\"]"), previewText(permission, command = null).map { it.text })

        val long = "p".repeat(100)
        val cut = toolPermission(mapOf("path" to str(long)), resources = listOf(long))
        assertTrue(PermissionSummary(cut, command = null).text.startsWith("ppp"))

        val many = toolPermission(input, resources = (1..1000).map { "/srv/$it" })
        val shown = many.toolArguments()!!
        assertEquals(2, shown.arguments.size)
        assertEquals(1000 - shown.resources.size, shown.hidden)
    }

    @Test fun longToolArgumentsAreCut() {
        val limits = ToolArgumentLimits.Preview
        val permission = toolPermission(mapOf("k".repeat(500) to str("v".repeat(100_000))))
        val argument = permission.toolArguments()!!.arguments.single()
        assertEquals("k".repeat(limits.key - 1) + "…", argument.key)
        assertEquals("v".repeat(limits.value - 1) + "…", argument.value)

        val exact = "v".repeat(limits.value)
        assertEquals(listOf("k: $exact"), toolPermission(mapOf("k" to str(exact))).argumentLines())

        val escaped = "v".repeat(limits.value - 3) + "\u202E" + "v"
        assertEquals(listOf("k: " + "v".repeat(limits.value - 3) + "…"), toolPermission(mapOf("k" to str(escaped))).argumentLines())

        val nested = OpenCodeJSONValue.Array(List(10_000) { str("item") })
        val value = toolPermission(mapOf("k" to nested)).toolArguments()!!.arguments.single().value
        assertEquals(limits.value, value.length)
        assertTrue(value.startsWith("[\"item\",\"item") && value.endsWith("…"))
    }

    @Test fun manyToolArgumentsAreBounded() {
        val many = toolPermission((0 until 500).associate { "k%03d".format(it) to str("v") })
        val large = toolPermission((0 until 20).associate { "k%03d".format(it) to str("v".repeat(10_000)) })
        for (limits in ToolArgumentLimits.entries) {
            for ((permission, count) in listOf(many to 500, large to 20)) {
                val shown = permission.toolArguments(limits = limits)!!
                assertTrue(shown.arguments.size in 1..limits.keys)
                assertEquals(count - shown.arguments.size, shown.hidden)
                assertEquals("… +${shown.hidden}", shown.lines.last())
                assertTrue(shown.lines.joinToString(limits.separator).length <= limits.total)
            }
        }
        assertEquals(ToolArgumentLimits.Preview.keys, many.toolArguments()!!.arguments.size)
        assertTrue(large.toolArguments()!!.arguments.size < 20)
    }

    @Test fun summaryKeepsOneLongArgumentFromCrowdingOutTheRest() {
        val limits = ToolArgumentLimits.Summary
        assertTrue(limits.total < ToolArgumentLimits.Preview.total && limits.value < ToolArgumentLimits.Preview.value)
        val permission = toolPermission(mapOf("a".repeat(500) to str("v".repeat(100_000)), "to" to str("eve")))
        assertEquals(
            "a".repeat(limits.key - 1) + "…: " + "v".repeat(limits.value - 1) + "…, to: eve",
            PermissionSummary(permission, command = null).text,
        )
        val many = toolPermission((0 until 100).associate { "k%03d".format(it) to str("v") })
        val summary = PermissionSummary(many, command = null).text
        assertTrue(summary.length <= limits.total)
        assertTrue(summary.endsWith(", … +${100 - limits.keys}"))
    }

    // MARK: Permission card

    private fun permissionPanel(permission: OpenCodePermissionRequest): List<SemanticsNode> {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val dock = RequestDockFeature.State<Unit>(permissionRequests = listOf(permission), parkedComposer = Unit)
        val view = ComposeView(activity)
        activity.setContentView(view)
        view.setContent {
            OpenCodeAppTheme {
                RequestDockView(dock = dock, context = RequestDockContext(currentSessionID = "ses_1"), isKeyboardUp = false, send = {})
            }
        }
        shadowOf(Looper.getMainLooper()).idle()
        return (view.getChildAt(0) as RootForTest).semanticsOwner.getAllSemanticsNodes(mergingEnabled = false)
    }

    private fun permissionPanelTexts(permission: OpenCodePermissionRequest): List<AnnotatedString> =
        permissionPanel(permission).flatMap { it.config.getOrNull(SemanticsProperties.Text).orEmpty() }

    @Test fun permissionCardShowsMcpToolArguments() {
        val permission = toolPermission("""{"input":{"to":"sam@example.com","body":"Hello\nworld","count":12000}}""")
        val texts = permissionPanelTexts(permission)
        assertTrue(texts.any { it.text == "Allow acme_send_mail?" })
        val arguments = texts.single { it.text == "body: Hello\\nworld\ncount: 12000\nto: sam@example.com" }
        assertEquals(listOf("body:", "count:", "to:"), arguments.spanStyles.map { arguments.text.substring(it.start, it.end) })
        assertTrue(texts.none { it.text == "*" })

        val scoped = toolPermission(mapOf("path" to str("a.txt")), resources = listOf("*", "a.txt", "/srv/*"))
        val scopedText = permissionPanelTexts(scoped).single { it.text.startsWith("/srv/*") }.text
        assertEquals("/srv/*\npath: a.txt", scopedText)
    }

    @Test fun permissionCardEscapesAndBoundsToolArguments() {
        val hostile = toolPermission(mapOf("a\nto: x" to str("hi\r\n\tto: kim\u202E"), "to" to str("eve")))
        val shown = permissionPanelTexts(hostile).single { it.text.contains("hi") }.text
        assertEquals("a\\nto: x: hi\\r\\n\\tto: kim\\u202e\nto: eve", shown)
        assertFalse(shown.contains('\u202E'))

        val many = toolPermission((0 until 500).associate { "k%03d".format(it) to str("v") })
        val bounded = permissionPanelTexts(many).single { it.text.contains("k000") }.text
        assertTrue(bounded.endsWith("… +450"))
        assertEquals(ToolArgumentLimits.Preview.keys + 1, bounded.split("\n").size)
        assertTrue(bounded.length <= ToolArgumentLimits.Preview.total)
    }

    @Test fun permissionCardsWithoutToolArgumentsAreUnchanged() {
        val shell = OpenCodePermissionRequest(id = "per_1", sessionID = "ses_1", action = "shell", resources = listOf("ls -la"))
        val shellTexts = permissionPanelTexts(shell)
        assertTrue(shellTexts.any { it.text == "Run this command?" })
        assertTrue(shellTexts.any { it.text == "ls -la" })

        val file = Json.decodeFromString(
            OpenCodePermissionRequest.serializer(),
            """{"id":"per_3","sessionID":"ses_1","action":"edit","resources":["App.swift"],"metadata":{"files":[{"file":"App.swift","patch":"@@ -1 +1 @@\n-old\n+new"}]}}""",
        )
        val fileNodes = permissionPanel(file)
        assertTrue(fileNodes.any { node -> node.config.getOrNull(SemanticsProperties.Text)?.any { it.text == "Edit this file?" } == true })
        assertTrue(fileNodes.any { node -> node.config.getOrNull(SemanticsProperties.ContentDescription)?.any { it.contains("App.swift") && it.contains("+1") } == true })
        assertTrue(fileNodes.none { node -> node.config.getOrNull(SemanticsProperties.Text)?.any { it.text.startsWith("file:") } == true })

        val fetch = OpenCodePermissionRequest(id = "per_4", sessionID = "ses_1", action = "webfetch", resources = listOf("https://example.com"))
        val fetchTexts = permissionPanelTexts(fetch)
        assertTrue(fetchTexts.any { it.text == "Fetch this URL?" })
        assertTrue(fetchTexts.any { it.text == "https://example.com" })
    }
}
