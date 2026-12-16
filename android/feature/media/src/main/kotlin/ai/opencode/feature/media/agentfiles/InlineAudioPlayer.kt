package ai.opencode.feature.media

import ai.opencode.core.dependencies.DependencyKey
import ai.opencode.core.files.AttachmentFileType
import ai.opencode.core.strings.localized
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.AgentFileReference
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.media3.common.C
import androidx.media3.common.Player
import java.util.Locale

/**
 * The transcript's one audio player: the clip an audio card started plays, and starting another
 * pauses it where it was. Each clip loads and plays through an [AgentFileViewerModel], as the
 * fullscreen viewer does. Main thread.
 */
class InlineAudioPlayer internal constructor(
    private val makeModel: (file: AgentFileReference, server: OpenCodeServer, directory: String?, startPositionMs: Long) -> AgentFileViewerModel,
) {
    class Clip(val key: String, val model: AgentFileViewerModel) {
        val player: Player? get() = ((model.phase as? AgentFileViewerModel.Phase.Ready)?.content as? AgentFileViewerModel.Content.Player)?.player
    }

    /** Where a clip that isn't playing stopped, and how long it is. */
    data class Remembered(val positionMs: Long, val durationMs: Long?)

    var active: Clip? by mutableStateOf(null)
        private set

    private val remembered = mutableStateMapOf<String, Remembered>()

    fun remembered(key: String): Remembered? = remembered[key]

    fun togglePlayPause(file: AgentFileReference, server: OpenCodeServer, directory: String?) {
        val key = key(file, server, directory)
        val clip = active
        if (clip != null && clip.key == key) {
            val player = clip.player
            when {
                player == null -> {
                    clip.model.release()
                    active = null
                }
                player.playWhenReady && player.playbackState != Player.STATE_ENDED -> clip.model.pause()
                else -> clip.model.resume()
            }
            return
        }
        if (clip != null) {
            clip.player?.let { remembered[clip.key] = Remembered(it.currentPosition, it.duration.takeIf { duration -> duration != C.TIME_UNSET }) }
            clip.model.release()
        }
        val model = makeModel(file, server, directory, remembered[key]?.positionMs ?: 0)
        active = Clip(key, model)
        model.open()
    }

    fun seek(key: String, positionMs: Long) {
        val clip = active
        if (clip != null && clip.key == key) {
            clip.player?.seekTo(positionMs)
            return
        }
        remembered[key]?.let { remembered[key] = it.copy(positionMs = positionMs) }
    }

    /** Pauses whatever plays and gives the audio back. */
    fun pause() {
        active?.model?.pause()
    }

    companion object Key : DependencyKey<InlineAudioPlayer> {
        override val liveValue: InlineAudioPlayer by lazy { InlineAudioPlayer(::liveModel) }
        override val testValue: InlineAudioPlayer get() = InlineAudioPlayer(::liveModel)

        private fun liveModel(file: AgentFileReference, server: OpenCodeServer, directory: String?, startPositionMs: Long) =
            AgentFileViewerModel(file, server, directory, startPositionMs = startPositionMs)

        fun key(file: AgentFileReference, server: OpenCodeServer, directory: String?): String =
            "${server.persistenceID}|${directory.orEmpty()}|${file.path}"

        val errorMessage: String get() = localized(R.string.media_inline_audio_error)

        /** "WAV", or "AUDIO" for a name without an extension. */
        fun formatLabel(fileName: String): String =
            AttachmentFileType.fileExtension(fileName).ifEmpty { localized(R.string.media_inline_audio_format) }.uppercase()

        /** "WAV" or "WAV · 0:16" at rest; "0:05 / 0:16" once started; [scrubFraction] previews a drag. */
        fun timeDisplay(fileName: String, started: Boolean, elapsedMs: Long, durationMs: Long?, scrubFraction: Float? = null): String {
            val duration = durationMs?.takeIf { it > 0 }
            if (!started) {
                val label = formatLabel(fileName)
                return if (duration == null) label else "$label · ${clockText(duration)}"
            }
            var elapsed = if (scrubFraction != null && duration != null) (scrubFraction.coerceIn(0f, 1f) * duration).toLong() else elapsedMs
            elapsed = elapsed.coerceAtLeast(0)
            if (duration != null) elapsed = elapsed.coerceAtMost(duration)
            return if (duration == null) clockText(elapsed) else "${clockText(elapsed)} / ${clockText(duration)}"
        }

        /** "0:05", "1:02:03". */
        fun clockText(ms: Long): String {
            val seconds = (ms + 500) / 1000
            val hours = seconds / 3600
            val minutes = (seconds % 3600) / 60
            val secs = seconds % 60
            return if (hours > 0) String.format(Locale.US, "%d:%02d:%02d", hours, minutes, secs) else String.format(Locale.US, "%d:%02d", minutes, secs)
        }
    }
}
