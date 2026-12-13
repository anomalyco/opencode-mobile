package ai.opencode.server

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.ImmediateClock
import ai.opencode.core.dependencies.withDependenciesSuspending
import ai.opencode.core.sharing.SharedStore
import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.server.live.LOCATION_BOOT_TIMEOUT
import ai.opencode.server.live.MarkdownImageCache
import ai.opencode.server.live.MediaReferenceFetch
import ai.opencode.server.live.WAIT_POLL_TIMEOUT
import ai.opencode.server.live.awaitResponse
import ai.opencode.server.live.decodeTerminalMessage
import ai.opencode.server.live.decoded
import ai.opencode.server.live.decodedAs
import ai.opencode.server.live.encodedPrompt
import ai.opencode.server.live.parseTranscriptionSupport
import ai.opencode.server.live.perform
import ai.opencode.server.live.requestHistoryPage
import ai.opencode.server.live.requestMarkdownImage
import ai.opencode.server.live.requestTranscript
import ai.opencode.server.live.terminalClosed
import ai.opencode.server.live.terminalFailure
import ai.opencode.server.live.terminalFrame
import ai.opencode.server.live.terminalSocketRequest
import ai.opencode.server.model.FileReadTarget
import ai.opencode.server.model.OpenCodeAgentMention
import ai.opencode.server.model.OpenCodeAutocompleteMentions
import ai.opencode.server.model.OpenCodeDelivery
import ai.opencode.server.model.OpenCodeGeneration
import ai.opencode.server.model.OpenCodeGoal
import ai.opencode.server.model.OpenCodeOutgoingAttachment
import ai.opencode.server.model.OpenCodeJob
import ai.opencode.server.model.OpenCodeModelRef
import ai.opencode.server.model.OpenCodeShell
import ai.opencode.server.model.OpenCodeShellOutputPage
import ai.opencode.server.model.OpenCodeSkillMention
import ai.opencode.server.model.OpenCodeModel
import ai.opencode.server.model.ResolvedTranscription
import ai.opencode.server.model.TranscriptionModel
import ai.opencode.server.model.TranscriptionRequest
import ai.opencode.server.model.TranscriptionSettings
import ai.opencode.server.model.TranscriptionSupport
import ai.opencode.server.model.findModel
import ai.opencode.server.model.resolveTranscription
import ai.opencode.server.retry.NetworkRetry
import ai.opencode.server.retry.RetryEnvironment
import ai.opencode.server.retry.RetryPolicy
import ai.opencode.server.retry.TransportFailure
import ai.opencode.server.testing.WireFixture
import ai.opencode.server.testing.WireFixture.Reply
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.KSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import java.time.Instant
import java.util.Base64
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds
import okhttp3.ResponseBody.Companion.asResponseBody
import okhttp3.ResponseBody.Companion.toResponseBody
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okio.buffer

/** Exact request bodies and failure handling for the live HTTP transport, captured below OkHttp. */
class WireRequestTests {
    @get:Rule val isolation = TestIsolationRule()

    private fun json(text: String): JsonElement = Json.parseToJsonElement(text)

    private suspend fun <T> withFixture(fixture: WireFixture, block: suspend (WireFixture) -> T): T =
        try { block(fixture) } finally { fixture.close() }

    private suspend fun expectClientError(block: suspend () -> Unit): OpenCodeClientError {
        try {
            block()
        } catch (error: OpenCodeClientError) {
            return error
        }
        fail("Expected an OpenCodeClientError")
        throw AssertionError()
    }

