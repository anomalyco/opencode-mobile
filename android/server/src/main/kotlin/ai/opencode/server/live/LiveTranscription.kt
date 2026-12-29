package ai.opencode.server.live

import ai.opencode.core.strings.localized
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.R
import ai.opencode.server.internal.WireJson
import ai.opencode.server.model.OpenCodeModel
import ai.opencode.server.model.OpenCodeModelRef
import ai.opencode.server.model.TranscriptionModel
import ai.opencode.server.model.TranscriptionRequest
import ai.opencode.server.model.TranscriptionSupport
import ai.opencode.server.retry.RetryPolicy
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.util.Base64
import kotlin.time.Duration.Companion.seconds

@Serializable
private data class TranscriptionModelPayload(
    val id: String? = null,
    val modelID: String,
    val providerID: String,
    val canonical: String? = null,
    val name: String,
    val type: String? = null,
    val enabled: Boolean,
    val status: String = "active",
    val capabilities: Capabilities? = null,
    val variants: List<Variant>? = null,
) {
    @Serializable data class Capabilities(val input: List<String>? = null)
    @Serializable data class Variant(val id: String)
}

@Serializable
private data class TranscriptionBody(
    val model: OpenCodeModelRef,
    val audio: Audio,
    val language: String? = null,
    val prompt: String? = null,
) {
    @Serializable data class Audio(val data: String, val mime: String)
}

@Serializable private data class TranscriptionPayload(val text: String)

private const val TRANSCRIPTION_ROUTE = "/api/experimental/generate/transcription"

internal suspend fun requestTranscriptionModels(
    server: OpenCodeServer,
    directory: String? = null,
): List<TranscriptionModel> {
    val location = locationQuery(directory)
    val query = location + listOf("types" to "transcription", "types" to "chat")
    return coroutineScope {
        val providers = async {
            try {
                request<DataPayload<List<ProviderInfoPayload>>>(
                    "/api/provider", query = location, timeout = LOCATION_BOOT_TIMEOUT, retry = RetryPolicy.once, server = server,
                ).data.associate { it.id to it.displayName }
            } catch (_: OpenCodeClientError) {
                emptyMap<String, String?>()
            }
        }
        val payload = request<DataPayload<List<TranscriptionModelPayload>>>(
            "/api/model", query = query, timeout = LOCATION_BOOT_TIMEOUT, server = server,
        )
        val providerNames = providers.await()
        val entries = payload.data.mapNotNull { item ->
            if (!item.enabled) return@mapNotNull null
            val input = item.capabilities?.input.orEmpty()
            val isDedicated = when {
                item.type == "transcription" && item.status != "deprecated" -> true
                item.type != "transcription" && item.status == "active" && input.any { it == "audio" || it.startsWith("audio/") } -> false
                else -> return@mapNotNull null
            }
            val model = OpenCodeModel(
                modelID = item.modelID,
                providerID = item.providerID,
                name = item.name,
                inputs = input.toSet(),
                catalogID = item.id?.takeIf { id -> id != item.modelID },
                variants = item.variants.orEmpty().map { it.id }.filter { it != "default" },
                canonicalProviderID = item.canonical,
                providerName = providerNames[item.providerID],
            )
            TranscriptionModel(model = model, isDedicated = isDedicated)
        }
        val deduped = LinkedHashMap<String, TranscriptionModel>()
        for (entry in entries) {
            val existing = deduped[entry.model.id]
            if (existing == null || (entry.isDedicated && !existing.isDedicated)) deduped[entry.model.id] = entry
        }
        deduped.values.sortedWith(
            compareBy({ it.model.providerTitle.lowercase() }, { !it.isDedicated }, { it.model.name.lowercase() }),
        )
    }
}

internal fun parseTranscriptionSupport(openAPIJSON: ByteArray): TranscriptionSupport {
    val root = try { WireJson.parseToJsonElement(openAPIJSON.decodeToString()) } catch (_: Exception) { return TranscriptionSupport.Unknown }
    val top = root as? JsonObject ?: return TranscriptionSupport.Unknown
    val paths = top["paths"] as? JsonObject ?: return TranscriptionSupport.Unknown
    val operations = paths[TRANSCRIPTION_ROUTE] as? JsonObject
    return if (operations != null && operations["post"] != null) TranscriptionSupport.Supported else TranscriptionSupport.Unsupported
}

internal suspend fun requestTranscriptionSupport(server: OpenCodeServer): TranscriptionSupport {
    val response = try {
        perform("/openapi.json", timeout = 10.seconds, retry = RetryPolicy.once, server = server)
    } catch (error: CancellationException) {
        throw error
    } catch (error: OpenCodeClientError) {
        return if (error.statusCode == 404) TranscriptionSupport.Unsupported else TranscriptionSupport.Unknown
    } catch (_: Exception) {
        return TranscriptionSupport.Unknown
    }
    return parseTranscriptionSupport(response.data)
}

internal suspend fun requestTranscription(server: OpenCodeServer, request: TranscriptionRequest): String {
    if (request.audio.isEmpty()) throw OpenCodeClientError(localized(R.string.server_error_transcription_empty), statusCode = 400)
    val body = TranscriptionBody(
        model = request.model,
        audio = TranscriptionBody.Audio(data = Base64.getEncoder().encodeToString(request.audio), mime = request.mime),
        language = request.language?.trim()?.ifEmpty { null },
        prompt = request.prompt?.trim()?.ifEmpty { null },
    )
    val response = perform(
        TRANSCRIPTION_ROUTE,
        method = "POST",
        body = encodedBody(body, "transcription request"),
        timeout = 120.seconds,
        retry = RetryPolicy.once,
        server = server,
        mapStatusError = ::mapTranscriptionStatusError,
    )
    return decodedAs<DataPayload<TranscriptionPayload>>(response.data).data.text
}

private fun mapTranscriptionStatusError(error: OpenCodeClientError, body: ByteArray): OpenCodeClientError {
    val obj = runCatching { WireJson.parseToJsonElement(body.decodeToString()) as? JsonObject }.getOrNull()
    val tag = (obj?.get("_tag") as? JsonPrimitive)?.takeIf { it.isString }?.content
    val serverMessage = (obj?.get("message") as? JsonPrimitive)?.takeIf { it.isString }?.content?.takeIf { it.isNotBlank() }
    return when {
        error.statusCode == 404 && tag == null -> OpenCodeClientError(
            localized(R.string.server_error_transcription_unsupported),
            statusCode = 404,
            isUnsupported = true,
        )
        error.statusCode == 404 && tag == "ModelNotFoundError" ->
            error.copy(message = localized(R.string.server_error_transcription_model_not_found), isUnsupported = false)
        error.statusCode == 422 && tag == "UnsupportedModelError" ->
            error.copy(message = localized(R.string.server_error_transcription_model_unsupported), isUnsupported = false)
        (error.statusCode == 400 || error.statusCode == 502 || error.statusCode == 503) && serverMessage != null ->
            error.copy(message = serverMessage)
        else -> error
    }
}
