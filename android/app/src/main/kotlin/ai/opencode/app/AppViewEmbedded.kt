package ai.opencode.app

import ai.opencode.app.embedded.EmbeddedAvailability
import ai.opencode.app.embedded.EmbeddedServerGate
import ai.opencode.core.store.StoreOf
import ai.opencode.core.store.observe
import ai.opencode.core.ui.OpenCodePrimaryButton
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp

/**
 * SHΞN: the embedded-server card on the Servers screen, above the saved external servers.
 * External connection is unchanged in both flavors; this card only adds (Full) or explains
 * (Universal / unsupported ABI) the on-phone option and guides to an external server instead.
 */
@Composable
internal fun EmbeddedServerCard(store: StoreOf<AppFeature.State, AppFeature.Action>) {
    val availability = remember { embeddedAvailability() }
    val starting by store.observe { it.embeddedStarting }
    val error by store.observe { it.embeddedError }
    val progress by store.observe { it.connectionProgressLabel }

    val (title, detail) = when (availability) {
        EmbeddedAvailability.Available ->
            stringResource(R.string.app_shen_this_phone) to
                stringResource(R.string.app_shen_this_phone_detail)
        EmbeddedAvailability.UnsupportedAbi ->
            stringResource(R.string.app_shen_unsupported_abi_title) to
                stringResource(
                    R.string.app_shen_unsupported_abi_detail,
                    EmbeddedServerGate.supportedAbis.joinToString(", ").ifEmpty { "unknown" },
                )
        EmbeddedAvailability.NotInThisFlavor ->
            if (EmbeddedServerGate.hasRequiredAbi) {
                stringResource(R.string.app_shen_universal_title) to
                    stringResource(R.string.app_shen_universal_detail)
            } else {
                stringResource(R.string.app_shen_unsupported_abi_title) to
                    stringResource(
                        R.string.app_shen_unsupported_abi_detail,
                        EmbeddedServerGate.supportedAbis.joinToString(", ").ifEmpty { "unknown" },
                    )
            }
        EmbeddedAvailability.RuntimeMissing ->
            stringResource(R.string.app_shen_runtime_missing_title) to
                stringResource(R.string.app_shen_runtime_missing_detail)
    }

    Surface(
        shape = RoundedCornerShape(20.dp),
        color = MaterialTheme.colorScheme.surfaceContainerHigh,
        contentColor = OpenCodeTheme.colors.text,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text(title, style = OpenCodeTextStyles.headline)
            Text(detail, style = OpenCodeTextStyles.body, color = OpenCodeTheme.colors.secondaryText)
            error?.let {
                Text(it, style = OpenCodeTextStyles.body, color = OpenCodeTheme.colors.warning)
            }
            if (availability == EmbeddedAvailability.Available) {
                OpenCodePrimaryButton(
                    onClick = { store.send(AppFeature.Action.EmbeddedServerTapped) },
                    enabled = !starting && progress == null,
                ) {
                    if (starting) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                            Spacer(Modifier.width(10.dp))
                            Text(stringResource(R.string.app_shen_embedded_starting))
                        }
                    } else {
                        Text(stringResource(R.string.app_shen_this_phone_connect))
                    }
                }
            }
        }
    }
}
