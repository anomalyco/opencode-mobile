package ai.opencode.feature.media

import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.server.model.AgentFileReference
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** The inline audio card's labels and which files get one. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class InlineAudioPlayerTests {
    @get:Rule val isolation = TestIsolationRule()

    @Test
    fun formatLabelUppercasesExtensionWithFallback() {
        assertEquals("WAV", InlineAudioPlayer.formatLabel("voice-note.wav"))
        assertEquals("M4A", InlineAudioPlayer.formatLabel("podcast/episode.M4A"))
        assertEquals("MP3", InlineAudioPlayer.formatLabel("track.mp3"))
        assertEquals("AUDIO", InlineAudioPlayer.formatLabel("untitled"))
        assertEquals("AUDIO", InlineAudioPlayer.formatLabel(".hidden"))
    }

    @Test
    fun timeDisplayAtRestAndWhileLoading() {
        assertEquals("WAV", InlineAudioPlayer.timeDisplay("clip.wav", started = false, elapsedMs = 0, durationMs = null))
        assertEquals("WAV · 0:16", InlineAudioPlayer.timeDisplay("clip.wav", started = false, elapsedMs = 0, durationMs = 16_000))
        assertEquals("MP3 · 1:02:03", InlineAudioPlayer.timeDisplay("mix.mp3", started = false, elapsedMs = 0, durationMs = 3_723_000))
        assertEquals("M4A", InlineAudioPlayer.timeDisplay("clip.m4a", started = false, elapsedMs = 0, durationMs = 0))
    }

    @Test
    fun timeDisplayWhilePlayingPausedAndScrubbing() {
        assertEquals("0:05 / 0:16", InlineAudioPlayer.timeDisplay("clip.wav", started = true, elapsedMs = 5_000, durationMs = 16_000))
        assertEquals("0:12 / 0:16", InlineAudioPlayer.timeDisplay("clip.wav", started = true, elapsedMs = 12_000, durationMs = 16_000))
        assertEquals("0:16 / 0:16", InlineAudioPlayer.timeDisplay("clip.wav", started = true, elapsedMs = 20_000, durationMs = 16_000))
        assertEquals("0:07", InlineAudioPlayer.timeDisplay("clip.wav", started = true, elapsedMs = 7_000, durationMs = null))
        assertEquals("0:00 / 0:16", InlineAudioPlayer.timeDisplay("clip.wav", started = true, elapsedMs = -1, durationMs = 16_000))
        assertEquals("0:08 / 0:16", InlineAudioPlayer.timeDisplay("clip.wav", started = true, elapsedMs = 2_000, durationMs = 16_000, scrubFraction = 0.5f))
        assertEquals("0:16 / 0:16", InlineAudioPlayer.timeDisplay("clip.wav", started = true, elapsedMs = 2_000, durationMs = 16_000, scrubFraction = 1.5f))
    }

    @Test
    fun errorMessageSanitizationNeverLeaksRawErrors() {
        assertEquals("Couldn’t play audio", InlineAudioPlayer.errorMessage)
    }

    @Test
    fun agentFileCardSegmentsSeparateAudioWithoutChangingVideoOrDocs() {
        val pdf = AgentFileReference("docs/spec.pdf")
        val video = AgentFileReference("clip.mp4")
        val wav = AgentFileReference("voice.wav")
        val mp3 = AgentFileReference("song.mp3")
        assertEquals(listOf(AgentFileSegment.Strip(listOf(pdf, video))), agentFileSegments(listOf(pdf, video), inlineAudioEnabled = true))
        assertEquals(listOf(AgentFileSegment.Audio(wav)), agentFileSegments(listOf(wav), inlineAudioEnabled = true))
        assertEquals(
            listOf(AgentFileSegment.Strip(listOf(pdf)), AgentFileSegment.Audio(wav), AgentFileSegment.Audio(mp3), AgentFileSegment.Strip(listOf(video))),
            agentFileSegments(listOf(pdf, wav, mp3, video), inlineAudioEnabled = true),
        )
        assertEquals(listOf(AgentFileSegment.Strip(listOf(wav))), agentFileSegments(listOf(wav), inlineAudioEnabled = false))
        assertEquals(emptyList<AgentFileSegment>(), agentFileSegments(emptyList(), inlineAudioEnabled = true))
    }
}