    @Test
    fun aSendToAFolderThatIsGoneSaysSo() = runTest {
        val body = """{"_tag":"LocationNotFoundError","location":{"directory":"/work/linked"},"message":"Location not found: /work/linked"}"""
        withFixture(WireFixture { Reply.Json(404, body) }) { fixture ->
            val error = expectClientError {
                OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "hello", emptyList(), emptyList(), "msg_1", OpenCodeDelivery.Steer)
            }
            assertTrue(error.isLocationMissing)
            assertEquals(404, error.statusCode)
            assertEquals(OpenCodeClientError.FOLDER_GONE_MESSAGE, error.message)
        }
        // A bare 404 (a missing route or message) isn't a missing folder.
        assertFalse(OpenCodeClientError.isLocationMissing(status = 404, body = ByteArray(0)))
        assertFalse(OpenCodeClientError.isLocationMissing(status = 404, body = """{"_tag":"NotFoundError"}""".encodeToByteArray()))
        assertFalse(OpenCodeClientError.isLocationMissing(status = 400, body = """{"_tag":"LocationNotFoundError"}""".encodeToByteArray()))
    }

    @Test
    fun aCommandTheServerRejectsShowsTheServersReason() = runTest {
        val body = """{"_tag":"CommandExecutionError","command":"goal","message":"A goal objective is limited to 4000 characters (got 4001)."}"""
        withFixture(WireFixture { Reply.Json(500, body) }) { fixture ->
            val error = expectClientError {
                OpenCodeClient.liveValue.sendCommand(fixture.server, "ses_1", "goal", "x".repeat(4001), OpenCodeAutocompleteMentions(), OpenCodeDelivery.Steer)
            }
            assertEquals(500, error.statusCode)
            assertEquals("A goal objective is limited to 4000 characters (got 4001).", error.message)
        }
        withFixture(WireFixture { Reply.Json(500, """{"_tag":"UnknownError","message":"boom"}""") }) { fixture ->
            val error = expectClientError {
                OpenCodeClient.liveValue.sendCommand(fixture.server, "ses_1", "goal", "ship it", OpenCodeAutocompleteMentions(), OpenCodeDelivery.Steer)
            }
            assertEquals("The server returned HTTP 500.", error.message)
        }
        val refused = """{"_tag":"InvalidRequestError","message":"Missing required form field: region","kind":"integration_authorization"}"""
        withFixture(WireFixture { Reply.Json(400, refused) }) { fixture ->
            val error = expectClientError { OpenCodeClient.liveValue.connectIntegrationKey(fixture.server, "azure", "sk-1", emptyMap()) }
            assertEquals("Missing required form field: region", error.message)
        }
    }

    @Test
    fun movingASessionPostsItsNewFolderOnce() = runTest {
        withFixture(WireFixture { Reply.status(204) }) { fixture ->
            OpenCodeClient.liveValue.moveSession(fixture.server, "ses_1", "/work/repo")

            val request = fixture.requests.first()
            assertEquals(1, fixture.requests.size)
            assertEquals("POST /api/session/ses_1/move", request.route)
            assertEquals(json("""{"directory":"/work/repo"}"""), request.json())
        }
    }

    @Test
    fun pushRegistrationSendsTheCallbackAndReadsTheServerKey() = runTest {
        withFixture(WireFixture { Reply.Json(200, """{"data":{"publicKey":"server-public"}}""") }) { fixture ->
            val url = "https://relay.example/v2/notify/sealed"
            val key = OpenCodeClient.liveValue.registerPushDevice(fixture.server, "device", url, 1795644290720, "phone-public", "Pixel 8", "attention")
            assertEquals("server-public", key)
            val request = fixture.requests.first()
            assertEquals("PUT /api/experimental/push/device/device", request.route)
            assertEquals(
                json("""{"callbackURL":"$url","expiresAt":1795644290720,"publicKey":"phone-public","platform":"android","name":"Pixel 8","settings":{"default":"attention"}}"""),
                request.json(),
            )
        }
    }

    @Test
    fun mutingASessionsPushesSetsThisPhonesBellToNone() = runTest {
        withFixture(WireFixture { Reply.Json(200, """{"data":{"level":"none"}}""") }) { fixture ->
            OpenCodeClient.liveValue.setPushSessionMuted(fixture.server, "device", "ses_1", true)
            val request = fixture.requests.first()
            assertEquals("PUT /api/experimental/push/device/device/session/ses_1", request.route)
            assertEquals(json("""{"level":"none"}"""), request.json())
        }
        withFixture(WireFixture { Reply.status(204) }) { fixture ->
            OpenCodeClient.liveValue.setPushSessionMuted(fixture.server, "device", "ses_1", false)
            assertEquals("DELETE /api/experimental/push/device/device/session/ses_1", fixture.requests.first().route)
        }
    }

    @Test
    fun mutedPushSessionsAreThisPhonesBellsAtNone() = runTest {
        val reply = """{"data":{"settings":{"default":"all"},"sessions":{"ses_shared":{"level":"none"}},"devices":[
            {"id":"other","name":"Tablet","platform":"android","settings":{"default":"all"},"paused":false,"sessions":{"ses_other":{"level":"none"}}},
            {"id":"device","name":"Pixel 8","platform":"android","settings":{"default":"all"},"paused":false,"sessions":{"ses_1":{"level":"none"},"ses_2":{"level":"all","until":1795644290720}}}
        ]}}"""
        withFixture(WireFixture { Reply.Json(200, reply) }) { fixture ->
            assertEquals(setOf("ses_1"), OpenCodeClient.liveValue.mutedPushSessions(fixture.server, "device"))
            assertEquals("GET /api/experimental/push", fixture.requests.first().route)
            assertEquals(null, OpenCodeClient.liveValue.mutedPushSessions(fixture.server, "unregistered"))
        }
    }

    /** Stop asks the server to resume steering messages, as the web app and the TUI do, and reads whether a run was going. */
    @Test
    fun interruptResumesSteeringAndReadsWhetherARunWasGoing() = runTest {
        for (interrupted in listOf(true, false)) {
            withFixture(WireFixture { Reply.Json(200, """{"interrupted":$interrupted}""") }) { fixture ->
                val result = OpenCodeClient.liveValue.interrupt(fixture.server, "ses_1")

                assertEquals(interrupted, result)
                val request = fixture.requests.first()
                assertEquals(1, fixture.requests.size)
                assertEquals("POST", request.method)
                assertEquals("/api/session/ses_1/interrupt", request.path)
                assertEquals(listOf("resume" to "true"), request.queryItems)
            }
        }
    }

    @Test
    fun interruptWithoutItsAnswerIsAnError() = runTest {
        withFixture(WireFixture { Reply.Json(200, "{}") }) { fixture ->
            expectClientError { OpenCodeClient.liveValue.interrupt(fixture.server, "ses_1") }
        }
    }

    @Test
    fun sendsWithoutACallbackCarryNoNotificationMetadata() = runTest {
        withFixture(WireFixture { Reply.Json(200, "{}") }) { fixture ->
            OpenCodeClient.liveValue.sendDeliveredPrompt(fixture.server, "ses_1", "steer", OpenCodeDelivery.Steer)

            val body = fixture.requests.first().json()
            assertNull(body["metadata"])
        }
    }

    @Test
    fun composerPromptPostsFilesAndExplicitDelivery() = runTest {
        for (delivery in listOf(OpenCodeDelivery.Steer, OpenCodeDelivery.Queue)) {
            withFixture(WireFixture { Reply.Json(200, "{}") }) { fixture ->
                val image = OpenCodeOutgoingAttachment(
                    data = byteArrayOf(1, 2), mime = "image/png", videoDuration = 4.0,
                    localVideoURI = "content://media/example/movie",
                )

                OpenCodeClient.liveValue.sendPrompt(fixture.server, "ses_1", "hello", listOf(image), emptyList(), "msg_1", delivery)

                val request = fixture.requests.first()
                assertEquals(1, fixture.requests.size)
                assertEquals("POST", request.method)
                assertEquals("/api/session/ses_1/prompt", request.path)
                assertEquals(
                    json("""{"id":"msg_1","text":"hello","files":[{"uri":"${image.dataURL}"}],"delivery":"${delivery.rawValue}"}"""),
                    request.json(),
                )
            }
        }
    }

    @Test
    fun voicePromptPostsDeliveryWithGeneratedID() = runTest {
        withFixture(WireFixture { Reply.Json(200, "{}") }) { fixture ->
            val messageID = OpenCodeClient.liveValue.sendDeliveredPrompt(fixture.server, "ses_1", "steer", OpenCodeDelivery.Steer)

            val request = fixture.requests.first()
            assertTrue(messageID.startsWith("msg_"))
            assertEquals("/api/session/ses_1/prompt", request.path)
            assertEquals(json("""{"id":"$messageID","text":"steer","delivery":"steer"}"""), request.json())
        }
    }

    @Test
    fun runningShellsReadOnlyTheSessionLocation() = runTest {
        val fixture = WireFixture {
            Reply.Json(200, """{"location":{"directory":"/a b"},"data":[{"id":"sh_1","status":"running","command":"bun dev","cwd":"/a b","shell":"/bin/zsh","file":"/tmp/o","metadata":{"sessionID":"ses_1"},"time":{"started":1}},{"id":"sh_2","status":"exited","command":"ls","cwd":"/a b","shell":"/bin/zsh","file":"/tmp/p","metadata":{},"time":{"started":1}}]}""")
        }
        withFixture(fixture) {
            val shells = OpenCodeClient.liveValue.runningShells(fixture.server, "/a b")

            assertEquals(
                listOf(OpenCodeShell(id = "sh_1", command = "bun dev", sessionID = "ses_1", isListed = true, startedAt = Instant.ofEpochMilli(1))),
                shells,
            )
            val request = fixture.requests.first()
            assertEquals("GET", request.method)
            assertEquals("/api/shell", request.path)
            assertEquals(listOf("location[directory]" to "/a b"), request.queryItems)
        }
    }

    @Test
    fun allRunningJobsOmitsSessionIDAndFiltersCompleted() = runTest {
        val fixture = WireFixture {
            Reply.Json(
                200,
                """{"data":[{"kind":"codemode","id":"cm_1","sessionID":"ses_a","status":"running"},{"kind":"shell","id":"sh_1","sessionID":"ses_b","status":"running","persistent":true},{"kind":"shell","id":"sh_2","sessionID":"ses_b","status":"running"},{"kind":"image","id":"im_1","sessionID":"ses_b","status":"running"},{"kind":"codemode","id":"cm_2","sessionID":"ses_c","status":"completed"}]}""",
            )
        }
        withFixture(fixture) {
            val jobs = OpenCodeClient.liveValue.allRunningJobs!!(fixture.server)
            assertEquals(listOf("cm_1", "sh_1", "sh_2", "im_1"), jobs.map { it.id })
            assertEquals(listOf("cm_1", "sh_2"), jobs.filter { it.isWorkingBackground }.map { it.id })
            assertEquals(listOf("GET /api/experimental/job"), fixture.requests.map { it.route })
            assertEquals("status=running", fixture.requests.single().query)
        }
    }

    @Test
    fun runningJobsReadTheSessionTreeAndCancelPosts() = runTest {
        val fixture = WireFixture { request ->
            when (request.method to request.path) {
                "GET" to "/api/experimental/job" -> Reply.Json(
                    200,
                    """{"data":[{"kind":"codemode","id":"cm_1","sessionID":"ses_1","status":"running","time":{"started":5}},{"kind":"subagent","id":"job_2","sessionID":"ses_1","status":"running","childSessionID":"ses_2","agent":"general","description":"Look","time":{"started":6}}]}""",
                )
                else -> Reply.Json(204, "")
            }
        }
        withFixture(fixture) {
            val jobs = OpenCodeClient.liveValue.runningJobs(fixture.server, "ses_1")
            assertEquals(
                listOf(
                    OpenCodeJob(id = "cm_1", kind = OpenCodeJob.Kind.CodeMode, sessionID = "ses_1", isRunning = true, startedAt = Instant.ofEpochMilli(5)),
                    OpenCodeJob(
                        id = "job_2", kind = OpenCodeJob.Kind.Subagent, sessionID = "ses_1", isRunning = true,
                        childSessionID = "ses_2", startedAt = Instant.ofEpochMilli(6),
                    ),
                ),
                jobs,
            )
            OpenCodeClient.liveValue.cancelJob(fixture.server, "cm_1")

            val requests = fixture.requests
            assertEquals(listOf("GET /api/experimental/job", "POST /api/experimental/job/cm_1/cancel"), requests.map { it.route })
            assertEquals(listOf("sessionID" to "ses_1", "descendants" to "true", "status" to "running"), requests[0].queryItems)
            assertTrue(requests[1].queryItems.isEmpty())
        }
    }

    @Test
    fun goalReadPostsTheSessionToTheGoalRPC() = runTest {
        var reply = """{"output":{"id":"g","objective":"Ship it","status":"complete","reason":"Done","rounds":0,"maxRounds":50,"boot":"b","updatedAt":7}}"""
        val fixture = WireFixture { Reply.Json(200, reply) }
        withFixture(fixture) {
            assertEquals(
                OpenCodeGoal(objective = "Ship it", status = OpenCodeGoal.Status.Complete, reason = "Done"),
                OpenCodeClient.liveValue.goal(fixture.server, "/work/repo", "ses_1"),
            )
            reply = """{"output":null}"""
            assertNull(OpenCodeClient.liveValue.goal(fixture.server, "/work/repo", "ses_1"))

            val request = fixture.requests.first()
            assertEquals("POST /api/rpc/opencode.goal/get", request.route)
            assertEquals(listOf("location[directory]" to "/work/repo"), request.queryItems)
            assertEquals(json("""{"input":{"sessionID":"ses_1"}}"""), request.json())
        }
    }

    @Test
    fun mentionsSearchFilesAndFoldersTogether() = runTest {
        val fixture = WireFixture { Reply.Json(200, """{"data":[{"path":"src/ui\\","type":"directory"},"src/ui/main.kt"]}""") }
        withFixture(fixture) {
            val paths = OpenCodeClient.liveValue.findMentionPaths(fixture.server, "C:/repo", "src", 10)
            assertEquals(listOf("C:/repo/src/ui/", "C:/repo/src/ui/main.kt"), paths.map { it.absolutePath })
            val request = fixture.requests.single()
            assertEquals("GET /api/fs/find", request.route)
            assertEquals(listOf("location[directory]" to "C:/repo", "query" to "src", "limit" to "10"), request.queryItems)

            OpenCodeClient.liveValue.findFiles(fixture.server, "/repo", "main.kt", 10)
            assertTrue(("type" to "file") in fixture.requests.last().queryItems)
        }
    }

    @Test
    fun defaultDirectoryReadsTheServersLocation() = runTest {
        val fixture = WireFixture { Reply.Json(200, """{"directory":"/root/work","project":{"id":"global","directory":"/root/work"}}""") }
        withFixture(fixture) {
            assertEquals("/root/work", OpenCodeClient.liveValue.defaultDirectory(fixture.server))
            assertEquals("GET /api/location", fixture.requests.single().route)
        }
        val failing = WireFixture { Reply.status(404) }
        withFixture(failing) {
            assertNull(OpenCodeClient.liveValue.defaultDirectory(failing.server))
        }
    }

    @Test
    fun generatePostsThePromptToTheSession() = runTest {
        val fixture = WireFixture { Reply.Json(200, """{"data":{"text":"Because the mock was stale.","tokens":{"input":9,"output":5},"cost":0.001}}""") }
        withFixture(fixture) {
            assertEquals("Because the mock was stale.", OpenCodeClient.liveValue.generate(fixture.server, "ses_1", OpenCodeGeneration("Why did it fail?")))

            val request = fixture.requests.single()
            assertEquals("POST /api/session/ses_1/generate", request.route)
            assertEquals(json("""{"prompt":"Why did it fail?"}"""), request.json())
        }
    }

    @Test
    fun generateSendsFilesAndSkillsAndKeepsAgentNamesInText() = runTest {
        val fixture = WireFixture { Reply.Json(200, """{"data":{"text":"A typo."}}""") }
        withFixture(fixture) {
            val image = OpenCodeOutgoingAttachment(data = byteArrayOf(1), mime = "image/png", name = "shot.png")
            val mentions = OpenCodeAutocompleteMentions(
                agents = listOf(OpenCodeAgentMention("explore")),
                skills = listOf(OpenCodeSkillMention("review")),
            )
            val prompt = OpenCodeGeneration("@review What did @explore miss?", listOf(image), mentions = mentions)
            assertEquals("A typo.", OpenCodeClient.liveValue.generate(fixture.server, "ses_1", prompt))

            val request = fixture.requests.single()
            assertEquals("POST /api/session/ses_1/generate", request.route)
            assertEquals(json("""{"prompt":"@review What did @explore miss?","files":[{"uri":"data:image/png;base64,AQ==","name":"shot.png"}],"skills":[{"id":"review"}]}"""), request.json())
        }
    }

    @Test
    fun shellDetailOutputAndStopUseTheShellRoutes() = runTest {
        val fixture = WireFixture { request ->
            when (request.method to request.path) {
                "GET" to "/api/shell/sh_1" ->
                    Reply.Json(200, """{"location":{"directory":"/a b"},"data":{"id":"sh_1","status":"exited","command":"bun test","cwd":"/a b","shell":"/bin/zsh","file":"/tmp/o","exit":1,"metadata":{"sessionID":"ses_1"},"time":{"started":1000,"completed":4000}}}""")
                "GET" to "/api/shell/sh_1/output" ->
                    Reply.Json(200, """{"location":{"directory":"/a b"},"data":{"output":"FAIL\n","cursor":105,"size":105,"truncated":false}}""")
                else -> Reply.Json(204, "")
            }
        }
        withFixture(fixture) {
            val shell = OpenCodeClient.liveValue.shell(fixture.server, "/a b", "sh_1")
            assertEquals(OpenCodeShell.Status.Exited, shell.status)
            assertEquals(1, shell.exitCode)
            assertEquals(Instant.ofEpochSecond(1), shell.startedAt)
            assertEquals(Instant.ofEpochSecond(4), shell.completedAt)
            val page = OpenCodeClient.liveValue.shellOutput(fixture.server, "/a b", "sh_1", 100, 65_536)
            assertEquals(OpenCodeShellOutputPage(output = "FAIL\n", cursor = 105, size = 105), page)
            OpenCodeClient.liveValue.stopShell(fixture.server, "/a b", "sh_1")
            OpenCodeClient.liveValue.moveToBackground(fixture.server, "ses_1")

            val requests = fixture.requests
            assertEquals(
                listOf("GET /api/shell/sh_1", "GET /api/shell/sh_1/output", "DELETE /api/shell/sh_1", "POST /api/session/ses_1/background"),
                requests.map { it.route },
            )
            assertEquals(
                listOf("location[directory]" to "/a b", "cursor" to "100", "limit" to "65536"),
                requests[1].queryItems,
            )
            assertEquals(listOf("location[directory]" to "/a b"), requests[2].queryItems)
        }
    }

    @Test
    fun serverEndpointReplacesPathQueryAndFragment() {
        val server = OpenCodeServer(url = "  https://host.example:4096/base?token=x#part \n", username = "u", password = "p")
        assertEquals("https://host.example:4096/api/event", server.endpoint("/api/event")?.toString())
        assertEquals(
            "https://host.example:4096/api/model?directory=/a%20b",
            server.endpoint("/api/model", listOf("directory" to "/a b"))?.toString(),
        )
        assertEquals("Basic " + Base64.getEncoder().encodeToString("u:p".toByteArray()), server.basicAuthorization)
        assertNull(OpenCodeServer(url = "https://host.example", username = "u", password = "").basicAuthorization)
        for (url in listOf("ftp://example.invalid", "https://", "not a url")) {
            assertNull(url, OpenCodeServer(url = url, username = "", password = "").endpoint("/api/event"))
        }
    }

    @Test
    fun imageRequestReadsProjectFilesThroughTheServer() {
        val server = OpenCodeServer(url = "https://host.example:4096", username = "u", password = "p")
        val file = server.imageRequest("/work/proj/shots/a b/ü 100%.png", "/work/proj")
        assertEquals(
            "https://host.example:4096/api/fs/read/shots/a%20b/%C3%BC%20100%25.png?location%5Bdirectory%5D=/work/proj",
            file?.url?.toString(),
        )
        assertEquals(server.basicAuthorization, file?.header("Authorization"))
        fun decodedPath(source: String) = server.imageRequest(source, "/work/proj")?.url?.let { "/" + it.pathSegments.joinToString("/") }
        assertEquals("/api/fs/read/a b.png", decodedPath("file:///work/proj/a%20b.png"))
        assertEquals("/api/fs/read/docs/x.png", decodedPath("sandbox:docs/x.png"))
        assertNull(server.imageRequest("/elsewhere/x.png", "/work/proj"))
        assertNull(server.imageRequest("x.png", null))

        val remote = server.imageRequest("https://cdn.example/x.png", null)
        assertEquals("https://cdn.example/x.png", remote?.url?.toString())
        assertNull(remote?.header("Authorization"))
    }

    @Test
    fun retryReadsAnOutsideMarkdownImageFromItsOwnFolderAgain() = runTest {
        withFixture(WireFixture { Reply.status(404) }) { fixture ->
            val client = OpenCodeClient.testValue
            val target = FileReadTarget("/elsewhere", "missing.png")
            repeat(2) {
                assertNull(client.markdownImage(fixture.server, "/work/proj", "/elsewhere/missing.png", target))
            }
            assertEquals(2, fixture.requests.size)
            for (request in fixture.requests) {
                assertEquals("GET /api/fs/read/missing.png", request.route)
                assertEquals(listOf("location[directory]" to "/elsewhere"), request.queryItems)
            }
        }
    }

    private fun voiceHandoff(instruction: String): String =
        "Voice delegation. The user is on a voice call with a voice agent, which hands their requests to you.\n" +
            "{\n  \"instruction\" : \"$instruction\",\n  \"transcript_delta\" : [\n\n  ]\n}"

    @Test
    fun assistantReplyStopsAtNextUserMessageSoSteersDoNotDuplicateFinalAnswer() = runTest {
        fun message(id: String, type: String, text: String?): String {
            val part = if (text == null) """{"type":"text"}""" else """{"type":"text","text":${Json.encodeToString(String.serializer(), text)}}"""
            return """{"id":"$id","type":"$type","time":{"created":1},"content":[$part]}"""
        }
        val body = """{"data":[""" + listOf(
            message("msg_a4", "assistant", "Final answer after typed steer."),
            message("msg_typed", "user", "Typed composer steer mid-run"),
            message("msg_a3", "assistant", null),
            message("msg_3", "user", voiceHandoff("Third voice request")),
            message("msg_a2", "assistant", "Interim answer for second request."),
            message("msg_2", "user", voiceHandoff("Second voice request")),
            message("msg_a1", "assistant", null),
            message("msg_1", "user", voiceHandoff("First voice request")),
        ).joinToString(",") + "]}"
        withFixture(WireFixture { Reply.Json(200, body) }) { fixture ->
            val first = OpenCodeClient.liveValue.assistantReply(fixture.server, "ses_1", "msg_1")
            val second = OpenCodeClient.liveValue.assistantReply(fixture.server, "ses_1", "msg_2")
            val third = OpenCodeClient.liveValue.assistantReply(fixture.server, "ses_1", "msg_3")

            assertNull("msg_1 had no text before the next voice delegation msg_2; must not steal msg_2's reply", first)
            assertEquals("Interim answer for second request.", second)
            assertEquals(
                "A typed composer steer mid-run must still return the final assistant reply for msg_3",
                "Final answer after typed steer.",
                third,
            )
        }
    }

    @Test
    fun waitForIdleRewaitsWhenWaitTimesOutWhileSessionRemainsActive() = runTest {
        val waitAttempts = AtomicInteger(0)
        val fixture = WireFixture { request ->
            when (request.method to request.path) {
                "POST" to "/api/experimental/session/ses_1/wait" ->
                    if (waitAttempts.incrementAndGet() < 3) Reply.Json(500, "{}") else Reply.Json(204, "")
                "GET" to "/api/session/active" -> Reply.Json(200, """{"data":{"ses_1":{"type":"busy"}}}""")
                else -> Reply.Json(404, "{}")
            }
        }
        withFixture(fixture) {
            withDependenciesSuspending({ this[Clock] = ImmediateClock() }) {
                OpenCodeClient.liveValue.waitForIdle(fixture.server, "ses_1")
            }
            assertEquals(3, waitAttempts.get())
        }
    }

    @Test
    fun waitForIdleDoesNotRetryClientErrorsAndBoundsFastActiveRetries() = runTest {
        val fourXXAttempts = AtomicInteger(0)
        val activeChecks = AtomicInteger(0)
        val nonRetryable = WireFixture { request ->
            when (request.method to request.path) {
                "POST" to "/api/experimental/session/ses_1/wait" -> {
                    fourXXAttempts.incrementAndGet()
                    Reply.Json(404, "{}")
                }
                "GET" to "/api/session/active" -> {
                    activeChecks.incrementAndGet()
                    Reply.Json(200, """{"data":{"ses_1":{"type":"busy"}}}""")
                }
                else -> Reply.Json(404, "{}")
            }
        }
        withFixture(nonRetryable) {
            expectClientError { OpenCodeClient.liveValue.waitForIdle(nonRetryable.server, "ses_1") }
            assertEquals("4xx (other than 408/429) must not retry", 1, fourXXAttempts.get())
            assertEquals(0, activeChecks.get())
        }

        val fastFailAttempts = AtomicInteger(0)
        val wedgedActiveChecks = AtomicInteger(0)
        val wedged = WireFixture { request ->
            when (request.method to request.path) {
                "POST" to "/api/experimental/session/ses_1/wait" -> {
                    fastFailAttempts.incrementAndGet()
                    Reply.Json(500, "{}")
                }
                "GET" to "/api/session/active" -> {
                    wedgedActiveChecks.incrementAndGet()
                    Reply.Json(200, """{"data":{"ses_1":{"type":"busy"}}}""")
                }
                else -> Reply.Json(404, "{}")
            }
        }
        withFixture(wedged) {
            expectClientError {
                withDependenciesSuspending({ this[Clock] = ImmediateClock() }) {
                    OpenCodeClient.liveValue.waitForIdle(wedged.server, "ses_1")
                }
            }
            assertEquals("Fast-failing /wait with active=true must terminate at the pass bound", 12, fastFailAttempts.get())
            assertEquals(11, wedgedActiveChecks.get())
        }
    }

    @Test
    fun waitForIdleReturnsImmediatelyWhenWaitFailsAndSessionIsNoLongerActive() = runTest {
        assertEquals(25.seconds, WAIT_POLL_TIMEOUT)
        val waitAttempts = AtomicInteger(0)
        val activeChecks = AtomicInteger(0)
        val fixture = WireFixture { request ->
            when (request.method to request.path) {
                "POST" to "/api/experimental/session/ses_1/wait" -> {
                    waitAttempts.incrementAndGet()
                    Reply.Json(502, "{}")
                }
                "GET" to "/api/session/active" -> {
                    activeChecks.incrementAndGet()
                    Reply.Json(200, """{"data":{}}""")
                }
                "GET" to "/api/session/ses_1/message" -> Reply.Json(
                    200,
                    """
                    {"data":[
                      {"id":"msg_a1","type":"assistant","time":{"created":2},"content":[{"type":"text","text":"Finished during the network blip."}]},
                      {"id":"msg_1","type":"user","time":{"created":1},"content":[{"type":"text","text":"Run the tests"}]}
                    ]}
                    """.trimIndent(),
                )
                else -> Reply.Json(404, "{}")
            }
        }
        withFixture(fixture) {
            withDependenciesSuspending({ this[Clock] = ImmediateClock() }) {
                OpenCodeClient.liveValue.waitForIdle(fixture.server, "ses_1")
                val reply = OpenCodeClient.liveValue.assistantReply(fixture.server, "ses_1", "msg_1")
                assertEquals("Finished during the network blip.", reply)
            }
            assertEquals(1, waitAttempts.get())
            assertEquals(1, activeChecks.get())
        }
    }

    private fun catalogModel(id: String, status: String, providerID: String = "acme", enabled: Boolean = true) =
        """{"id":"$id","modelID":"$id","providerID":"$providerID","name":"$id","enabled":$enabled,"status":"$status"}"""

    @Test fun modelCatalogListsEnabledModelsUnlessDeprecated() = runTest {
        val models = listOf(
            catalogModel("demo-active", "active"),
            catalogModel("demo-beta", "beta"),
            catalogModel("demo-alpha", "alpha"),
            catalogModel("demo-deprecated", "deprecated"),
            catalogModel("demo-disabled", "active", enabled = false),
            catalogModel("demo-disabled-beta", "beta", enabled = false),
        )
        val fixture = WireFixture { request ->
            if (request.route == "GET /api/model") Reply.Json(200, """{"data":[${models.joinToString(",")}]}""") else Reply.Json(404, "{}")
        }
        withFixture(fixture) {
            val catalog = OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/app")
            assertEquals(listOf("acme/demo-active", "acme/demo-beta", "acme/demo-alpha"), catalog.models.map { it.id })
        }
    }

    @Test fun modelCatalogOffersABetaDefaultBesideAnotherProvidersCopy() = runTest {
        val beta = catalogModel("demo-beta", "beta")
        val copy = catalogModel("acme/demo-beta", "active", providerID = "gateway")
        val fixture = WireFixture { request ->
            when (request.route) {
                "GET /api/model" -> Reply.Json(200, """{"data":[$copy,$beta]}""")
                "GET /api/model/default" -> Reply.Json(200, """{"data":$beta}""")
                "GET /api/config" -> Reply.Json(200, """[{"type":"document","info":{"model":"acme/demo-beta"}}]""")
                else -> Reply.Json(404, "{}")
            }
        }
        withFixture(fixture) {
            val catalog = OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/app")
            assertEquals(listOf("gateway/acme/demo-beta", "acme/demo-beta"), catalog.models.map { it.id })
            assertEquals(catalog.models[1], catalog.defaultModel)
            val expected = OpenCodeModelRef(id = "demo-beta", providerID = "acme")
            assertEquals(expected, catalog.newSessionModel(emptyMap(), listOf("gateway/acme/demo-beta")))
            assertEquals(expected, catalog.copy(configuredModel = null, defaultModel = null).newSessionModel(emptyMap(), listOf("acme/demo-beta")))
        }
    }

    @Test fun modelCatalogUsesServerProviderNames() = runTest {
        val model = """{"modelID":"gemini-4-neon","providerID":"opencode","name":"Gemini 4 Neon","enabled":true,"status":"active"}"""
        for ((name, expected) in listOf("Anomaly / OpenCode" to "Anomaly / OpenCode", "OpenCode Zen" to "OpenCode Zen", "opencode" to "opencode", " " to "opencode")) {
            val fixture = WireFixture { request ->
                when (request.route) {
                    "GET /api/model" -> Reply.Json(200, """{"data":[$model]}""")
                    "GET /api/model/default" -> Reply.Json(200, """{"data":$model}""")
                    "GET /api/provider" -> Reply.Json(200, """{"data":[{"id":"google","name":"Google"},{"id":"opencode","name":"$name"}]}""")
                    else -> Reply.Json(404, "{}")
                }
            }
            withFixture(fixture) {
                val catalog = OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/app")
                assertEquals(listOf(expected), catalog.models.map { it.providerTitle })
                assertEquals(expected, catalog.defaultModel?.providerTitle)
                assertEquals("opencode/gemini-4-neon", catalog.models.single().id)
            }
        }
    }

    @Test
    fun modelCatalogUsesLocationBootTimeout() = runTest {
        val fixture = WireFixture { request ->
            when (request.method to request.path) {
                "GET" to "/api/model" -> Reply.Json(
                    200,
                    """{"data":[{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active"}]}""",
                )
                "GET" to "/api/model/default" -> Reply.Json(
                    200,
                    """{"data":{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active"}}""",
                )
                // The last document naming a model wins, in either spelling.
                "GET" to "/api/config" -> Reply.Json(
                    200,
                    """[{"type":"document","info":{"model":{"providerID":"openai","model":"gpt-5"}}},{"type":"document","info":{"model":"openai/gpt-5.4#high"}},
                        {"type":"document","info":{}},{"type":"directory","path":"/work"}]""",
                )
                else -> Reply.Json(404, "{}")
            }
        }
        withFixture(fixture) {
            val catalog = OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/cold-boot")
            assertEquals(listOf("gpt-5.4"), catalog.models.map { it.modelID })
            assertEquals("gpt-5.4", catalog.defaultModel?.modelID)
            assertEquals(OpenCodeModelRef("gpt-5.4", "openai", "high"), catalog.configuredModel)
            assertEquals(listOf("GET /api/config", "GET /api/model", "GET /api/model/default", "GET /api/provider"), fixture.requests.map { it.route }.sorted())
            assertTrue(fixture.requests.all { it.queryValue("location[directory]") == "/work/cold-boot" })
            assertTrue(fixture.requests.all { it.timeoutInterval == LOCATION_BOOT_TIMEOUT.inWholeMilliseconds / 1000.0 })
        }
    }

    @Test
    fun connectTimeLocationReadsUseLocationBootTimeout() = runTest {
        val fixture = WireFixture { request ->
            when (request.route) {
                "GET /api/location" -> Reply.Json(200, """{"directory":"/work/cold-boot"}""")
                "GET /api/shell" -> Reply.Json(200, """{"data":[]}""")
                "POST /api/rpc/opencode.goal/get" -> Reply.Json(200, """{"output":null}""")
                else -> Reply.Json(404, "{}")
            }
        }
        withFixture(fixture) {
            assertEquals("/work/cold-boot", OpenCodeClient.liveValue.defaultDirectory(fixture.server))
            assertEquals(emptyList<Any>(), OpenCodeClient.liveValue.runningShells(fixture.server, "/work/cold-boot"))
            assertEquals(null, OpenCodeClient.liveValue.goal(fixture.server, "/work/cold-boot", "ses_1"))
            assertEquals(
                listOf("GET /api/location", "GET /api/shell", "POST /api/rpc/opencode.goal/get"),
                fixture.requests.map { it.route },
            )
            assertTrue(fixture.requests.all { it.timeoutInterval == LOCATION_BOOT_TIMEOUT.inWholeMilliseconds / 1000.0 })
        }
    }

    @Test fun homeAttentionAsksHotDirectoriesAtOnce() = runBlocking {
        val fixture = WireFixture { request ->
            if (request.queryValue("location[directory]") == "/booting") {
                Reply.Open(200, "")
            } else if (request.route == "GET /api/permission/request" || request.route == "GET /api/form") {
                Reply.Json(200, """{"data":[]}""")
            } else {
                Reply.Json(404, "{}")
            }
        }
        withFixture(fixture) {
            val held = launch(Dispatchers.Default) { OpenCodeClient.liveValue.homeAttention(fixture.server, emptyList(), listOf("/booting", "/ready")) }
            for (attempt in 0 until 500) {
                if (fixture.requests.count { it.queryValue("location[directory]") == "/ready" } >= 2) break
                delay(10)
            }
            held.cancel()
            assertEquals(2, fixture.requests.count { it.queryValue("location[directory]") == "/ready" })
        }
    }

    @Test fun modelCatalogReadsTheListAndDefaultTogether() = runBlocking {
        val fixture = WireFixture { request -> if (request.route == "GET /api/model") Reply.Open(200, "") else Reply.Json(200, "{}") }
        withFixture(fixture) {
            val held = launch(Dispatchers.Default) { OpenCodeClient.liveValue.modelCatalog(fixture.server, "/work/held") }
            for (attempt in 0 until 500) {
                if (fixture.requests.size >= 4) break
                delay(10)
            }
            held.cancel()
            assertEquals(setOf("GET /api/config", "GET /api/model", "GET /api/model/default", "GET /api/provider"), fixture.requests.map { it.route }.toSet())
        }

        val failing = WireFixture { request ->
            if (request.route == "GET /api/model") {
                Reply.Json(200, """{"data":[{"id":"gpt-5.4","modelID":"gpt-5.4","providerID":"openai","name":"GPT-5.4","enabled":true,"status":"active"}]}""")
            } else {
                Reply.Json(404, "{}")
            }
        }
        withFixture(failing) {
            val catalog = OpenCodeClient.liveValue.modelCatalog(failing.server, "/work/no-default")
            assertEquals(listOf("gpt-5.4"), catalog.models.map { it.modelID })
            assertEquals("openai", catalog.models.single().providerTitle)
            assertNull(catalog.defaultModel)
        }
    }

    /**
     * Plain HTTP reaches private networks and overlays only; the live guard refuses the rest as the
     * platform's cleartext refusal, before anything is sent.
     */
    @Test
    fun transportSecurityAllowsPrivateOverlays() {
        val allowed = listOf(
            "http://100.64.0.1:9", "http://100.96.0.1:9", "http://100.127.255.254:9",
            "http://[fc00::1]:9", "http://[fd7a:115c:a1e0::1]:9", "http://[fdff:ffff::1]:9",
            "http://peer.tailnet-0000.ts.net:9", "http://peer.netbird.cloud:9", "http://peer.netbird.selfhosted:9",
            "http://nas.home.arpa:9", "http://build.internal:9",
            // NSAllowsLocalNetworking itself: RFC 1918, loopback, unqualified and .local names.
            "http://10.0.2.2:4096", "http://192.168.1.20:4096", "http://172.31.7.134:4096", "http://127.0.0.1:4096",
            "http://my-mac:4096", "http://my-mac.local:4096",
        )
        val blocked = listOf(
            "http://100.63.255.254:9", "http://100.128.0.1:9", "http://8.8.8.8:9",
            "http://[fbff::1]:9", "http://[fe00::1]:9", "http://[2606:4700:4700::1111]:9",
            "http://opencode-ats-probe.example.com:9", "http://ts.net.example.com:9",
        )
        fun refused(address: String): Boolean {
            val client = okhttp3.OkHttpClient.Builder().addInterceptor(TransportSecurity.interceptor)
                .addInterceptor { chain ->
                    okhttp3.Response.Builder().request(chain.request()).protocol(okhttp3.Protocol.HTTP_1_1)
                        .code(204).message("").body(ByteArray(0).toResponseBody()).build()
                }
                .build()
            return try {
                client.newCall(okhttp3.Request.Builder().url(address).build()).execute().close()
                false
            } catch (error: java.net.UnknownServiceException) {
                error.message.orEmpty().startsWith("CLEARTEXT communication to ")
            }
        }
        for (address in allowed) assertTrue("should allow $address", !refused(address))
        for (address in blocked) assertTrue("should block $address", refused(address))
        assertTrue("HTTPS is never refused", !refused("https://8.8.8.8:9"))
    }

    @Test
    fun aResponseTooLargeToHoldIsAnError() = runBlocking {
        fun call(body: okhttp3.ResponseBody): okhttp3.Call {
            val client = okhttp3.OkHttpClient.Builder()
                .addInterceptor { chain ->
                    okhttp3.Response.Builder().request(chain.request()).protocol(okhttp3.Protocol.HTTP_1_1)
                        .code(200).message("").body(body).build()
                }
                .build()
            return client.newCall(okhttp3.Request.Builder().url("http://127.0.0.1:9/api/session/ses_1/message").build())
        }
        val tooLarge = "The server’s response is too large for this device."
        assertEquals(tooLarge, expectClientError { call(ByteArray(17).toResponseBody()).awaitResponse(maxBytes = 16) }.message)
        val streamed = okio.Buffer().write(ByteArray(17)).asResponseBody(contentLength = -1)
        assertEquals(tooLarge, expectClientError { call(streamed).awaitResponse(maxBytes = 16) }.message)
        assertEquals(16, call(ByteArray(16).toResponseBody()).awaitResponse(maxBytes = 16).body.size)
        assertEquals(tooLarge, expectClientError { decoded("{}".toByteArray()) { throw OutOfMemoryError() } }.message)
    }

    @Test
    fun serializerDecodingMapsFailuresLikeElementDecoding() = runTest {
        val body = """{"output":"caf\u00e9","cursor":5,"size":5,"extra":true}""".toByteArray()
        assertEquals(OpenCodeShellOutputPage("caf\u00e9", 5, 5), decodedAs<OpenCodeShellOutputPage>(body))

        val contract = OpenCodeClientError("The server response does not match the current OpenCode V2 contract.")
        for (bad in listOf("", "{", """{"output":"x"}""", """{"output":"x","cursor":"many","size":1}""", "[]")) {
            assertEquals(bad, contract, expectClientError { decodedAs<OpenCodeShellOutputPage>(bad.toByteArray()) })
        }
        assertEquals(
            "The page does not match the current OpenCode V2 contract.",
            expectClientError { decodedAs<OpenCodeShellOutputPage>("{}".toByteArray(), "page") }.message,
        )

        fun failing(error: Throwable) = object : KSerializer<String> by String.serializer() {
            override fun deserialize(decoder: Decoder): String = throw error
        }
        assertEquals(contract, expectClientError { decoded("\"x\"".toByteArray(), failing(IllegalStateException())) })
        assertEquals(
            "The server\u2019s response is too large for this device.",
            expectClientError { decoded("\"x\"".toByteArray(), failing(OutOfMemoryError())) }.message,
        )
    }

    @Test
    fun serializerDecodingReadsRawUtf8Bytes() {
        val text = "café ☕ 🚀"
        val bytes = "\"$text\"".encodeToByteArray()
        assertEquals(16, bytes.size)
        assertEquals(text, decoded(bytes, String.serializer()))

        val body = """{"output":"$text","cursor":14,"size":14}""".encodeToByteArray()
        assertEquals(OpenCodeShellOutputPage(text, 14, 14), decodedAs<OpenCodeShellOutputPage>(body))
    }

    @Test
    fun aMessageTooLargeToEncodeIsAnError() = runTest {
        val tooLarge = "This message is too large to send from this device."
        val pdf = OpenCodeOutgoingAttachment(data = ByteArray(17), mime = "application/pdf", name = "Big.pdf")
        val reference = OpenCodeOutgoingAttachment(data = ByteArray(17), mime = "image/jpeg", mediaHash = "abc")
        assertEquals(tooLarge, expectClientError { encodedPrompt(listOf(pdf), maxBytes = 16) { fail("encoded"); ByteArray(0) } }.message)
        assertEquals(tooLarge, expectClientError { encodedPrompt(emptyList(), maxBytes = 16) { throw OutOfMemoryError() } }.message)
        assertEquals(1, encodedPrompt(listOf(reference), maxBytes = 16) { ByteArray(1) }.size)
    }

    private fun transportOf(client: okhttp3.OkHttpClient) = OpenCodeTransport(client, client, client, client)

    @Test
    fun aDeadlineEndsACallThatKeepsTrickling() = runBlocking {
        MockWebServer().use { http ->
            http.enqueue(MockResponse().setBody("x".repeat(200)).throttleBody(1, 50, TimeUnit.MILLISECONDS))
            http.start()
            val server = OpenCodeServer(url = "http://127.0.0.1:${http.port}", username = "user", password = "secret")
            val started = System.nanoTime()
            val error = expectClientError {
                perform("/api/session", timeout = 5.seconds, retry = RetryPolicy.once, server = server, deadline = 300.milliseconds)
            }
            assertEquals(TransportFailure.TimedOut, error.transport)
            assertEquals(1, http.requestCount)
            assertTrue((System.nanoTime() - started) / 1_000_000 < 5_000)
        }
    }

    @Test
    fun aDeadlineSpansRetriesAndLeavesTheLinkAlone() = runBlocking {
        val budgets = mutableListOf<Long>()
        val client = okhttp3.OkHttpClient.Builder().addInterceptor { chain ->
            budgets += TimeUnit.NANOSECONDS.toMillis(chain.call().timeout().timeoutNanos())
            if (budgets.size == 1) {
                Thread.sleep(100)
                throw java.net.SocketException("reset")
            }
            Thread.sleep(budgets.last() + 20)
            throw java.io.InterruptedIOException("timeout")
        }.build()
        val server = OpenCodeServer(url = "http://127.0.0.1:9", username = "user", password = "secret")
        var failures = 0
        val link = ServerLinkClient.testValue.copy(requestFailed = { _, _, _ -> failures++ }, noteTimeout = { fail("The deadline is not a link timeout") })
        val retry = RetryPolicy(maxAttempts = 5, baseDelay = Duration.ZERO, maxDelay = Duration.ZERO, retryWindow = null)
        withDependenciesSuspending({ this[OpenCodeTransport] = transportOf(client); this[ServerLinkClient] = link; this[Clock] = ImmediateClock() }) {
            NetworkRetry.environment.withValue(RetryEnvironment.online()) {
                val error = expectClientError { perform("/api/session", retry = retry, server = server, deadline = 400.milliseconds) }
                assertEquals(TransportFailure.TimedOut, error.transport)
            }
            assertEquals(2, budgets.size)
            assertEquals("Only the reset counts against the link", 1, failures)
            assertTrue("$budgets", budgets[1] <= budgets[0] - 90)
            for (invalid in listOf(Duration.ZERO, (-1).seconds)) {
                assertTrue(runCatching { perform("/api/session", server = server, deadline = invalid) }.exceptionOrNull() is IllegalArgumentException)
            }
        }
    }

    @Test
    fun aRetryWaitThatOutlastsTheDeadlineTimesOutAtOnce() = runBlocking {
        var calls = 0
        var status: Int? = null
        val client = okhttp3.OkHttpClient.Builder().addInterceptor { chain ->
            calls++
            val code = status ?: throw java.net.SocketException("reset")
            okhttp3.Response.Builder().request(chain.request()).protocol(okhttp3.Protocol.HTTP_1_1)
                .code(code).message("").header("Retry-After", "30").body("".toResponseBody()).build()
        }.build()
        val server = OpenCodeServer(url = "http://127.0.0.1:9", username = "user", password = "secret")
        val clock = ImmediateClock()
        val slow = RetryPolicy(maxAttempts = 5, baseDelay = 60.seconds, maxDelay = 60.seconds, retryWindow = null)
        val quick = slow.copy(baseDelay = 1.seconds, maxDelay = 1.seconds)
        withDependenciesSuspending({ this[OpenCodeTransport] = transportOf(client); this[Clock] = clock }) {
            NetworkRetry.environment.withValue(RetryEnvironment.online()) {
                val backoff = expectClientError { perform("/api/session", retry = slow, server = server, deadline = 20.seconds) }
                assertEquals(TransportFailure.TimedOut, backoff.transport)
                assertEquals(1, calls)

                status = 503
                val retryAfter = expectClientError { perform("/api/session", retry = quick, server = server, deadline = 20.seconds) }
                assertEquals(TransportFailure.TimedOut, retryAfter.transport)
                assertEquals(2, calls)
                assertEquals("No wait was started", Duration.ZERO, clock.now())

                val unbounded = expectClientError { perform("/api/session", retry = quick.copy(maxAttempts = 2), server = server) }
                assertEquals(503, unbounded.statusCode)
                assertEquals(30.seconds, clock.now())
            }
            val offline = RetryEnvironment(random = { 0.5 }, isOffline = { true }, networkAvailable = { kotlinx.coroutines.awaitCancellation() })
            NetworkRetry.environment.withValue(offline) {
                val before = clock.now()
                val error = expectClientError { perform("/api/session", retry = quick.copy(retryWindow = 300.seconds), server = server, deadline = 20.seconds) }
                assertEquals(TransportFailure.TimedOut, error.transport)
                assertTrue("${clock.now() - before}", clock.now() - before in 1.seconds..20.seconds)
            }
        }
    }

    @Test
    fun onlyHistoryPagesCarryADeadline() = runBlocking {
        val deadlines = mutableListOf<Long>()
        val client = okhttp3.OkHttpClient.Builder().addInterceptor { chain ->
            deadlines += Math.round(chain.call().timeout().timeoutNanos() / 1e9)
            okhttp3.Response.Builder().request(chain.request()).protocol(okhttp3.Protocol.HTTP_1_1)
                .code(200).message("").body("""{"data":[]}""".toResponseBody()).build()
        }.build()
        val server = OpenCodeServer(url = "http://127.0.0.1:9", username = "user", password = "secret")
        withDependenciesSuspending({ this[OpenCodeTransport] = transportOf(client) }) {
            requestHistoryPage(server, "ses_1", "c1")
            requestTranscript(server, "ses_1", 30)
        }
        assertEquals(listOf(120L, 0L), deadlines)
    }
    private class EndlessBody(private val size: Long) : okio.Source {
        var read = 0L
        private val chunk = ByteArray(8192)

        override fun read(sink: okio.Buffer, byteCount: Long): Long {
            if (read == size) return -1
            val count = minOf(size - read, byteCount, chunk.size.toLong())
            sink.write(chunk, 0, count.toInt())
            read += count
            return count
        }

        override fun timeout(): okio.Timeout = okio.Timeout.NONE
        override fun close() {}
    }

    private suspend fun <T> serving(body: EndlessBody, declared: Long = -1, block: suspend (OpenCodeServer) -> T): T {
        val client = okhttp3.OkHttpClient.Builder().addInterceptor { chain ->
            okhttp3.Response.Builder().request(chain.request()).protocol(okhttp3.Protocol.HTTP_1_1)
                .code(200).message("").body(body.buffer().asResponseBody(contentLength = declared)).build()
        }.build()
        return withDependenciesSuspending({ this[OpenCodeTransport] = transportOf(client) }) {
            block(OpenCodeServer(url = "http://127.0.0.1:9", username = "user", password = "secret"))
        }
    }

    /** Okio fills whole 8 KiB segments. */
    private fun assertStoppedAtCap(cap: Long, read: Long) = assertTrue("read $read", read in cap + 1..cap + 8192)

    @Test
    fun mediaAndMarkdownImagesStopReadingPast25MiB() = runBlocking {
        val cap = 25L * 1024 * 1024
        val hash = "a".repeat(64)

        val media = EndlessBody(cap * 4)
        val error = expectClientError { serving(media) { MediaReferenceFetch.live(it, hash) } }
        assertEquals("The server\u2019s response is too large for this device.", error.message)
        assertStoppedAtCap(cap, media.read)

        val image = EndlessBody(cap * 4)
        assertNull(serving(image) { requestMarkdownImage(it, "/work", "a.png", null, MarkdownImageCache()) })
        assertStoppedAtCap(cap, image.read)

        val declared = EndlessBody(cap * 4)
        assertNull(serving(declared, cap * 4) { requestMarkdownImage(it, "/work", "a.png", null, MarkdownImageCache()) })
        assertEquals(0L, declared.read)

        assertEquals(cap, serving(EndlessBody(cap)) { MediaReferenceFetch.live(it, hash) }.data.size.toLong())
    }
    @Test
    fun transcriptionPostsBase64AudioOnceAndDecodesText() = runTest {
        withFixture(WireFixture { Reply.Json(200, """{"data":{"text":"hello"}}""") }) { fixture ->
            val request = TranscriptionRequest(
                model = OpenCodeModelRef(id = "whisper-1", providerID = "openai"),
                audio = byteArrayOf(1, 2, 3, 4),
            )
            val text = OpenCodeClient.liveValue.transcribe(fixture.server, request)
            assertEquals("hello", text)
            assertEquals(1, fixture.requests.size)
            val sent = fixture.requests.single()
            assertEquals("POST /api/experimental/generate/transcription", sent.route)
            assertTrue(sent.queryItems.isEmpty())
            assertEquals(120.0, sent.timeoutInterval, 0.0)
            val body = sent.json()
            val model = body.getValue("model").jsonObject
            assertEquals("whisper-1", model.getValue("id").jsonPrimitive.content)
            assertEquals("openai", model.getValue("providerID").jsonPrimitive.content)
            assertFalse("variant" in model)
            assertFalse("language" in body)
            assertFalse("prompt" in body)
            val audio = body.getValue("audio").jsonObject
            assertEquals("AQIDBA==", audio.getValue("data").jsonPrimitive.content)
            assertEquals("audio/wav", audio.getValue("mime").jsonPrimitive.content)
        }
    }

    @Test
    fun transcriptionErrorsMapByStatusAndTagWithoutRetrying() = runTest {
        withFixture(WireFixture { Reply.Json(404, "<html>not found</html>") }) { fixture ->
            val error = expectClientError {
                OpenCodeClient.liveValue.transcribe(fixture.server, TranscriptionRequest(OpenCodeModelRef("m", "p"), byteArrayOf(1)))
            }
            assertEquals(404, error.statusCode)
            assertTrue(error.isUnsupported)
            assertEquals("This server needs a newer OpenCode for remote dictation.", error.message)
            assertEquals(1, fixture.requests.size)
        }
        withFixture(
            WireFixture {
                Reply.Json(404, """{"_tag":"ModelNotFoundError","providerID":"p","modelID":"m","message":"Model is not enabled"}""")
            },
        ) { fixture ->
            val error = expectClientError {
                OpenCodeClient.liveValue.transcribe(fixture.server, TranscriptionRequest(OpenCodeModelRef("m", "p"), byteArrayOf(1)))
            }
            assertEquals(404, error.statusCode)
            assertFalse(error.isUnsupported)
            assertEquals("The selected transcription model isn’t available. Choose another model in Settings.", error.message)
            assertEquals(1, fixture.requests.size)
        }
        withFixture(
            WireFixture {
                Reply.Json(422, """{"_tag":"UnsupportedModelError","providerID":"p","modelID":"m","capability":"transcription","message":"Chat model lacks audio input"}""")
            },
        ) { fixture ->
            val error = expectClientError {
                OpenCodeClient.liveValue.transcribe(fixture.server, TranscriptionRequest(OpenCodeModelRef("m", "p"), byteArrayOf(1)))
            }
            assertEquals(422, error.statusCode)
            assertFalse(error.isUnsupported)
            assertEquals("This model can’t be used for remote dictation. Choose another model in Settings, or update OpenCode.", error.message)
            assertEquals(1, fixture.requests.size)
        }
        withFixture(
            WireFixture {
                Reply.Json(
                    502,
                    """{"_tag":"ProviderRequestError","providerID":"p","reason":"overloaded","message":"Provider overloaded"}""",
                    headers = mapOf("Retry-After" to "7"),
                )
            },
        ) { fixture ->
            val error = expectClientError {
                OpenCodeClient.liveValue.transcribe(fixture.server, TranscriptionRequest(OpenCodeModelRef("m", "p"), byteArrayOf(1)))
            }
            assertEquals(502, error.statusCode)
            assertEquals(7.0, error.retryAfter ?: 0.0, 0.0)
            assertEquals("Provider overloaded", error.message)
            assertEquals(1, fixture.requests.size)
        }
        withFixture(WireFixture { Reply.Json(200, """{"data":{"text":"unused"}}""") }) { fixture ->
            val error = expectClientError {
                OpenCodeClient.liveValue.transcribe(fixture.server, TranscriptionRequest(OpenCodeModelRef("m", "p"), ByteArray(0)))
            }
            assertEquals(400, error.statusCode)
            assertEquals("No speech was recorded.", error.message)
            assertTrue(fixture.requests.isEmpty())
        }
    }

    @Test
    fun transcriptionModelsReadsTypesAndDeduplicates() = runTest {
        val modelBody = """
            {"data":[
              {"id":"beta-asr","modelID":"beta-asr","providerID":"provA","name":"Beta ASR","type":"transcription","enabled":true,"status":"beta","capabilities":{"input":["audio"]}},
              {"id":"whisper-x","modelID":"whisper-x-api","providerID":"provA","name":"Whisper X","type":"transcription","enabled":true,"status":"active","package":"@opencode/ai/providers/openai","capabilities":{"input":["audio"]}},
              {"id":"dual-model","modelID":"dual-model","providerID":"provA","name":"Dual Model","type":"chat","enabled":true,"status":"active","capabilities":{"input":["text","audio"]},"variants":[{"id":"high"}]},
              {"id":"dual-model","modelID":"dual-model","providerID":"provA","name":"Dual Model","type":"transcription","enabled":true,"status":"active","capabilities":{"input":["audio"]}},
              {"id":"old-asr","modelID":"old-asr","providerID":"provA","name":"Old ASR","type":"transcription","enabled":true,"status":"deprecated"},
              {"id":"off-asr","modelID":"off-asr","providerID":"provA","name":"Off ASR","type":"transcription","enabled":false,"status":"active"},
              {"id":"text-chat","modelID":"text-chat","providerID":"provA","name":"Text Chat","type":"chat","enabled":true,"status":"active","capabilities":{"input":["text"]}},
              {"id":"chat-audio","modelID":"chat-audio","providerID":"provB","name":"Audio Chat","type":"chat","enabled":true,"status":"active","capabilities":{"input":["text","audio/webm"]},"variants":[{"id":"high"},{"id":"default"},{"id":"low"}]}
            ]}
        """.trimIndent()
        withFixture(
            WireFixture { request ->
                when (request.route) {
                    "GET /api/model" -> Reply.Json(200, modelBody)
                    "GET /api/provider" -> Reply.Json(200, """{"data":[{"id":"provA","name":"Alpha Provider"},{"id":"provB","name":"Beta Provider"}]}""")
                    else -> Reply.status(404)
                }
            },
        ) { fixture ->
            val models = OpenCodeClient.liveValue.transcriptionModels(fixture.server, null)
            val modelRequest = fixture.requests.first { it.path == "/api/model" }
            assertEquals(
                listOf("transcription", "chat"),
                modelRequest.queryItems.filter { it.first == "types" }.map { it.second },
            )
            assertEquals(
                listOf("provA/beta-asr", "provA/dual-model", "provA/whisper-x", "provB/chat-audio"),
                models.map { it.model.id },
            )
            val dual = models.first { it.model.modelID == "dual-model" }
            assertTrue(dual.isDedicated)
            assertEquals(4, models.map { it.model.id }.toSet().size)
            val whisper = models.first { it.model.modelID == "whisper-x-api" }
            assertEquals("whisper-x", whisper.model.key)
            assertEquals("whisper-x", whisper.model.ref.id)
            assertTrue("audio" in whisper.model.inputs)
            val audioChat = models.first { it.model.modelID == "chat-audio" }
            assertFalse(audioChat.isDedicated)
            assertEquals(listOf("high", "low"), audioChat.model.variants)
            assertEquals("low", audioChat.defaultPickedVariant)
            assertEquals("Alpha Provider", whisper.model.providerTitle)
        }
    }

    @Test
    fun transcriptionResolutionAndSettingsStorage() = runTest {
        val helium = TranscriptionModel(
            model = OpenCodeModel(
                modelID = "gemini-helium-api",
                providerID = "opencode",
                name = "Gemini Helium",
                catalogID = "gemini-helium",
                variants = listOf("high", "low"),
            ),
            isDedicated = false,
        )
        val models = listOf(helium)
        assertEquals(helium, models.findModel(OpenCodeModelRef("gemini-helium-api", "opencode")))
        assertEquals(helium, models.findModel(OpenCodeModelRef("gemini-helium", "opencode")))

        val local = resolveTranscription(
            TranscriptionSettings(model = OpenCodeModelRef("loc", "p", "high"), language = " fr ", prompt = " local "),
            models,
        )
        assertEquals(ResolvedTranscription.Source.Local, local.source)
        assertEquals(OpenCodeModelRef("loc", "p", "high"), local.model)
        assertEquals("fr", local.language)
        assertEquals("local", local.prompt)

        val fallback = resolveTranscription(TranscriptionSettings(language = "  "), models)
        assertEquals(ResolvedTranscription.Source.Fallback, fallback.source)
        assertEquals(OpenCodeModelRef("gemini-helium", "opencode", "low"), fallback.model)
        assertNull(fallback.language)
        assertNull(fallback.prompt)

        val none = resolveTranscription(TranscriptionSettings(), emptyList())
        assertEquals(ResolvedTranscription.Source.None, none.source)
        assertNull(none.model)

        assertTrue(TranscriptionSettings(language = " ").isEmpty)
        val saved = TranscriptionSettings(model = OpenCodeModelRef("m", "p", "low"), language = "en", prompt = "vocab")
        assertFalse(saved.isEmpty)
        val store = SharedStore.inMemory()
        store.reference(TranscriptionSettings.byServer).set(mapOf("server-1" to saved))
        assertEquals(mapOf("server-1" to saved), store.reference(TranscriptionSettings.byServer).value)

        val reqA = TranscriptionRequest(OpenCodeModelRef("m", "p"), byteArrayOf(1, 2), prompt = "secret terms")
        val reqB = TranscriptionRequest(OpenCodeModelRef("m", "p"), byteArrayOf(1, 2), prompt = "secret terms")
        assertEquals(reqA, reqB)
        assertEquals(reqA.hashCode(), reqB.hashCode())
        assertFalse("secret terms" in reqA.toString())
        assertTrue("audioBytes=2" in reqA.toString())
    }

    @Test
    fun transcriptionSupportProbesOpenAPIRoute() = runTest {
        withFixture(WireFixture { Reply.Json(200, """{"paths":{"/api/experimental/generate/transcription":{"post":{}}}}""") }) { fixture ->
            assertEquals(TranscriptionSupport.Supported, OpenCodeClient.liveValue.transcriptionSupport(fixture.server))
            val request = fixture.requests.single()
            assertEquals("GET /openapi.json", request.route)
            assertEquals(10.0, request.timeoutInterval, 0.0)
        }
        withFixture(WireFixture { Reply.Json(200, """{"paths":{}}""") }) { fixture ->
            assertEquals(TranscriptionSupport.Unsupported, OpenCodeClient.liveValue.transcriptionSupport(fixture.server))
        }
        withFixture(WireFixture { Reply.status(404) }) { fixture ->
            assertEquals(TranscriptionSupport.Unsupported, OpenCodeClient.liveValue.transcriptionSupport(fixture.server))
        }
        withFixture(WireFixture { Reply.status(500) }) { fixture ->
            assertEquals(TranscriptionSupport.Unknown, OpenCodeClient.liveValue.transcriptionSupport(fixture.server))
        }
        assertEquals(TranscriptionSupport.Unknown, parseTranscriptionSupport("<html>not openapi</html>".encodeToByteArray()))
        assertEquals(TranscriptionSupport.Unknown, parseTranscriptionSupport("{}".encodeToByteArray()))
    }

    @Test
    fun terminalsListAndANewOneTakesTheLowestFreeNumberInTheSessionsFolder() = runTest {
        val info = """{"id":"pty_9","title":"Terminal 2","cwd":"/a b","foregroundProcess":null,"size":{"cols":80,"rows":24},"output":{"head":0,"tail":0},"status":"running"}"""
        val fixture = WireFixture { request ->
            when (request.method) {
                "GET" -> Reply.Json(
                    200,
                    """{"data":[{"id":"pty_1","title":"Terminal 1","cwd":"/a b","foregroundProcess":"vim","size":{"cols":80,"rows":24},"output":{"head":0,"tail":12}},{"id":"pty_3","title":"Terminal 3","cwd":"/","size":{"cols":80,"rows":24},"output":{"head":0,"tail":0}}]}""",
                )
                else -> Reply.Json(200, """{"data":$info}""")
            }
        }
        withFixture(fixture) {
            val terminals = OpenCodeClient.liveValue.listTerminals(fixture.server, "ses_1")
            assertEquals(
                listOf(SessionTerminal("pty_1", "Terminal 1", "vim", "/a b"), SessionTerminal("pty_3", "Terminal 3", null, "/")),
                terminals,
            )
            val created = OpenCodeClient.liveValue.createTerminal(fixture.server, "ses_1", "/a b", terminals)
            assertEquals(SessionTerminal("pty_9", "Terminal 2", null, "/a b"), created)

            val requests = fixture.requests
            assertEquals("/api/experimental/session/ses_1/terminal", requests[0].path)
            assertEquals(listOf("GET", "POST"), requests.map { it.method })
            assertEquals(json("""{"args":[],"cwd":"/a b","title":"Terminal 2","env":{}}"""), requests[1].json())
            assertEquals("Basic dXNlcjpzZWNyZXQ=", requests[1].header("Authorization"))
        }
    }

    @Test
    fun removingATerminalThatIsAlreadyGoneSucceeds() = runTest {
        val fixture = WireFixture { request -> if (request.path.endsWith("pty_1")) Reply.status(204) else Reply.Json(404, "") }
        withFixture(fixture) {
            OpenCodeClient.liveValue.removeTerminal(fixture.server, "pty_1")
            OpenCodeClient.liveValue.removeTerminal(fixture.server, "pty_2")
            assertEquals(
                listOf("DELETE /api/experimental/persistent-pty/pty_1", "DELETE /api/experimental/persistent-pty/pty_2"),
                fixture.requests.map { it.route },
            )
        }
    }

    @Test
    fun terminalSupportIsUnknownUntilTheHealthCheckReadsTheCapability() = runTest {
        val fixture = WireFixture { Reply.Json(200, """{"version":"2","pid":1,"capabilities":{"persistentPty":true}}""") }
        withFixture(fixture) {
            assertNull(fixture.server.supportsTerminal())
            OpenCodeClient.liveValue.health(fixture.server)
            assertEquals(true, fixture.server.supportsTerminal())
            assertTrue(OpenCodeClient.liveValue.persistentPty(fixture.server))
        }
        val older = WireFixture { Reply.Json(200, """{"version":"1","pid":1}""") }
        withFixture(older) {
            assertFalse(OpenCodeClient.liveValue.persistentPty(older.server))
            assertEquals(false, older.server.supportsTerminal())
        }
        val down = WireFixture { Reply.Json(500, "") }
        withFixture(down) {
            expectClientError { OpenCodeClient.liveValue.persistentPty(down.server) }
        }
    }

    @Test
    fun aTerminalWhoseSnapshotIsGoneFailsWithoutOpeningASocket() = runTest {
        val fixture = WireFixture { Reply.Json(404, "") }
        withFixture(fixture) {
            val events = OpenCodeClient.liveValue.connectTerminal(fixture.server, "pty_1").toList()
            assertEquals(listOf<TerminalEvent>(TerminalEvent.Failed(TerminalFailure.Unavailable)), events)
            assertEquals(listOf("GET /api/experimental/persistent-pty/pty_1/snapshot"), fixture.requests.map { it.route })
        }
    }

    @Test
    fun terminalSocketAttachesAsAnAuthorizedObserverFromTheCursor() {
        val server = OpenCodeServer(url = "https://box.example", username = "user", password = "secret")
        val request = terminalSocketRequest(server, "pty_1", cursor = 42, attachmentID = "att")!!
        assertEquals("/api/experimental/persistent-pty/pty_1/connect", request.url.encodedPath)
        assertEquals("42", request.url.queryParameter("cursor"))
        assertEquals("observer", request.url.queryParameter("role"))
        assertEquals("1", request.url.queryParameter("input_protocol"))
        assertEquals("att", request.url.queryParameter("attachment_id"))
        assertNull(request.url.queryParameter("takeover"))
        assertEquals("Basic dXNlcjpzZWNyZXQ=", request.header("Authorization"))
    }

    @Test
    fun terminalFramesCarryTypeSizeAndUtf8Input() {
        assertEquals(listOf(0, 0, 80, 0, 24), terminalFrame(80, 24, null)!!.map { it.toInt() and 0xff })
        assertEquals(listOf(1, 1, 44, 0x01, 0x00, 'l'.code, 0xc3, 0xa9), terminalFrame(300, 256, "lé")!!.map { it.toInt() and 0xff })
        assertNull(terminalFrame(0, 24, null))
        assertNull(terminalFrame(80, 65536, "x"))
    }

    @Test
    fun terminalMessagesDecodeToEvents() {
        val connection = object : TerminalConnection {
            override fun send(cols: Int, rows: Int, input: String?) = true
        }
        fun decode(text: String) = decodeTerminalMessage(text, "me", connection)

        assertEquals(
            TerminalEvent.Attached(connection, 120, 40),
            decode("""{"type":"attached","attachmentID":"me","inputProtocol":1,"role":"observer","generation":3,"info":{"size":{"cols":120,"rows":40}},"replay":{}}"""),
        )
        assertEquals(
            TerminalEvent.Failed(TerminalFailure.Disconnected),
            decode("""{"type":"attached","attachmentID":"me","inputProtocol":0,"role":"observer","info":{"size":{"cols":1,"rows":1}}}"""),
        )
        assertEquals(TerminalEvent.Ready, decode("""{"type":"replay_complete","endOffset":9}"""))
        val resized = decode("""{"type":"resized","cols":100,"rows":30,"generation":4,"checkpoint":"${Base64.getEncoder().encodeToString("hi".toByteArray())}"}""")
        assertTrue(resized is TerminalEvent.Checkpoint)
        resized as TerminalEvent.Checkpoint
        assertEquals(listOf(100, 30), listOf(resized.cols, resized.rows))
        assertEquals("hi", resized.data.decodeToString())
        assertEquals(TerminalEvent.ControlChanged(true), decode("""{"type":"controller_changed","attachmentID":"me","generation":5}"""))
        assertEquals(TerminalEvent.ControlChanged(false), decode("""{"type":"controller_changed","generation":6}"""))
        assertEquals(TerminalEvent.Ended, decode("""{"type":"exited","exitCode":2,"finalOffset":10}"""))
        assertNull(decode("""{"type":"keepalive"}"""))
        assertNull(decode("not json"))
        assertEquals(TerminalEvent.Failed(TerminalFailure.Disconnected), terminalClosed(1000))
        assertEquals(TerminalEvent.Failed(TerminalFailure.Unavailable), terminalClosed(4404))
        assertEquals(TerminalEvent.Failed(TerminalFailure.Disconnected), terminalClosed(1006))
        assertEquals(TerminalFailure.Disconnected, terminalFailure(401))
        assertEquals(TerminalFailure.Disconnected, terminalFailure(503))
    }
}
