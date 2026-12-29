package ai.opencode.feature.composer

import ai.opencode.core.dependencies.DependencyValues
import ai.opencode.core.dependencies.asContextElement
import ai.opencode.core.log.AppLog
import ai.opencode.core.sharing.shared
import ai.opencode.core.strings.localized
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.TranscriptionRequest
import ai.opencode.server.model.TranscriptionSettings
import ai.opencode.server.model.TranscriptionSupport
import ai.opencode.server.model.findModel
import ai.opencode.server.model.resolveTranscription
import android.content.Context
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.util.UUID
import kotlin.time.Duration.Companion.seconds

data class DictationContext(
    val useServer: Boolean = false,
    val server: OpenCodeServer? = null,
    val directory: String? = null,
    val draft: String = "",
    val turns: List<TranscriptionTurn> = emptyList(),
)

private val SERVER_TRANSCRIPTION_TIMEOUT = 120.seconds

internal class DictationRetryStore(
    val save: (ByteArray) -> String?,
    val read: (String) -> ByteArray?,
    val delete: (String?) -> Unit,
    val clearAll: () -> Unit,
) {
    companion object {
        fun live(context: Context): DictationRetryStore {
            val directory = File(context.cacheDir, "OpenCode/dictation-retry")
            return DictationRetryStore(
                save = { bytes ->
                    try {
                        if (!directory.isDirectory && !directory.mkdirs() && !directory.isDirectory) {
                            AppLog.voice.error("Could not create dictation retry folder")
                            null
                        } else {
                            val file = File(directory, "${UUID.randomUUID()}.wav")
                            file.writeBytes(bytes)
                            file.absolutePath
                        }
                    } catch (error: Exception) {
                        AppLog.voice.error("Could not save dictation retry audio: ${error.javaClass.simpleName}")
                        null
                    }
                },
                read = { path ->
                    try {
                        File(path).takeIf { it.isFile }?.readBytes()
                    } catch (error: Exception) {
                        AppLog.voice.error("Could not read dictation retry audio: ${error.javaClass.simpleName}")
                        null
                    }
                },
                delete = { path ->
                    if (path != null) {
                        try {
                            File(path).let { if (it.exists() && !it.delete()) AppLog.voice.error("Could not delete dictation retry audio") }
                        } catch (error: Exception) {
                            AppLog.voice.error("Could not delete dictation retry audio: ${error.javaClass.simpleName}")
                        }
                    }
                },
                clearAll = {
                    try {
                        directory.listFiles()?.forEach { file -> if (!file.delete() && file.exists()) AppLog.voice.error("Could not clear dictation retry audio") }
                    } catch (error: Exception) {
                        AppLog.voice.error("Could not clear dictation retry audio: ${error.javaClass.simpleName}")
                    }
                },
            )
        }
    }
}

