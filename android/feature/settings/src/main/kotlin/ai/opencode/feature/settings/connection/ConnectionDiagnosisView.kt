package ai.opencode.feature.settings.connection

import ai.opencode.core.ui.OpenCodeFonts
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodePrimaryButton
import ai.opencode.core.ui.OpenCodeSecondaryButton
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.ThisDevice
import ai.opencode.feature.settings.R
import ai.opencode.feature.settings.SettingsButtonRow
import ai.opencode.feature.settings.SettingsDivider
import ai.opencode.feature.settings.SettingsFooterText
import ai.opencode.feature.settings.SettingsRowFrame
import ai.opencode.feature.settings.SettingsSection
import ai.opencode.feature.settings.SettingsText
import ai.opencode.server.ConnectionDiagnosis
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp

/** The check's mark and colour: pass grey, warn orange, fail red. */
@Composable
private fun checkLook(status: ConnectionDiagnosis.CheckStatus): Pair<SFSymbol, Color> = when (status) {
    ConnectionDiagnosis.CheckStatus.pass -> SFSymbol.CheckmarkCircleFill to OpenCodeTheme.colors.secondaryText
    ConnectionDiagnosis.CheckStatus.warn -> SFSymbol.ExclamationmarkTriangleFill to OpenCodeTheme.colors.warning
    ConnectionDiagnosis.CheckStatus.fail -> SFSymbol.XmarkCircleFill to OpenCodeTheme.colors.danger
}

@Composable
private fun checkSpoken(status: ConnectionDiagnosis.CheckStatus): String = when (status) {
    ConnectionDiagnosis.CheckStatus.pass -> stringResource(R.string.settings_diagnosis_check_passed)
    ConnectionDiagnosis.CheckStatus.warn -> stringResource(R.string.settings_diagnosis_check_warning)
    ConnectionDiagnosis.CheckStatus.fail -> stringResource(R.string.settings_diagnosis_check_failed)
}

@Composable
private fun fixLabel(action: ConnectionDiagnosis.Action): String = when (action) {
    ConnectionDiagnosis.Action.runActiveTest -> stringResource(R.string.settings_diagnosis_test_connection)
    ConnectionDiagnosis.Action.scanNewQR -> stringResource(R.string.settings_diagnosis_scan_new_code)
    ConnectionDiagnosis.Action.retry -> stringResource(R.string.settings_diagnosis_retry)
    ConnectionDiagnosis.Action.editServer -> stringResource(R.string.settings_server_edit_server)
}

@Composable
private fun testLabel(isDiagnosing: Boolean, hasResult: Boolean): String = when {
    isDiagnosing -> stringResource(R.string.settings_diagnosis_testing)
    hasResult -> stringResource(R.string.settings_diagnosis_test_again)
    else -> stringResource(R.string.settings_diagnosis_test_connection)
}

/**
 * The diagnosis on the connection error card: what was checked, what to do, a command to run on
 * the computer, and the one fix. [offersFix] is false where the fix is the screen already open.
 */
@Composable
fun ConnectionDiagnosisContent(
    diagnosis: ConnectionDiagnosis,
    isDiagnosing: Boolean,
    offersFix: Boolean,
    onFix: (ConnectionDiagnosis.Action) -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(14.dp)) {
        Text(diagnosis.explanation, style = OpenCodeTextStyles.subheadline)
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            for (check in diagnosis.checks) {
                CheckLine(check)
            }
        }
        Text(diagnosis.advice, style = OpenCodeTextStyles.subheadline, color = OpenCodeTheme.colors.secondaryText)
        diagnosis.command?.let { command ->
            Surface(shape = RoundedCornerShape(10.dp), color = OpenCodeTheme.colors.inlineCodeFill, modifier = Modifier.fillMaxWidth()) {
                SelectionContainer {
                    Text(
                        command,
                        style = OpenCodeTextStyles.footnote.copy(fontFamily = OpenCodeFonts.monospace),
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                    )
                }
            }
        }
        val showsFix = offersFix && diagnosis.action != ConnectionDiagnosis.Action.runActiveTest
        if (showsFix) {
            OpenCodePrimaryButton(text = fixLabel(diagnosis.action), onClick = { onFix(diagnosis.action) })
        }
        // The opt-in test, also once a fix is offered: it may tell more than the errors did.
        val testButton: @Composable () -> Unit = {
            if (isDiagnosing) {
                CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = OpenCodeTheme.colors.secondaryText)
                Spacer(Modifier.width(8.dp))
            } else {
                OpenCodeIcon(SFSymbol.WaveformPathEcg, contentDescription = null)
                Spacer(Modifier.width(8.dp))
            }
            Text(testLabel(isDiagnosing, diagnosis.isActiveTestResult))
        }
        if (showsFix) {
            OpenCodeSecondaryButton(onClick = { onFix(ConnectionDiagnosis.Action.runActiveTest) }, enabled = !isDiagnosing) { testButton() }
        } else {
            OpenCodePrimaryButton(onClick = { onFix(ConnectionDiagnosis.Action.runActiveTest) }, enabled = !isDiagnosing) { testButton() }
        }
    }
}

@Composable
private fun CheckLine(check: ConnectionDiagnosis.Check) {
    val (symbol, tint) = checkLook(check.status)
    val spoken = checkSpoken(check.status)
    Row(
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        verticalAlignment = Alignment.Top,
        modifier = Modifier.semantics(mergeDescendants = true) {}.fillMaxWidth(),
    ) {
        OpenCodeIcon(symbol, contentDescription = spoken, tint = tint, size = 16.dp, modifier = Modifier.padding(top = 2.dp))
        Text(check.title, style = OpenCodeTextStyles.footnote, modifier = Modifier.weight(0.4f))
        Text(
            check.detail,
            style = OpenCodeTextStyles.footnote,
            color = if (check.status == ConnectionDiagnosis.CheckStatus.fail) OpenCodeTheme.colors.danger else OpenCodeTheme.colors.secondaryText,
            textAlign = TextAlign.End,
            modifier = Modifier.weight(0.6f),
        )
    }
}

/** Settings › Server's Connection Diagnostics: the opt-in test, run by the page's monitor. */
@Composable
fun ServerDiagnosticsSection(monitor: ConnectionMonitor, error: String?, onEditServer: () -> Unit) {
    val diagnosis = monitor.diagnosis
    SettingsSection(
        header = stringResource(R.string.settings_diagnosis_header),
        footer = if (diagnosis == null) {
            { SettingsFooterText(stringResource(R.string.settings_diagnosis_footer, ThisDevice.name)) }
        } else {
            null
        },
    ) {
        if (diagnosis != null) {
            SettingsRowFrame(role = null) {
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(diagnosis.headline, style = SettingsText.title)
                    Text(diagnosis.explanation, style = SettingsText.summary, color = OpenCodeTheme.colors.secondaryText)
                }
            }
            for (check in diagnosis.checks) {
                SettingsDivider()
                SettingsRowFrame(role = null) { CheckLine(check) }
            }
            if (diagnosis.action == ConnectionDiagnosis.Action.editServer) {
                SettingsDivider()
                SettingsButtonRow(stringResource(R.string.settings_server_edit_server), onClick = onEditServer)
            }
            SettingsDivider()
        }
        SettingsButtonRow(
            testLabel(monitor.isDiagnosing, diagnosis != null),
            onClick = { monitor.startDiagnosis(error) },
            symbol = SFSymbol.WaveformPathEcg,
            enabled = !monitor.isDiagnosing,
        )
    }
}