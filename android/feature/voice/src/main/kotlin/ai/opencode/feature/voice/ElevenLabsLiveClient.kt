package ai.opencode.feature.voice

import ai.opencode.core.dependencies.AppContext
import ai.opencode.core.dependencies.DependencyKey
import ai.opencode.core.dependencies.dependency
import ai.opencode.core.log.AppLog
import ai.opencode.server.OpenCodeTransport
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.File
import java.security.MessageDigest

class ElevenLabsLiveConnection(
    override val events: Flow<ElevenLabsLiveServerEvent>,
    override val send: suspend (ElevenLabsLiveCommand) -> Unit,
    override val close: suspend () -> Unit,
) : VoiceSocketConnection<ElevenLabsLiveServerEvent, ElevenLabsLiveCommand>

class ElevenLabsLiveClient(
    val connect: suspend (String, RealtimeSessionConfig) -> ElevenLabsLiveConnection,
) {
    companion object Key : DependencyKey<ElevenLabsLiveClient> {
        override val liveValue = ElevenLabsLiveClient { apiKey, config -> ElevenLabsLiveSocket(apiKey, config).open() }
        override val testValue = ElevenLabsLiveClient { _, _ -> ElevenLabsLiveConnection(emptyFlow(), {}, {}) }
    }
}

internal class ElevenLabsLiveSocket(private val apiKey: String, private val config: RealtimeSessionConfig) {
    suspend fun open(): ElevenLabsLiveConnection {
        val agentID = ElevenLabsAgentSetup.ensure(apiKey)
        val signed = ElevenLabsAgentSetup.signedURL(apiKey, agentID)
        val socket = VoiceWebSocket(signed)
        socket.sendVoiceHandshake("elevenlabs.initiation") { socket.sendUTF8(elevenLabsInitiation(config.instructions)) }
        return ElevenLabsLiveConnection(
            events = socket.voiceEventStream(ElevenLabsLiveServerEvent::decodeAll),
            send = { command -> socket.sendUTF8(command.encoded(), audio = command is ElevenLabsLiveCommand.UserAudio) },
            close = { socket.close() },
        )
    }
}

internal object ElevenLabsAgentSetup {
    private const val AGENT_ID = "^[\\w-]{1,128}$"

    suspend fun ensure(apiKey: String): String {
        val print = keyPrint(apiKey)
        val saved = load()
        if (saved != null && saved.keyPrint == print && saved.agentID.matches(Regex(AGENT_ID))) {
            if (agentExists(apiKey, saved.agentID)) {
                if (saved.schema == ELEVENLABS_AGENT_SCHEMA) return saved.agentID
                if (patch(apiKey, saved.agentID)) {
                    save(saved.agentID, print)
                    return saved.agentID
                }
            }
        }
        val created = create(apiKey)
        save(created, print)
        return created
    }

    suspend fun signedURL(apiKey: String, agentID: String): String {
        val answer = request(apiKey, "$ELEVENLABS_API_BASE/convai/conversation/get-signed-url?agent_id=$agentID")
        val url = answer.str("signed_url").orEmpty()
        if (!url.startsWith("wss://")) throw RealtimePreflightError.Service("ElevenLabs returned an unexpected answer. Try the call again.")
        return url
    }

    private suspend fun agentExists(apiKey: String, agentID: String): Boolean {
        return try {
            request(apiKey, "$ELEVENLABS_API_BASE/convai/agents/$agentID")
            true
        } catch (error: RealtimePreflightError.Service) {
            if (error.message.contains("HTTP 404")) false else throw error
        }
    }

