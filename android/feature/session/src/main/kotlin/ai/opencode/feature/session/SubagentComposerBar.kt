package ai.opencode.feature.session

import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.openCodeTapTarget
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp

/**
 * A subagent session's composer: what it is and how it's doing, read-only, at the collapsed
 * composer's height so switching between it and its parent doesn't move the transcript.
 */
@Composable
internal fun SubagentComposerBar(
    isRunning: Boolean,
    agentName: String?,
    modelLabel: String,
    onMainSession: (() -> Unit)?,
    modifier: Modifier = Modifier,
) {
    val colors = OpenCodeTheme.colors
    Row(
        modifier
            .fillMaxWidth()
            .height(ComposerTunables.barHeight.dp)
            .padding(start = 16.dp, end = 4.dp)
            .semantics { testTag = "subagent-composer-bar" },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        val status = stringResource(if (isRunning) R.string.session_activity_running_description else R.string.session_status_done)
        val detail = listOfNotNull(agentName, modelLabel.ifEmpty { null })
        Text(
            buildAnnotatedString {
                withStyle(SpanStyle(color = if (isRunning) colors.text else colors.secondaryText)) { append(status) }
                for (part in detail) {
                    append(" · ")
                    append(part)
                }
            },
            style = OpenCodeTextStyles.subheadline,
            color = colors.secondaryText,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
        if (onMainSession != null) {
            Row(
                Modifier
                    .clickable(role = Role.Button, onClick = onMainSession)
                    .openCodeTapTarget()
                    .padding(horizontal = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                OpenCodeIcon(SFSymbol.ChevronLeft, contentDescription = null, size = 16.dp, tint = colors.text)
                Text(
                    stringResource(R.string.session_subagent_main_session),
                    style = OpenCodeTextStyles.subheadline,
                    color = colors.text,
                    maxLines = 1,
                )
            }
        }
    }
}
