package ai.opencode.feature.settings

import ai.opencode.core.R as CoreR
import ai.opencode.core.diagnostics.HidesFromScreenshots
import ai.opencode.core.store.StoreOf
import ai.opencode.core.store.collectState
import ai.opencode.core.store.scope
import ai.opencode.core.ui.OpenCodeButtonRole
import ai.opencode.core.ui.OpenCodeContentUnavailable
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodePrimaryButton
import ai.opencode.core.ui.OpenCodeSearchField
import ai.opencode.core.ui.OpenCodeSecondaryButton
import ai.opencode.core.ui.OpenCodeShape
import ai.opencode.core.ui.OpenCodeSheetHandle
import ai.opencode.core.ui.OpenCodeTextField
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.ThisDevice
import ai.opencode.feature.settings.serverdetails.BrandTile
import ai.opencode.feature.settings.serverdetails.ServerBrand
import ai.opencode.feature.settings.serverdetails.TrayHeader
import ai.opencode.feature.settings.serverdetails.methodTitle
import ai.opencode.feature.settings.serverdetails.subtitle
import ai.opencode.server.friendlyName
import ai.opencode.server.model.OpenCodeIntegration
import ai.opencode.server.model.OpenCodeOAuthAttempt
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.pullToRefresh
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch

private typealias ConnectionsStore = StoreOf<ConnectionsFeature.State?, ConnectionsFeature.Action>

@Composable
private fun rememberConnectionsStore(store: SettingsStore): ConnectionsStore = remember(store) {
    store.scope(
        state = { it.connections },
        action = { action: ConnectionsFeature.Action -> SettingsFeature.Action.Connections(action) },
    )
}

/** Settings › Connections: the providers this server has connected, and Add Provider. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ConnectionsSettingsView(store: SettingsStore) {
    val connections = rememberConnectionsStore(store)
    val stateOrNull by connections.collectState()
    LaunchedEffect(connections) { connections.send(ConnectionsFeature.Action.Task) }
    val send = connections::send

    val refresh = rememberPullToRefreshState()
    var pulled by remember { mutableStateOf(false) }
    val isLoading = stateOrNull?.isLoading == true
    LaunchedEffect(isLoading) { if (!isLoading) pulled = false }
    val isRefreshing = pulled && isLoading

    val connectedHeader = stringResource(R.string.settings_connections_connected_header)
    val savedFooter = stringResource(R.string.settings_connections_saved_footer, stateOrNull?.server?.friendlyName.orEmpty())

    Box(
        Modifier.pullToRefresh(
            isRefreshing = isRefreshing,
            state = refresh,
            enabled = stateOrNull != null,
            onRefresh = {
                pulled = true
                send(ConnectionsFeature.Action.RefreshPulled)
            },
        ),
    ) {
        SettingsPageScaffold(title = stringResource(R.string.settings_connections_title), store = store) {
            val state = stateOrNull ?: return@SettingsPageScaffold
            when {
                state.integrations != null -> {
                    settingsSection(key = "connected", header = connectedHeader) {
                        val connected = state.connectedIntegrations
                        if (connected.isEmpty()) {
                            SettingsRowFrame {
                                Text(stringResource(R.string.settings_connections_none), style = SettingsText.title, color = OpenCodeTheme.colors.secondaryText)
                            }
                        }
                        connected.forEachIndexed { index, integration ->
                            if (index > 0) SettingsDivider(inset = true)
                            ProviderRow(integration, connectionSummary(integration)) { send(ConnectionsFeature.Action.ProviderSelected(integration.id)) }
                        }
                    }
                    settingsSection(key = "add", footer = footerText(savedFooter)) {
                        SettingsButtonRow(
                            stringResource(R.string.settings_connections_add_provider),
                            onClick = { store.send(SettingsFeature.Action.PagePushed(SettingsPage.AddProvider)) },
                            symbol = SFSymbol.Plus,
                        )
                    }
                }
                state.error != null -> item(key = "error") {
                    OpenCodeContentUnavailable(
                        symbol = SFSymbol.ExclamationmarkTriangle,
                        title = stringResource(R.string.settings_connections_load_failed_title),
                        modifier = Modifier.fillMaxWidth().padding(top = 48.dp),
                        description = state.error,
                        action = stringResource(CoreR.string.common_try_again),
                        onAction = { send(ConnectionsFeature.Action.RefreshPulled) },
                    )
                }
                else -> item(key = "loading") { LoadingRow() }
            }
        }
        PullToRefreshDefaults.Indicator(
            state = refresh,
            isRefreshing = isRefreshing,
            modifier = Modifier.align(Alignment.TopCenter).windowInsetsPadding(WindowInsets.statusBars).padding(top = 64.dp),
        )
    }
    stateOrNull?.let { ConnectProviderSheet(it, send) }
}

/** Settings › Connections › Add Provider: every provider the server can connect, with search. */
@Composable
fun AddProviderSettingsView(store: SettingsStore) {
    val connections = rememberConnectionsStore(store)
    val stateOrNull by connections.collectState()
    val send = connections::send
    var query by rememberSaveable { mutableStateOf("") }

    val popularHeader = stringResource(R.string.settings_connections_popular_header)
    val allHeader = stringResource(R.string.settings_connections_all_header)

    SettingsPageScaffold(title = stringResource(R.string.settings_connections_add_provider), store = store) {
        val state = stateOrNull ?: return@SettingsPageScaffold
        val integrations = state.integrations
        if (integrations == null) {
            item(key = "loading") { LoadingRow() }
            return@SettingsPageScaffold
        }
        if (integrations.isEmpty()) {
            item(key = "empty") {
                OpenCodeContentUnavailable(SFSymbol.KeyFill, stringResource(R.string.settings_connections_no_providers), Modifier.fillMaxWidth().padding(top = 48.dp))
            }
            return@SettingsPageScaffold
        }
        item(key = "search") {
            OpenCodeSearchField(
                value = query,
                onValueChange = { query = it },
                placeholder = stringResource(R.string.settings_connections_search_placeholder),
                modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
            )
        }
        val pick: (OpenCodeIntegration) -> Unit = { send(ConnectionsFeature.Action.ProviderSelected(it.id)) }
        if (query.isBlank()) {
            val popular = state.popularIntegrations
            if (popular.isNotEmpty()) {
                settingsSection(key = "popular", header = popularHeader) { ProviderRows(popular, pick) }
            }
            val others = state.otherIntegrations
            if (others.isNotEmpty()) {
                settingsSection(key = "all", header = allHeader) { ProviderRows(others, pick) }
            }
            return@SettingsPageScaffold
        }
        val results = state.searchResults(query)
        if (results.isEmpty()) {
            item(key = "no-results") {
                OpenCodeContentUnavailable(SFSymbol.Magnifyingglass, stringResource(R.string.settings_connections_no_results), Modifier.fillMaxWidth().padding(top = 48.dp))
            }
        } else {
            settingsSection(key = "results") { ProviderRows(results, pick) }
        }
    }
    stateOrNull?.let { ConnectProviderSheet(it, send) }
}

