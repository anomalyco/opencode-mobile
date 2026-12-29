package ai.opencode.server.model

import ai.opencode.core.sharing.FileDirectory
import ai.opencode.core.sharing.SharedKey
import kotlinx.serialization.Serializable

@Serializable
data class TranscriptionSettings(
    val model: OpenCodeModelRef? = null,
    val language: String? = null,
    val prompt: String? = null,
) {
    val isEmpty: Boolean get() = model == null && language.isNullOrBlank() && prompt.isNullOrBlank()

    companion object {
        const val DEFAULT_PROVIDER_ID = "opencode"
        const val DEFAULT_MODEL_ID = "gemini-helium"

        val byServer = SharedKey.fileStorage<Map<String, TranscriptionSettings>>(
            FileDirectory.Documents,
            "transcription-settings.json",
            emptyMap(),
        )
    }
}

enum class TranscriptionSupport { Unknown, Supported, Unsupported }

data class TranscriptionModel(val model: OpenCodeModel, val isDedicated: Boolean) {
    val defaultPickedVariant: String? get() = if (isDedicated) null else ModelVariant.sorted(model.variants).firstOrNull()
}

data class TranscriptionRequest(
    val model: OpenCodeModelRef,
    val audio: ByteArray,
    val mime: String = "audio/wav",
    val language: String? = null,
    val prompt: String? = null,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is TranscriptionRequest) return false
        return model == other.model &&
            audio.contentEquals(other.audio) &&
            mime == other.mime &&
            language == other.language &&
            prompt == other.prompt
    }

    override fun hashCode(): Int {
        var result = model.hashCode()
        result = 31 * result + audio.contentHashCode()
        result = 31 * result + mime.hashCode()
        result = 31 * result + (language?.hashCode() ?: 0)
        result = 31 * result + (prompt?.hashCode() ?: 0)
        return result
    }

    override fun toString(): String =
        "TranscriptionRequest(model=$model, audioBytes=${audio.size}, mime=$mime, hasLanguage=${language != null}, hasPrompt=${prompt != null})"
}

data class ResolvedTranscription(
    val model: OpenCodeModelRef?,
    val source: Source,
    val language: String?,
    val prompt: String?,
) {
    enum class Source { Local, Fallback, None }
}

fun List<TranscriptionModel>.findModel(ref: OpenCodeModelRef): TranscriptionModel? =
    firstOrNull { it.model.matches(ref) } ?: firstOrNull { it.model.providerID == ref.providerID && it.model.modelID == ref.id }

fun resolveTranscription(
    settings: TranscriptionSettings,
    models: List<TranscriptionModel>,
): ResolvedTranscription {
    val (model, source) = when {
        settings.model != null -> settings.model to ResolvedTranscription.Source.Local
        else -> {
            val fallback = models.firstOrNull {
                it.model.providerID == TranscriptionSettings.DEFAULT_PROVIDER_ID &&
                    (it.model.key == TranscriptionSettings.DEFAULT_MODEL_ID || it.model.modelID == TranscriptionSettings.DEFAULT_MODEL_ID)
            }
            if (fallback != null) fallback.model.ref(fallback.defaultPickedVariant) to ResolvedTranscription.Source.Fallback
            else null to ResolvedTranscription.Source.None
        }
    }
    val language = settings.language?.trim()?.ifEmpty { null }
    val prompt = settings.prompt?.trim()?.ifEmpty { null }
    return ResolvedTranscription(model = model, source = source, language = language, prompt = prompt)
}