internal fun remoteDictationModel(
    context: DictationContext,
    openCodeClient: OpenCodeClient,
    retryStore: DictationRetryStore,
): DictationModel {
    val lock = Any()
    val retryLock = Any()
    val done = CompletableDeferred<Unit>()
    val ended = CompletableDeferred<Unit>()
    val wavBuffer = VoicePromptAudio()
    var channel: Channel<DictationResult>? = null
    var job: Job? = null
    var overflowed = false
    var encodedWav: ByteArray? = null
    var savedRetryPath: String? = null
    var cancelled = false

    fun persistRetryOnce(): String? = synchronized(retryLock) {
        synchronized(lock) { if (cancelled) return null }
        savedRetryPath?.let { return it }
        val bytes = synchronized(lock) {
            if (cancelled) null else encodedWav ?: if (!overflowed) wavBuffer.finish() else null
        } ?: return null
        val saved = retryStore.save(bytes) ?: return null
        val discarded = synchronized(lock) {
            if (cancelled) {
                true
            } else {
                savedRetryPath = saved
                encodedWav = null
                false
            }
        }
        if (discarded) {
            retryStore.delete(saved)
            return null
        }
        saved
    }

    return DictationModel(
        start = { input, format ->
            val ch = Channel<DictationResult>(Channel.UNLIMITED)
            channel = ch
            val dependencies = DependencyValues.current
            input.connect(BufferConverter(format, TARGET), object : DictationInputSink {
                override fun yield(samples: ShortArray) {
                    synchronized(lock) {
                        if (!overflowed && !wavBuffer.append(samples)) overflowed = true
                    }
                }

                override fun finish() {
                    ended.complete(Unit)
                }
            })
            job = CoroutineScope(SupervisorJob() + Dispatchers.Default + dependencies.asContextElement()).launch {
                try {
                    ended.await()
                    if (cancelled) {
                        ch.close(null)
                        return@launch
                    }
                    if (overflowed) {
                        ch.close(DictationError.AudioTooLong())
                        return@launch
                    }
                    val wav = synchronized(lock) { wavBuffer.finish().also { encodedWav = it } }
                    if (wav == null) {
                        ch.close(null)
                        return@launch
                    }
                    val server = context.server
                    if (server == null) {
                        val retryFile = withContext(Dispatchers.IO) { persistRetryOnce() }
                        ch.close(DictationError.ServerFailed(localized(R.string.composer_dictation_no_server), retryFile))
                        return@launch
                    }
                    try {
                        val text = withTimeout(SERVER_TRANSCRIPTION_TIMEOUT) { transcribeWav(server, context, wav, openCodeClient) }
                        synchronized(lock) { encodedWav = null }
                        if (text.isNotBlank()) ch.trySend(DictationResult(text.trim(), isFinal = true))
                        ch.close(null)
                    } catch (error: TimeoutCancellationException) {
                        if (!currentCoroutineContext().isActive) {
                            synchronized(lock) { encodedWav = null }
                            ch.close(null)
                            throw error
                        }
                        val retryFile = withContext(Dispatchers.IO) { persistRetryOnce() }
                        ch.close(DictationError.TimedOut(retryFile))
                    } catch (error: CancellationException) {
                        synchronized(lock) { encodedWav = null }
                        ch.close(null)
                        throw error
                    } catch (error: Throwable) {
                        if (error is DictationError.ServerUnsupported || (error is OpenCodeClientError && error.isUnsupported)) {
                            synchronized(lock) { encodedWav = null }
                            val message = (error as? DictationError)?.errorDescription
                                ?: error.message
                                ?: localized(ai.opencode.server.R.string.server_error_transcription_unsupported)
                            ch.close(DictationError.ServerUnsupported(message))
                        } else {
                            val retryFile = withContext(Dispatchers.IO) { persistRetryOnce() }
                            val message = (error as? DictationError)?.errorDescription
                                ?: error.message
                                ?: localized(R.string.composer_dictation_server_failed)
                            ch.close(DictationError.ServerFailed(message, retryFile))
                        }
                    }
                } finally {
                    done.complete(Unit)
                }
            }
            ch
        },
        finish = { done.await() },
        cancel = {
            synchronized(lock) {
                cancelled = true
                encodedWav = null
            }
            ended.complete(Unit)
            job?.cancel()
            channel?.close(null)
            done.complete(Unit)
        },
        finishTimeout = 130.seconds,
        saveRetryAudio = { persistRetryOnce() },
    )
}

internal suspend fun retryRemoteDictation(
    audioFile: String,
    context: DictationContext,
    openCodeClient: OpenCodeClient,
    retryStore: DictationRetryStore,
): String {
    val server = context.server ?: throw DictationError.ServerFailed(localized(R.string.composer_dictation_no_server))
    val wav = withContext(Dispatchers.IO) { retryStore.read(audioFile) }
        ?: throw DictationError.ServerFailed(localized(R.string.composer_dictation_retry_missing))
    return try {
        withTimeout(SERVER_TRANSCRIPTION_TIMEOUT) { transcribeWav(server, context, wav, openCodeClient) }
    } catch (error: TimeoutCancellationException) {
        if (!currentCoroutineContext().isActive) throw error
        throw DictationError.TimedOut()
    } catch (error: OpenCodeClientError) {
        if (error.isUnsupported) {
            throw DictationError.ServerUnsupported(error.message.ifEmpty { localized(ai.opencode.server.R.string.server_error_transcription_unsupported) })
        }
        throw error
    }
}

private suspend fun transcribeWav(server: OpenCodeServer, context: DictationContext, wav: ByteArray, openCodeClient: OpenCodeClient): String {
    val settings = shared(TranscriptionSettings.byServer).value[server.persistenceID] ?: TranscriptionSettings()
    val models = if (settings.model == null) openCodeClient.transcriptionModels(server, null) else emptyList()
    val resolved = resolveTranscription(settings, models)
    val ref = resolved.model ?: run {
        val support = withTimeoutOrNull(10.seconds) {
            try {
                openCodeClient.transcriptionSupport(server)
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                TranscriptionSupport.Unknown
            }
        } ?: TranscriptionSupport.Unknown
        if (support == TranscriptionSupport.Unsupported) {
            throw DictationError.ServerUnsupported(localized(ai.opencode.server.R.string.server_error_transcription_unsupported))
        }
        throw DictationError.ServerModelMissing()
    }
    val wireModel = models.findModel(ref)?.model?.ref(ref.variant) ?: ref
    val prompt = buildTranscriptionPrompt(context.directory, context.turns, context.draft, resolved.prompt)
    return openCodeClient.transcribe(
        server,
        TranscriptionRequest(model = wireModel, audio = wav, mime = "audio/wav", language = resolved.language, prompt = prompt),
    )
}