@Composable
private fun LoadingRow() {
    Box(Modifier.fillMaxWidth().heightIn(min = 240.dp), contentAlignment = Alignment.Center) {
        CircularProgressIndicator()
    }
}

@Composable
private fun ProviderRows(integrations: List<OpenCodeIntegration>, pick: (OpenCodeIntegration) -> Unit) {
    integrations.forEachIndexed { index, integration ->
        if (index > 0) SettingsDivider(inset = true)
        ProviderRow(integration, pickerSubtitle(integration)) { pick(integration) }
    }
}

@Composable
private fun ProviderRow(integration: OpenCodeIntegration, summary: String?, onClick: () -> Unit) {
    SettingsRowFrame(onClick = onClick) {
        BrandTile(ServerBrand.provider(integration.id, integration.name), size = 32.dp)
        SettingsRowText(integration.name, summary, Modifier.weight(1f))
        if (integration.isConnected) {
            OpenCodeIcon(
                SFSymbol.CheckmarkCircleFill,
                contentDescription = stringResource(R.string.settings_connections_status_connected),
                size = 20.dp,
                tint = SettingsTint.Green.color(),
            )
        }
    }
}

@Composable
private fun connectionSummary(integration: OpenCodeIntegration): String? {
    val accounts = integration.accounts
    if (accounts.isEmpty()) return null
    if (accounts.size > 1) return pluralStringResource(R.plurals.settings_connections_count, accounts.size, accounts.size)
    val subtitle = accounts[0].subtitle
    if (subtitle != null && !subtitle.equals(integration.name, ignoreCase = true)) return subtitle
    return accounts[0].methodTitle
}

