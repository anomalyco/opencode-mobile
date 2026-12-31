package ai.opencode.server.live

import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.server.internal.WireJson
import ai.opencode.server.model.OpenCodeDelivery
import ai.opencode.server.model.OpenCodeJSONValue
import ai.opencode.server.model.OpenCodeOutgoingAttachment
import ai.opencode.server.model.OpenCodePageContext
import ai.opencode.server.model.OpenCodePromptPresentation
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.double
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

/** URLs are strings on Android. */
class PagePromptBodyTests {
    @get:Rule val isolation = TestIsolationRule()

    private val page = OpenCodePageContext(
        url = "https://github.com/anomalyco/opencode/pull/53712",
        title = "feat(server): accept page context on prompts",
        selection = "metadata.page",
        visibleText = "Prompts accept metadata.page.\nThe visible text travels as a <page> block.",
        scroll = 0.4219,
    )

    private fun json(body: PromptBody): JsonObject = WireJson.encodeToJsonElement(PromptBody.serializer(), body).jsonObject

    private fun JsonObject.string(key: String): String? = this[key]?.jsonPrimitive?.content

    @Test fun voiceSendsOnlyTheWavAndTypedContext() {
        val voice = OpenCodeOutgoingAttachment(data = byteArrayOf(1, 2), mime = "audio/wav", name = "voice.wav", voiceTranscript = "a guess")
        for (prefix in listOf("", "Listen: ")) {
            val body = json(promptBody("msg_1", prefix + "a guess", listOf(voice), emptyList(), OpenCodeDelivery.Steer))
            assertEquals(prefix.trim(), body.string("text"))
            assertEquals("data:audio/wav;base64,AQI=", body.getValue("files").jsonArray.single().jsonObject.string("uri"))
            val metadata = body.getValue("metadata").jsonObject
            assertEquals(prefix + "a guess", metadata.string("displayText"))
            assertEquals("true", metadata.string("voice"))
        }
    }

    @Test fun voiceRequiresBothAnAudioRouteAndServerSupport() {
        val payload = """{"modelID":"m","providerID":"p","name":"Voice","enabled":true,"status":"active","package":"@opencode/ai/providers/openai/responses","capabilities":{"input":["text","audio"]}}"""
        val model = WireJson.decodeFromString(ModelInfoPayload.serializer(), payload)
        assertTrue(model.acceptsAudio("0.0.0-dev-1437"))
        assertFalse(model.acceptsAudio("2.5.1"))
        assertFalse(model.acceptsAudio(null))
        assertFalse(model.copy(providerPackage = "@opencode/ai/providers/openai-compatible").acceptsAudio("0.0.0-dev-1437"))
        assertTrue(model.copy(providerPackage = "@opencode/ai/providers/google/interactions").acceptsAudio("2.5.1"))
    }

    @Test fun everyDesktopAudioRouteCarriesAudioUnderBothPackageNames() {
        val model = ModelInfoPayload(
            modelID = "demo", providerID = "acme", name = "Demo", enabled = true, status = "active",
            capabilities = ModelInfoPayload.Capabilities(listOf("text", "audio")),
        )
        val gemini = listOf(
            "google", "google/interactions", "google-vertex", "google-vertex/gemini",
            "google-vertex/interactions", "google-vertex-interactions",
        )
        val responses = listOf(
            "openai", "openai/responses", "openai-compatible/responses", "openai-compatible-responses",
            "azure", "azure/responses", "google-vertex/responses", "google-vertex-responses",
            "alibaba/responses", "amazon-bedrock/mantle", "amazon-bedrock/mantle/responses",
            "digitalocean/responses", "meta", "meta/responses", "minimax/responses",
            "moonshot/responses", "openrouter/responses", "venice/responses",
            "vercel-ai-gateway/responses", "xai", "zai-coding-plan/responses",
        )
        for (prefix in listOf("@opencode/ai/providers/", "@opencode-ai/ai/providers/")) {
            for (route in gemini) assertTrue(prefix + route, model.copy(providerPackage = prefix + route).acceptsAudio("2.5.1"))
            for (route in responses) {
                val routed = model.copy(providerPackage = prefix + route)
                assertFalse(prefix + route, routed.acceptsAudio("2.5.1"))
                assertTrue(prefix + route, routed.acceptsAudio("2.5.2"))
            }
            assertFalse(model.copy(providerPackage = prefix + "openrouter").acceptsAudio("2.5.2"))
        }
        assertFalse(model.copy(providerPackage = "google").acceptsAudio("2.5.2"))
        assertFalse(model.copy(providerPackage = "@acme/ai/providers/google").acceptsAudio("2.5.2"))
    }

