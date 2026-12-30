package ai.opencode.feature.voice

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject

internal const val ELEVENLABS_API_BASE = "https://api.elevenlabs.io/v1"
internal const val ELEVENLABS_AUDIO_FORMAT = "pcm_24000"
internal const val ELEVENLABS_AGENT_MODEL = "elevenlabs-agents"
internal const val ELEVENLABS_AGENT_SCHEMA = 1

sealed interface ElevenLabsLiveCommand {
    data class UserAudio(val pcm: ByteArray) : ElevenLabsLiveCommand {
        override fun equals(other: Any?): Boolean = other is UserAudio && other.pcm.contentEquals(pcm)
        override fun hashCode(): Int = pcm.contentHashCode()
    }
    data class ToolResult(val callID: String, val result: String, val isError: Boolean) : ElevenLabsLiveCommand
    data class ContextualUpdate(val text: String) : ElevenLabsLiveCommand
    data class Pong(val eventID: Int) : ElevenLabsLiveCommand

    fun encoded(): ByteArray = when (this) {
        is UserAudio -> RealtimeJSONs.obj("user_audio_chunk" to RealtimeJSONs.string(pcm.base64Encoded())).encodedBytes()
        is ToolResult -> RealtimeJSONs.obj(
            "type" to RealtimeJSONs.string("client_tool_result"),
            "tool_call_id" to RealtimeJSONs.string(callID),
            "result" to RealtimeJSONs.string(result),
            "is_error" to RealtimeJSONs.bool(isError),
        ).encodedBytes()
        is ContextualUpdate -> RealtimeJSONs.obj(
            "type" to RealtimeJSONs.string("contextual_update"),
            "text" to RealtimeJSONs.string(text),
        ).encodedBytes()
        is Pong -> RealtimeJSONs.obj(
            "type" to RealtimeJSONs.string("pong"),
            "event_id" to RealtimeJSONs.number(eventID),
        ).encodedBytes()
    }
}

sealed interface ElevenLabsLiveServerEvent {
    data class Ready(val userInputFormat: String?, val agentOutputFormat: String?) : ElevenLabsLiveServerEvent
    data class Audio(val pcm: ByteArray, val eventID: Int?) : ElevenLabsLiveServerEvent {
        override fun equals(other: Any?): Boolean = other is Audio && other.pcm.contentEquals(pcm) && other.eventID == eventID
        override fun hashCode(): Int = 31 * pcm.contentHashCode() + (eventID ?: 0)
    }
    data class UserTranscript(val text: String) : ElevenLabsLiveServerEvent
    data class AgentResponse(val text: String) : ElevenLabsLiveServerEvent
    data class AgentCorrection(val text: String) : ElevenLabsLiveServerEvent
    data object AgentResponseComplete : ElevenLabsLiveServerEvent
    data class Interruption(val eventID: Int?) : ElevenLabsLiveServerEvent
    data class ToolCall(val callID: String, val name: String, val arguments: RealtimeJSON) : ElevenLabsLiveServerEvent
    data class Ping(val eventID: Int?) : ElevenLabsLiveServerEvent
    data class Error(val message: String) : ElevenLabsLiveServerEvent
    data object Unknown : ElevenLabsLiveServerEvent

    companion object {
        fun decodeAll(data: ByteArray): List<ElevenLabsLiveServerEvent> {
            val root = runCatching { VoiceWireJson.parseToJsonElement(data.decodeToString()).jsonObject }.getOrNull()
                ?: return listOf(Unknown)
            return listOf(decode(root))
        }

        private fun decode(root: JsonObject): ElevenLabsLiveServerEvent {
            val type = root.str("type")
            return when (type) {
                "conversation_initiation_metadata" -> {
                    val meta = root.obj("conversation_initiation_metadata_event")
                    Ready(meta?.str("user_input_audio_format"), meta?.str("agent_output_audio_format"))
                }
                "audio" -> {
                    val event = root.obj("audio_event") ?: return Unknown
                    val encoded = event.str("audio_base_64") ?: return Unknown
                    val pcm = decodeBase64OrNull(encoded) ?: return Unknown
                    Audio(pcm, event.int("event_id"))
                }
                "user_transcript" -> UserTranscript(root.obj("user_transcription_event")?.str("user_transcript").orEmpty())
                "agent_response" -> AgentResponse(root.obj("agent_response_event")?.str("agent_response").orEmpty())
                "agent_response_correction" -> AgentCorrection(root.obj("agent_response_correction_event")?.str("corrected_agent_response").orEmpty())
                "agent_response_complete" -> AgentResponseComplete
                "interruption" -> Interruption(root.obj("interruption_event")?.int("event_id"))
                "client_tool_call" -> {
                    val call = root.obj("client_tool_call") ?: return Unknown
                    val params = call["parameters"] as? JsonObject ?: JsonObject(emptyMap())
                    ToolCall(call.str("tool_call_id").orEmpty(), call.str("tool_name").orEmpty(), params)
                }
                "ping" -> Ping(root.obj("ping_event")?.int("event_id"))
                "error", "client_error" -> Error(
                    root.obj("error_event")?.str("message")
                        ?: root.str("message")
                        ?: "ElevenLabs ended the call.",
                )
                else -> Unknown
            }
        }
    }
}

internal fun elevenLabsInitiation(instructions: String): ByteArray = RealtimeJSONs.obj(
    "type" to RealtimeJSONs.string("conversation_initiation_client_data"),
    "conversation_config_override" to RealtimeJSONs.obj(
        "agent" to RealtimeJSONs.obj(
            "prompt" to RealtimeJSONs.obj("prompt" to RealtimeJSONs.string(instructions)),
        ),
    ),
).encodedBytes()

private fun JsonObject.str(key: String): String? = (this[key] as? JsonPrimitive)?.contentOrNull
private fun JsonObject.obj(key: String): JsonObject? = this[key] as? JsonObject
private fun JsonObject.int(key: String): Int? = (this[key] as? JsonPrimitive)?.contentOrNull?.toIntOrNull()