@Composable
private fun pickerSubtitle(integration: OpenCodeIntegration): String {
    val summary = connectionSummary(integration)
    if (summary != null) return summary
    if (!integration.connectsHere) return stringResource(R.string.settings_connections_computer_only)
    val hasSignIn = integration.methods.any { it is OpenCodeIntegration.Method.OAuth }
    val hasKey = integration.methods.any { it is OpenCodeIntegration.Method.Key }
    if (hasSignIn && hasKey) return stringResource(R.string.settings_connections_methods_sign_in_and_key)
    if (hasSignIn) return stringResource(R.string.settings_connections_method_sign_in)
    return stringResource(R.string.settings_connections_api_key)
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ConnectProviderSheet(state: ConnectionsFeature.State, send: (ConnectionsFeature.Action) -> Unit) {
    val integration = state.selectedProviderID?.let(state::integration) ?: return
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val scope = rememberCoroutineScope()
    val dismiss = { send(ConnectionsFeature.Action.ProviderSelected(null)) }
    ModalBottomSheet(
        onDismissRequest = dismiss,
        sheetState = sheetState,
        containerColor = OpenCodeTheme.colors.groupedCanvas,
        dragHandle = { OpenCodeSheetHandle() },
        shape = OpenCodeShape.sheetTop,
    ) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(bottom = 24.dp)) {
            TrayHeader(
                title = integration.name,
                subtitle = stringResource(if (integration.isConnected) R.string.settings_connections_status_connected else R.string.settings_connections_status_not_connected),
                onClose = { scope.launch { sheetState.hide() }.invokeOnCompletion { dismiss() } },
            )
            Column(Modifier.padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (state.connected == integration.id) {
                    StatusLine(SFSymbol.CheckmarkCircleFill, SettingsTint.Green.color(), stringResource(R.string.settings_connections_connected_banner, integration.name))
                }
                val failure = state.failure
                if (failure != null && failure.integrationID == integration.id) {
                    StatusLine(SFSymbol.ExclamationmarkCircleFill, OpenCodeTheme.colors.danger, failure.message)
                }
            }
            if (integration.accounts.isNotEmpty()) {
                SettingsSection(header = stringResource(R.string.settings_connections_current_header)) {
                    integration.accounts.forEachIndexed { index, account ->
                        if (index > 0) SettingsDivider()
                        SettingsValueRow(account.subtitle ?: stringResource(R.string.settings_connections_account_default), account.methodTitle)
                    }
                }
            }
            val signIn = state.signIn
            if (signIn != null && signIn.integrationID == integration.id) {
                ActiveSignIn(state, signIn, integration, send)
            } else {
                ConnectMethods(state, integration, send)
            }
        }
    }
}

@Composable
private fun StatusLine(symbol: SFSymbol, color: Color, text: String) {
    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
        OpenCodeIcon(symbol, contentDescription = null, size = 16.dp, tint = color)
        SelectionContainer {
            Text(text, style = OpenCodeTextStyles.footnote.copy(fontWeight = FontWeight.Medium), color = color)
        }
    }
}

@Composable
private fun ConnectMethods(state: ConnectionsFeature.State, integration: OpenCodeIntegration, send: (ConnectionsFeature.Action) -> Unit) {
    val server = state.server.friendlyName
    val connecting = state.connecting
    val hasSignIn = integration.methods.any { it is OpenCodeIntegration.Method.OAuth }
    val computerOnly = mutableListOf<String>()
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        for (method in integration.methods) {
            when (method) {
                is OpenCodeIntegration.Method.OAuth -> {
                    OpenCodePrimaryButton(
                        onClick = { send(ConnectionsFeature.Action.SignInTapped(integration.id, method.id)) },
                        modifier = Modifier.fillMaxWidth(),
                        enabled = connecting == null,
                    ) {
                        if (connecting?.methodID == method.id) {
                            CircularProgressIndicator(Modifier.padding(end = 8.dp).size(16.dp), strokeWidth = 2.dp)
                        }
                        Text(method.label, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                    SettingsFooterText(stringResource(R.string.settings_connections_sign_in_footer, integration.name, server))
                }
                is OpenCodeIntegration.Method.Key -> KeyMethod(state, integration, method, primary = !hasSignIn, send)
                is OpenCodeIntegration.Method.ComputerOnly -> computerOnly += method.label ?: stringResource(R.string.settings_connections_api_key)
            }
        }
        if (computerOnly.isNotEmpty() || integration.methods.isEmpty()) {
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
                OpenCodeIcon(SFSymbol.Desktopcomputer, contentDescription = null, size = 22.dp, tint = OpenCodeTheme.colors.secondaryText)
                Text(stringResource(R.string.settings_connections_computer_only), style = SettingsText.title, color = OpenCodeTheme.colors.text)
            }
            SettingsFooterText(
                if (computerOnly.isEmpty()) {
                    stringResource(R.string.settings_connections_computer_only_footer, server, integration.name)
                } else {
                    stringResource(R.string.settings_connections_computer_only_methods_footer, server, computerOnly.joinToString(", "))
                },
            )
        }
    }
}

