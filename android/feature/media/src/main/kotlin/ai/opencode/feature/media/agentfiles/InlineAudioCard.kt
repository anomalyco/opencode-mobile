package ai.opencode.feature.media

import ai.opencode.core.dependencies.dependency
import ai.opencode.core.ui.OpenCodeIconButton
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.drawerPanHorizontalScroller
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.AgentFileReference
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.testTag
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.media3.common.util.UnstableApi
import androidx.media3.ui.compose.state.rememberPlayPauseButtonState
import androidx.media3.ui.compose.state.rememberProgressStateWithTickInterval

/**
 * An audio file the agent pointed at, played in place: play and pause, the time and a scrubber.
 * Tapping its name opens the fullscreen viewer; holding drags the file out.
 */
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@Composable
internal fun InlineAudioCard(file: AgentFileReference, server: OpenCodeServer, directory: String?, onOpen: (AgentFileReference) -> Unit) {
    val controller = remember { dependency(InlineAudioPlayer) }
    val key = InlineAudioPlayer.key(file, server, directory)
    val clip = controller.active?.takeIf { it.key == key }
    val phase = clip?.model?.phase
    val player = clip?.player
    if (player != null) {
        val playPause = rememberPlayPauseButtonState(player)
        val progress = rememberProgressStateWithTickInterval(player, 250L)
        InlineAudioCardContent(
            file = file,
            isPlaying = !playPause.showPlay,
            isLoading = false,
            failed = false,
            started = true,
            positionMs = progress.currentPositionMs,
            durationMs = progress.durationMs.takeIf { it > 0 },
            onToggle = { controller.togglePlayPause(file, server, directory) },
            onSeek = { controller.seek(key, it) },
            onOpen = onOpen,
        )
    } else {
        val remembered = controller.remembered(key)
        InlineAudioCardContent(
            file = file,
            isPlaying = false,
            isLoading = clip != null && phase !is AgentFileViewerModel.Phase.Failed && phase !is AgentFileViewerModel.Phase.ConfirmLarge,
            // A large file that can't stream isn't downloaded from the transcript.
            failed = phase is AgentFileViewerModel.Phase.Failed || phase is AgentFileViewerModel.Phase.ConfirmLarge,
            started = remembered != null,
            positionMs = remembered?.positionMs ?: 0,
            durationMs = remembered?.durationMs,
            onToggle = { controller.togglePlayPause(file, server, directory) },
            onSeek = { controller.seek(key, it) },
            onOpen = onOpen,
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun InlineAudioCardContent(
    file: AgentFileReference,
    isPlaying: Boolean,
    isLoading: Boolean,
    failed: Boolean,
    started: Boolean,
    positionMs: Long,
    durationMs: Long?,
    onToggle: () -> Unit,
    onSeek: (Long) -> Unit,
    onOpen: (AgentFileReference) -> Unit,
) {
    var scrubbing by remember { mutableStateOf<Float?>(null) }
    val shape = RoundedCornerShape(TranscriptMetrics.cardCornerRadius)
    val openDescription = stringResource(R.string.media_file_card_open_description, file.name)
    val positionDescription = stringResource(R.string.media_player_position_description)
    val time = if (failed) InlineAudioPlayer.errorMessage else InlineAudioPlayer.timeDisplay(file.name, started, positionMs, durationMs, scrubbing)
    Row(
        Modifier
            .fillMaxWidth()
            .mediaDragSource(MediaDragPayload.AgentFile(file))
            .clip(shape)
            .background(OpenCodeTheme.colors.userBubble)
            .mediaZoomSource(file.zoomSourceID, TranscriptMetrics.cardCornerRadius)
            .padding(start = 6.dp, end = TranscriptMetrics.standard, top = 6.dp, bottom = 6.dp)
            .semantics { testTag = "inline-audio-card" },
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(Modifier.size(48.dp), contentAlignment = Alignment.Center) {
            if (isLoading) {
                CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp, color = OpenCodeTheme.colors.secondaryText)
            } else {
                OpenCodeIconButton(
                    symbol = if (isPlaying) SFSymbol.PauseFill else SFSymbol.PlayFill,
                    contentDescription = stringResource(if (isPlaying) R.string.media_player_pause else R.string.media_player_play),
                    onClick = onToggle,
                )
            }
        }
        Column(Modifier.weight(1f).padding(start = 6.dp)) {
            Row(
                Modifier
                    .fillMaxWidth()
                    .heightIn(min = 24.dp)
                    .clickable(role = Role.Button) { onOpen(file) }
                    .semantics { contentDescription = openDescription },
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    file.name,
                    modifier = Modifier.weight(1f),
                    style = OpenCodeTextStyles.subheadline.copy(fontWeight = FontWeight.Medium),
                    color = OpenCodeTheme.colors.text,
                    maxLines = 1,
                    overflow = TextOverflow.MiddleEllipsis,
                )
                Text(
                    time,
                    style = OpenCodeTextStyles.caption1.copy(fontFeatureSettings = "tnum"),
                    color = OpenCodeTheme.colors.secondaryText,
                    maxLines = 1,
                )
            }
            val duration = durationMs ?: 0
            val canSeek = duration > 0
            val position = scrubbing ?: if (canSeek) positionMs.coerceIn(0, duration).toFloat() / duration else 0f
            val sliderState = remember { SliderState(value = position) }
            if (sliderState.value != position) sliderState.value = position
            val activeColor = OpenCodeTheme.colors.text
            val trackColor = OpenCodeTheme.colors.tertiaryText.copy(alpha = 0.3f)
            Slider(
                state = sliderState,
                onValueChange = { scrubbing = it },
                onValueChangeFinished = {
                    scrubbing?.let { onSeek((it * duration).toLong()) }
                    scrubbing = null
                },
                enabled = canSeek,
                thumb = {
                    Box(
                        if (canSeek) Modifier.size(12.dp).background(activeColor, CircleShape)
                        else Modifier.size(12.dp),
                    )
                },
                track = { state ->
                    val fraction = state.coercedValueAsFraction
                    Box(
                        Modifier
                            .fillMaxWidth()
                            .height(4.dp)
                            .clip(CircleShape)
                            .background(trackColor),
                    ) {
                        if (canSeek && fraction > 0f) {
                            Box(
                                Modifier
                                    .fillMaxWidth(fraction)
                                    .height(4.dp)
                                    .background(activeColor, CircleShape),
                            )
                        }
                    }
                },
                modifier = Modifier
                    .fillMaxWidth()
                    .height(24.dp)
                    .drawerPanHorizontalScroller({ true }, { true })
                    .semantics { contentDescription = positionDescription },
            )
        }
    }
}