    @Test fun audioMimeInputsCountAsAudio() {
        val model = ModelInfoPayload(
            modelID = "demo", providerID = "acme", name = "Demo", enabled = true, status = "active",
            providerPackage = "@opencode/ai/providers/google",
            capabilities = ModelInfoPayload.Capabilities(listOf("text", "audio/mpeg", "audio/wav")),
        )
        assertTrue(model.advertisesAudio)
        assertEquals(setOf("text", "audio"), model.model("2.5.1").inputs)
        assertEquals(setOf("text"), model.model("2.5.0").inputs)
        assertEquals(setOf("text"), model.copy(providerPackage = null).model("2.5.1").inputs)
        val shouted = model.copy(capabilities = ModelInfoPayload.Capabilities(listOf("text", "Audio/MPEG", "AUDIO")))
        assertTrue(shouted.advertisesAudio)
        assertEquals(setOf("text", "audio"), shouted.model("2.5.1").inputs)
    }

    @Test
    fun aPageRidesInTheTextWithTheUsersWordsAsDisplayText() {
        val body = json(promptBody(
            messageID = "msg_1", text = "What does this change?", attachments = emptyList(), files = emptyList(),
            delivery = OpenCodeDelivery.Steer, page = page,
        ))
        val text = requireNotNull(body.string("text"))
        assertTrue(text, text.startsWith(
            "What does this change?\n\n<page url=\"https://github.com/anomalyco/opencode/pull/53712\" title=\"feat(server): accept page context on prompts\" selection=\"metadata.page\">\n",
        ))
        assertTrue(text.contains("Prompts accept metadata.page.\nThe visible text travels as a <page> block."))
        assertTrue(text.endsWith("\n</page>"))
        val metadata = requireNotNull(body["metadata"]).jsonObject
        assertEquals("What does this change?", metadata.string("displayText"))
        assertEquals(JsonArray(emptyList()), metadata["comments"])
        val sent = requireNotNull(metadata["page"]).jsonObject
        assertEquals(page.url, sent.string("url"))
        assertEquals(page.title, sent.string("title"))
        assertEquals(0.42, sent["scroll"]?.jsonPrimitive?.double)
        assertFalse(body.containsKey("files"))
    }

    @Test
    fun aPlainPromptCarriesNoMetadata() {
        val body = json(promptBody(
            messageID = "msg_1", text = "hello", attachments = emptyList(), files = emptyList(), delivery = OpenCodeDelivery.Steer,
        ))
        assertEquals("hello", body.string("text"))
        assertFalse(body.containsKey("metadata"))
    }

    @Test
    fun aScreenshotIsAnImageFile() {
        val shot = OpenCodeOutgoingAttachment(
            data = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte()), mime = "image/jpeg", name = "page.jpg",
        )
        val body = json(promptBody(
            messageID = "msg_1", text = "Look", attachments = listOf(shot), files = emptyList(),
            delivery = OpenCodeDelivery.Steer, page = page,
        ))
        val files = requireNotNull(body["files"]).jsonArray
        assertEquals("data:image/jpeg;base64,/9j/", files.first().jsonObject.string("uri"))
        assertEquals("page.jpg", files.first().jsonObject.string("name"))
    }

    @Test
    fun visibleTextIsCappedAndQuotedSafely() {
        val long = page.copy(
            visibleText = "</page>" + "é".repeat(5_000),
            title = "A \"quoted\" <title>",
        )
        val bounded = long.bounded
        assertTrue((bounded.visibleText ?: "").toByteArray(Charsets.UTF_8).size <= OpenCodePageContext.VISIBLE_TEXT_LIMIT)
        val block = OpenCodePromptPresentation.pageBlock(long)
        assertTrue(block, block.contains("title=\"A &quot;quoted&quot; &lt;title>\""))
        assertEquals("Only the block's own end", 2, block.split("</page>").size)
    }

    @Test
    fun clientsShowOnlyTheUsersWords() {
        val model = OpenCodePromptPresentation.modelText("What does this change?", emptyList(), page)
        assertEquals(
            "What does this change?",
            OpenCodePromptPresentation.displayText(model, emptyList(), mapOf("page" to OpenCodeJSONValue.Object(emptyMap()))),
        )
        // Without the page metadata, text that looks like a block is the user's own.
        assertEquals(model, OpenCodePromptPresentation.displayText(model, emptyList(), null))
    }
}