@Composable
private fun KeyMethod(
    state: ConnectionsFeature.State,
    integration: OpenCodeIntegration,
    method: OpenCodeIntegration.Method.Key,
    primary: Boolean,
    send: (ConnectionsFeature.Action) -> Unit,
) {
    // The key is a credential: it is never saved with the page's state, and screenshots leave it out.
    var key by remember { mutableStateOf("") }
    val focus = LocalFocusManager.current
    LaunchedEffect(state.connected) {
        if (state.connected == integration.id) {
            key = ""
            focus.clearFocus()
        }
    }
    HidesFromScreenshots()
    val save = { send(ConnectionsFeature.Action.KeySubmitted(integration.id, key)) }
    val enabled = key.isNotBlank() && state.connecting == null
    OpenCodeTextField(
        value = key,
        onValueChange = { key = it },
        modifier = Modifier.fillMaxWidth(),
        label = method.label ?: stringResource(R.string.settings_connections_api_key),
        singleLine = true,
        visualTransformation = PasswordVisualTransformation(),
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false, imeAction = ImeAction.Done),
        keyboardActions = KeyboardActions(onDone = { save() }),
    )
    val saveTitle = stringResource(R.string.settings_connections_save_key)
    val saveModifier = Modifier.fillMaxWidth()
    if (primary) {
        OpenCodePrimaryButton(saveTitle, onClick = save, modifier = saveModifier, enabled = enabled)
    } else {
        OpenCodeSecondaryButton(saveTitle, onClick = save, modifier = saveModifier, enabled = enabled)
    }
    SettingsFooterText(stringResource(R.string.settings_connections_key_footer, state.server.friendlyName, ThisDevice.name))
}

@Composable
private fun ActiveSignIn(
    state: ConnectionsFeature.State,
    signIn: ConnectionsFeature.SignIn,
    integration: OpenCodeIntegration,
    send: (ConnectionsFeature.Action) -> Unit,
) {
    val isCode = signIn.attempt.mode == OpenCodeOAuthAttempt.Mode.Code
    val takesCode = isCode || signIn.attempt.paste
    var code by remember(signIn.attempt.attemptID) { mutableStateOf("") }
    HidesFromScreenshots(shown = takesCode)
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
            CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
            Text(
                stringResource(if (isCode) R.string.settings_connections_sign_in_enter_code else R.string.settings_connections_sign_in_waiting),
                style = SettingsText.title,
                color = OpenCodeTheme.colors.text,
            )
        }
        if (signIn.attempt.instructions.isNotEmpty()) {
            SelectionContainer {
                Text(signIn.attempt.instructions, style = OpenCodeTextStyles.footnote, color = OpenCodeTheme.colors.secondaryText)
            }
        }
        if (takesCode) {
            OpenCodeTextField(
                value = code,
                onValueChange = { code = it },
                modifier = Modifier.fillMaxWidth(),
                label = stringResource(if (isCode) R.string.settings_connections_code_label else R.string.settings_connections_redirect_label),
                singleLine = true,
                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false),
            )
            OpenCodeSecondaryButton(
                stringResource(if (isCode) R.string.settings_connections_submit_code else R.string.settings_connections_complete_sign_in),
                onClick = { send(ConnectionsFeature.Action.CodeSubmitted(code)) },
                modifier = Modifier.fillMaxWidth(),
                enabled = code.isNotBlank() && !state.isSubmittingCode,
            )
        }
        SettingsFooterText(stringResource(R.string.settings_connections_sign_in_active_footer, integration.name))
        OpenCodePrimaryButton(
            stringResource(R.string.settings_connections_open_sign_in),
            onClick = { send(ConnectionsFeature.Action.ReopenSignInURLTapped) },
            modifier = Modifier.fillMaxWidth(),
        )
        OpenCodeSecondaryButton(
            stringResource(R.string.settings_connections_cancel_sign_in),
            onClick = { send(ConnectionsFeature.Action.SignInCancelled) },
            modifier = Modifier.fillMaxWidth(),
            role = OpenCodeButtonRole.Destructive,
        )
    }
}