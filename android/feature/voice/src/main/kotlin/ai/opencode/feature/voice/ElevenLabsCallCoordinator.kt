package ai.opencode.feature.voice

import ai.opencode.core.dependencies.dependency
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.Flow

class ElevenLabsCallCoordinator(
    timing: VoiceCallTiming = VoiceCallTiming.live,
    diagnostics: VoiceCallDiagnostics = dependency(VoiceCallDiagnostics),
) : VoiceSessionCoordinator<ElevenLabsLiveServerEvent, ElevenLabsLiveCommand, String>(timing, diagnostics) {
    override val defaultSessionLimit = 60.0 * 60
    override val defaultDiagnosticDomain = "ElevenLabsLiveClient"
    override val expiredDiagnosticDomain = "ElevenLabsLive"
    override val canSwapToStandby get() = !assistantSpeaking && openCalls.isEmpty()
    private var apiKey = ""
    private var client: ElevenLabsLiveClient? = null
    private var config: RealtimeSessionConfig? = null
    private var history = VoiceTurnHistory()
    private val openCalls = mutableMapOf<String, String>()
    private val orphanCalls = mutableMapOf<String, String>()
    private val undelivered = mutableListOf<String>()
    private var currentUserItemID: String? = null
    private var currentUserText = ""
    private var currentAssistantItemID: String? = null
    private var currentAssistantText = ""
    private var assistantSpeaking = false
    private var nextItemSequence = 0
    private var attachingSocketID: Int? = null
    private var interruptedAt = -1

    suspend fun start(apiKey: String, config: RealtimeSessionConfig, client: ElevenLabsLiveClient, audio: VoiceAudioClient): Flow<VoiceCallEvent> = serialized {
        this.apiKey = apiKey; this.config = config; this.client = client
        startAudioAndSocket(config.isAtEar, audio)
    }

    override suspend fun open(seeded: Boolean): VoiceCallSocket<ElevenLabsLiveServerEvent, ElevenLabsLiveCommand, String> {
        val client = client ?: throw RealtimeClientError.Closed("The voice connection is closed.")
        val config = config ?: throw RealtimeClientError.Closed("The voice connection is closed.")
        return openSocket(seeded, { client.connect(apiKey, config) })
    }

    override suspend fun activate(socket: VoiceCallSocket<ElevenLabsLiveServerEvent, ElevenLabsLiveCommand, String>) {
        val previous = active
        active = socket
        if (standby?.id == socket.id) standby = null
        retireSessionState()
        activateAudio(socket)
        if (previous != null && previous.id != socket.id) discard(previous)
        if (!finished && socket.ready) attachActiveSocket()
    }

    override fun retireSessionState() {
        orphanCalls.putAll(openCalls); openCalls.clear()
        currentUserItemID = null; currentUserText = ""
        currentAssistantItemID = null; currentAssistantText = ""; assistantSpeaking = false
        interruptedAt = -1
    }

    override suspend fun forwardCapture(chunk: ByteArray) {
        val socket = active?.takeIf { it.ready && it.attached } ?: return
        if (finished || chunk.isEmpty()) return
        uplinkSendStarted()
        try { socket.connection.send(ElevenLabsLiveCommand.UserAudio(chunk)) }
        catch (error: CancellationException) { throw error }
        catch (_: Exception) { }
        finally { uplinkSendFinished() }
    }

    override suspend fun handleAudio(event: VoiceAudioEvent) {
        when (event) {
            VoiceAudioEvent.playbackDrained -> { assistantSpeaking = false; emit(VoiceCallEvent.AssistantPlaybackFinished); swapToStandby() }
            VoiceAudioEvent.interrupted, VoiceAudioEvent.mediaServicesReset -> { assistantSpeaking = false; emit(VoiceCallEvent.AudioInterrupted) }
            VoiceAudioEvent.resumed -> emit(VoiceCallEvent.AudioResumed)
            VoiceAudioEvent.routeChanged -> emit(VoiceCallEvent.RouteChanged)
        }
    }

    override suspend fun handle(event: ElevenLabsLiveServerEvent, socket: Int) {
        if (standby?.id == socket) {
            when (event) {
                is ElevenLabsLiveServerEvent.Ready -> { standby?.ready = true; swapToStandby() }
                is ElevenLabsLiveServerEvent.Error -> discardStandbyAndRescheduleRotation()
                is ElevenLabsLiveServerEvent.Ping -> event.eventID?.let {
                    standby?.connection?.sendControlIfPossible(ElevenLabsLiveCommand.Pong(it), "elevenlabs.pong")
                }
                else -> Unit
            }
            return
        }
        if (finished || active?.id != socket) return
        when (event) {
            is ElevenLabsLiveServerEvent.Ready -> {
                if (!audioFormatsMatch(event)) {
                    val message = "ElevenLabs started the call at the wrong audio rate. Try the call again."
                    emit(VoiceCallEvent.ServiceError(message)); finish(RealtimeClientError.Closed(message))
                    return
                }
                noteSessionConfirmed(null); attachActiveSocket()
            }
            is ElevenLabsLiveServerEvent.Audio -> {
                val eventID = event.eventID
                if (eventID != null && eventID <= interruptedAt) return
                flushUserTurnIfNeeded()
                val id = ensureAssistantItemID()
                assistantSpeaking = true
                audio?.enqueue?.invoke(event.pcm, id)
            }
            is ElevenLabsLiveServerEvent.UserTranscript -> {
                val text = event.text.trim()
                if (text.isEmpty()) return
                if (currentUserItemID == null) {
                    currentUserItemID = "elevenlabs-user-${++nextItemSequence}"
                    if (assistantSpeaking) { assistantSpeaking = false; audio?.flush?.invoke() }
                    emit(VoiceCallEvent.UserSpeechStarted)
                }
                currentUserText = text
                flushUserTurnIfNeeded()
            }
            is ElevenLabsLiveServerEvent.AgentResponse -> appendAssistantFullText(event.text)
            is ElevenLabsLiveServerEvent.AgentCorrection -> appendAssistantFullText(event.text)
            ElevenLabsLiveServerEvent.AgentResponseComplete -> flushAssistantTextIfNeeded()
            is ElevenLabsLiveServerEvent.Interruption -> {
                interruptedAt = event.eventID ?: interruptedAt
                assistantSpeaking = false
                audio?.flush?.invoke()
                flushAssistantTextIfNeeded()
                emit(VoiceCallEvent.UserSpeechStarted)
            }
            is ElevenLabsLiveServerEvent.ToolCall -> {
                flushUserTurnIfNeeded()
                openCalls[event.callID] = event.name
                emit(VoiceCallEvent.FunctionCall(event.callID, event.name, event.arguments))
            }
            is ElevenLabsLiveServerEvent.Ping -> event.eventID?.let {
                active?.connection?.sendControlIfPossible(ElevenLabsLiveCommand.Pong(it), "elevenlabs.pong")
            }
            is ElevenLabsLiveServerEvent.Error -> { emit(VoiceCallEvent.ServiceError(event.message)); finish(RealtimeClientError.Closed(event.message)) }
            ElevenLabsLiveServerEvent.Unknown -> Unit
        }
    }

    override suspend fun completeFunctionImpl(callID: String, output: String) {
        val orphanName = orphanCalls.remove(callID)
        val name = openCalls.remove(callID)
        val socket = active
        if (orphanName != null || name == null || socket?.ready != true) {
            deliverContext("Result of an earlier request:\n$output")
            return
        }
        try {
            socket.connection.sendControl(ElevenLabsLiveCommand.ToolResult(callID, output, false), "elevenlabs.tool_result")
        } catch (error: CancellationException) { throw error }
        catch (_: Exception) { deliverContext("Result of an earlier request:\n$output") }
    }

    override suspend fun closeDelegationImpl(callID: String, reason: VoiceDelegationCloseReason) {
        val name = openCalls.remove(callID)
        val wasOrphan = orphanCalls.remove(callID) != null
        val socket = active
        if (name != null && socket?.ready == true) {
            socket.connection.sendControlIfPossible(
                ElevenLabsLiveCommand.ToolResult(callID, reason.rawValue, false),
                "elevenlabs.tool_result",
            )
        }
        if (name != null || wasOrphan) discardStandbyAndRescheduleRotation()
    }

    override suspend fun setMutedImpl(muted: Boolean) {
        audio?.setMuted?.invoke(muted)
        if (muted) flushUserTurnIfNeeded()
    }

    override suspend fun updateInstructions(full: String, delta: String?) = serialized {
        if (finished) return@serialized
        config = config?.copy(instructions = full) ?: return@serialized
        val text = delta?.takeIf { it.isNotEmpty() } ?: full
        deliverContext(text)
    }

    suspend fun announce(text: String) = serialized { if (!finished) deliverContext(text) }

    private fun audioFormatsMatch(event: ElevenLabsLiveServerEvent.Ready): Boolean {
        val input = event.userInputFormat
        val output = event.agentOutputFormat
        if (input != null && input != ELEVENLABS_AUDIO_FORMAT) return false
        if (output != null && output != ELEVENLABS_AUDIO_FORMAT) return false
        return true
    }

    private fun appendAssistantFullText(text: String) {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return
        flushUserTurnIfNeeded()
        val id = ensureAssistantItemID()
        val delta = if (trimmed.startsWith(currentAssistantText)) trimmed.removePrefix(currentAssistantText) else trimmed
        currentAssistantText = trimmed
        if (delta.isNotEmpty()) emit(VoiceCallEvent.AssistantDelta(id, delta))
    }

    private fun ensureAssistantItemID(): String =
        currentAssistantItemID ?: "elevenlabs-assistant-${++nextItemSequence}".also { currentAssistantItemID = it }

    private fun flushUserTurnIfNeeded() {
        val id = currentUserItemID ?: return
        val text = currentUserText.trim(); currentUserItemID = null; currentUserText = ""
        if (text.isEmpty()) return
        history = history.upsert(id, VoiceTranscriptTail.Role.user, text)
        emit(VoiceCallEvent.UserTranscript(id, text, true))
    }

    private fun flushAssistantTextIfNeeded() {
        val id = currentAssistantItemID
        val text = currentAssistantText.trim(); currentAssistantItemID = null; currentAssistantText = ""
        if (id == null || text.isEmpty()) return
        history = history.upsert(id, VoiceTranscriptTail.Role.assistant, text)
        emit(VoiceCallEvent.AssistantDone(id, text))
    }

    private suspend fun attachActiveSocket() {
        val socket = active?.takeIf { it.ready && !it.attached && attachingSocketID != it.id } ?: return
        attachingSocketID = socket.id
        try {
            if (socket.seeded) {
                val mark = history.mark
                socket.connection.sendControl(ElevenLabsLiveCommand.ContextualUpdate(history.seedText()), "elevenlabs.seed")
                if (finished || active?.id != socket.id) return
                history = history.noteSeeded(mark)
            }
            while (undelivered.isNotEmpty()) {
                if (finished || active?.id != socket.id) return
                socket.connection.sendControl(ElevenLabsLiveCommand.ContextualUpdate(undelivered.first()), "elevenlabs.queued_context")
                if (finished || active?.id != socket.id) return
                undelivered.removeAt(0)
            }
            if (finished || active?.id != socket.id) return
            active?.attached = true
            noteSocketAttached(resetLinkQuality = true)
            scheduleRotation(socket)
        } catch (error: CancellationException) { throw error }
        catch (error: Exception) { socketLost(socket.id, VoiceSessionLoss.Closed(error)) }
        finally { if (attachingSocketID == socket.id) attachingSocketID = null }
    }

    private suspend fun deliverContext(text: String) {
        if (finished) return
        val socket = active?.takeIf { it.ready && it.attached }
        if (socket == null) { undelivered += text; return }
        try { socket.connection.sendControl(ElevenLabsLiveCommand.ContextualUpdate(text), "elevenlabs.context") }
        catch (error: CancellationException) { throw error }
        catch (_: Exception) { if (!finished) undelivered += text }
    }

    override fun finishing() { undelivered.clear() }
}