    private suspend fun patch(apiKey: String, agentID: String): Boolean {
        return try {
            val current = request(apiKey, "$ELEVENLABS_API_BASE/convai/agents/$agentID")
            val toolIDs = toolIDs(current)
            if (toolIDs.size < 2) return false
            request(apiKey, "$ELEVENLABS_API_BASE/convai/agents/$agentID", body = agentBody(toolIDs), method = "PATCH")
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun toolIDs(agent: JsonObject): List<String> {
        val prompt = agent.obj("conversation_config")?.obj("agent")?.obj("prompt") ?: return emptyList()
        val ids = prompt["tool_ids"] as? kotlinx.serialization.json.JsonArray ?: return emptyList()
        return ids.mapNotNull { (it as? JsonPrimitive)?.contentOrNull?.takeIf { id -> id.isNotEmpty() } }
    }

    private suspend fun create(apiKey: String): String {
        val delegate = request(
            apiKey,
            "$ELEVENLABS_API_BASE/convai/tools",
            body = toolBody(
                name = "delegate",
                description = "Delegate the user's request to the OpenCode coding session: inspecting or changing code, running commands, research, or status of ongoing work.",
                parameter = "text",
                parameterDescription = "The user's request, in their own words.",
            ),
        )
        val delegateID = delegate.str("id").orEmpty()
        if (delegateID.isEmpty()) throw RealtimePreflightError.Service("ElevenLabs returned an unexpected answer. Try the call again.")
        val hangUpID = try {
            val hangUp = request(
                apiKey,
                "$ELEVENLABS_API_BASE/convai/tools",
                body = toolBody(
                    name = "end_voice_session",
                    description = "End this voice call when the user explicitly asks to hang up or clearly signs off.",
                    parameter = null,
                    parameterDescription = null,
                ),
            )
            hangUp.str("id").orEmpty().ifEmpty {
                throw RealtimePreflightError.Service("ElevenLabs returned an unexpected answer. Try the call again.")
            }
        } catch (error: Exception) {
            deleteTool(apiKey, delegateID)
            throw error
        }
        try {
            val agent = request(
                apiKey,
                "$ELEVENLABS_API_BASE/convai/agents/create",
                body = agentBody(listOf(delegateID, hangUpID)),
            )
            val agentID = agent.str("agent_id").orEmpty()
            if (!agentID.matches(Regex(AGENT_ID))) throw RealtimePreflightError.Service("ElevenLabs returned an unexpected answer. Try the call again.")
            AppLog.voice.notice("ElevenLabs agent ready")
            return agentID
        } catch (error: Exception) {
            deleteTool(apiKey, delegateID)
            deleteTool(apiKey, hangUpID)
            throw error
        }
    }

    private fun toolBody(name: String, description: String, parameter: String?, parameterDescription: String?): String {
        val parameters = if (parameter == null) {
            """{"type":"object"}"""
        } else {
            """{"type":"object","properties":{"$parameter":{"type":"string","description":"$parameterDescription"}},"required":["$parameter"]}"""
        }
        return """
            {"tool_config":{"type":"client","name":"$name","description":"$description","expects_response":true,"response_timeout_secs":-1,"parameters":$parameters}}
        """.trimIndent()
    }

    private fun agentBody(toolIDs: List<String>): String {
        val ids = toolIDs.joinToString(",") { "\"$it\"" }
        return """
            {"name":"OpenCode Live calls","conversation_config":{"agent":{"first_message":"","language":"en","prompt":{"prompt":"You are OpenCode on a live voice call.","tool_ids":[$ids]}},"asr":{"user_input_audio_format":"$ELEVENLABS_AUDIO_FORMAT"},"tts":{"agent_output_audio_format":"$ELEVENLABS_AUDIO_FORMAT"},"conversation":{"client_events":["conversation_initiation_metadata","ping","audio","interruption","user_transcript","agent_response","agent_response_correction","agent_response_complete","client_tool_call","client_error"],"max_duration_seconds":3600}},"platform_settings":{"overrides":{"conversation_config_override":{"agent":{"prompt":{"prompt":true}},"tts":{"voice_id":true}}},"auth":{"enable_auth":true}}}
        """.trimIndent()
    }

    private suspend fun request(apiKey: String, url: String, body: String? = null, method: String = if (body == null) "GET" else "POST"): JsonObject {
        val builder = Request.Builder().url(url).header("xi-api-key", apiKey.trim())
        val request = when {
            body == null -> builder.get().build()
            method == "PATCH" -> builder.patch(body.toByteArray().toRequestBody(voiceJsonMediaType)).header("Content-Type", "application/json").build()
            else -> builder.post(body.toByteArray().toRequestBody(voiceJsonMediaType)).header("Content-Type", "application/json").build()
        }
        val response = try {
            dependency(OpenCodeTransport).request.withVoiceTimeout(20).voiceSend(request)
        } catch (error: Exception) {
            throw RealtimePreflightError.transport(error)
        }
        if (response.statusCode !in 200..<300) {
            throw RealtimePreflightError.Service(elevenLabsStatusMessage(response.statusCode))
        }
        return runCatching { VoiceWireJson.parseToJsonElement(response.body.decodeToString()).jsonObject }.getOrElse { JsonObject(emptyMap()) }
    }

    private suspend fun deleteTool(apiKey: String, toolID: String) {
        val request = Request.Builder()
            .url("$ELEVENLABS_API_BASE/convai/tools/$toolID")
            .header("xi-api-key", apiKey.trim())
            .delete()
            .build()
        runCatching { dependency(OpenCodeTransport).request.withVoiceTimeout(10).voiceSend(request) }
    }

    private fun storeFile(): File = File(dependency(AppContext).noBackupFilesDir, "elevenlabs-agent.json")

    private data class SavedAgent(val agentID: String, val keyPrint: String, val schema: Int)

    private fun load(): SavedAgent? {
        val text = runCatching { storeFile().readText() }.getOrNull() ?: return null
        val obj = runCatching { VoiceWireJson.parseToJsonElement(text).jsonObject }.getOrNull() ?: return null
        val id = obj.str("agent_id") ?: return null
        val print = obj.str("key_print") ?: return null
        val schema = (obj["schema"] as? JsonPrimitive)?.intOrNull ?: 0
        return SavedAgent(id, print, schema)
    }

    private fun save(agentID: String, print: String) {
        runCatching {
            storeFile().writeText("""{"agent_id":"$agentID","key_print":"$print","schema":$ELEVENLABS_AGENT_SCHEMA}""")
        }
    }

    private fun keyPrint(key: String): String =
        MessageDigest.getInstance("SHA-256").digest(key.trim().toByteArray()).joinToString("") { "%02x".format(it) }

    private fun JsonObject.str(key: String): String? = (this[key] as? JsonPrimitive)?.contentOrNull
    private fun JsonObject.obj(key: String): JsonObject? = this[key] as? JsonObject
}

internal fun elevenLabsStatusMessage(status: Int): String = when (status) {
    401, 403 -> "ElevenLabs rejected the API key, or the key may not use Agents."
    404 -> "ElevenLabs could not find the agent for calls. (HTTP 404)"
    429 -> "ElevenLabs is limiting calls on this key right now. Try again in a moment."
    else -> if (status >= 500) "ElevenLabs had a problem starting the call. Try again in a moment."
    else "ElevenLabs couldn’t start the call (HTTP $status)."
}
