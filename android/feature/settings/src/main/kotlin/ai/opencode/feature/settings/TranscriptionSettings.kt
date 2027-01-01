package ai.opencode.feature.settings

import ai.opencode.core.R as CoreR
import ai.opencode.core.dependencies.Dependency
import ai.opencode.core.motion.MotionRole
import ai.opencode.core.motion.rememberReduceMotion
import ai.opencode.core.sharing.shared
import ai.opencode.core.store.Effect
import ai.opencode.core.store.Reduced
import ai.opencode.core.store.Reducer
import ai.opencode.core.store.cancellable
import ai.opencode.core.store.observe
import ai.opencode.core.store.scope
import ai.opencode.core.strings.localized
import ai.opencode.core.ui.OpenCodeContentUnavailable
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodeSearchField
import ai.opencode.core.ui.OpenCodeTextField
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.ProviderIcon
import ai.opencode.core.ui.SFSymbol
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.R as ServerR
import ai.opencode.server.model.ModelSearch
import ai.opencode.server.model.ModelVariant
import ai.opencode.server.model.OpenCodeModel
import ai.opencode.server.model.OpenCodeModelRef
import ai.opencode.server.model.ResolvedTranscription
import ai.opencode.server.model.TranscriptionModel
import ai.opencode.server.model.TranscriptionSettings
import ai.opencode.server.model.TranscriptionSupport
import ai.opencode.server.model.findModel
import ai.opencode.server.model.resolveTranscription
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextDirection
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope

class TranscriptionSettingsFeature : Reducer<TranscriptionSettingsFeature.State, TranscriptionSettingsFeature.Action> {
    data class State(
        val server: OpenCodeServer,
        val models: List<TranscriptionModel> = emptyList(),
        val support: TranscriptionSupport = TranscriptionSupport.Unknown,
        val isLoading: Boolean = false,
        val loadError: String? = null,
    )

    sealed interface Action {
        data object Task : Action
        data class Loaded(val support: TranscriptionSupport, val models: Result<List<TranscriptionModel>>) : Action
        data class ModelPicked(val model: OpenCodeModelRef?) : Action
        data class VariantPicked(val variant: String?) : Action
        data class LanguageChanged(val value: String) : Action
        data class PromptChanged(val value: String) : Action
    }

    private val openCodeClient by Dependency(OpenCodeClient)

    private object LoadID

    override fun reduce(state: State, action: Action): Reduced<State, Action> = when (action) {
        Action.Task -> {
            val server = state.server
            val client = openCodeClient
            Reduced(
                state.copy(isLoading = true, loadError = null),
                Effect.run<Action> { send ->
                    val loaded = try {
                        coroutineScope {
                            val support = async {
                                try {
                                    client.transcriptionSupport(server)
                                } catch (cancellation: CancellationException) {
                                    throw cancellation
                                } catch (_: Exception) {
                                    TranscriptionSupport.Unknown
                                }
                            }
                            val models = async {
                                try {
                                    Result.success(client.transcriptionModels(server, null))
                                } catch (cancellation: CancellationException) {
                                    throw cancellation
                                } catch (error: Exception) {
                                    Result.failure(error)
                                }
                            }
                            Action.Loaded(support.await(), models.await())
                        }
                    } catch (cancellation: CancellationException) {
                        throw cancellation
                    } catch (error: Exception) {
                        Action.Loaded(TranscriptionSupport.Unknown, Result.failure(error))
                    }
                    send(loaded)
                }.cancellable(LoadID, cancelInFlight = true),
            )
        }
        is Action.Loaded -> if (action.support == TranscriptionSupport.Unsupported) {
            Reduced(state.copy(isLoading = false, support = TranscriptionSupport.Unsupported, models = emptyList(), loadError = null))
        } else {
            action.models.fold(
                onSuccess = { models ->
                    Reduced(state.copy(isLoading = false, support = action.support, models = models, loadError = null))
                },
                onFailure = { error ->
                    Reduced(state.copy(isLoading = false, support = action.support, loadError = error.message ?: localized(R.string.settings_models_load_failed_title)))
                },
            )
        }
        is Action.ModelPicked -> updateSettings(state) { it.copy(model = action.model) }
        is Action.VariantPicked -> updateSettings(state) { current ->
            val model = current.model
            if (model != null) {
                current.copy(model = model.copy(variant = action.variant))
            } else {
                val resolved = resolveTranscription(current, state.models)
                val base = resolved.model?.let { state.models.findModel(it)?.model?.ref ?: it } ?: return@updateSettings current
                current.copy(model = base.copy(variant = action.variant))
            }
        }
        is Action.LanguageChanged -> updateSettings(state) { it.copy(language = action.value.takeIf { value -> value.isNotBlank() }) }
        is Action.PromptChanged -> updateSettings(state) { it.copy(prompt = action.value.takeIf { value -> value.isNotBlank() }) }
    }

    private fun updateSettings(
        state: State,
        transform: (TranscriptionSettings) -> TranscriptionSettings,
    ): Reduced<State, Action> {
        val store = shared(TranscriptionSettings.byServer)
        val id = state.server.persistenceID
        val current = store.value[id] ?: TranscriptionSettings()
        val next = transform(current)
        if (next != current) {
            store.update { map -> if (next.isEmpty) map - id else map + (id to next) }
        }
        return Reduced(state)
    }
}

private typealias TranscriptionStore = ai.opencode.core.store.StoreOf<TranscriptionSettingsFeature.State, TranscriptionSettingsFeature.Action>

@Composable
private fun rememberTranscriptionStore(store: SettingsStore): TranscriptionStore = remember(store) {
    store.scope<SettingsFeature.State, SettingsFeature.Action, TranscriptionSettingsFeature.State, TranscriptionSettingsFeature.Action>(
        state = { it.transcription ?: TranscriptionSettingsFeature.State(it.server ?: placeholderServer) },
        action = { SettingsFeature.Action.Transcription(it) },
    )
}

private val placeholderServer = OpenCodeServer(url = "", username = "", password = "")

private fun modelDisplayName(ref: OpenCodeModelRef, entry: TranscriptionModel?): String {
    val base = entry?.model?.name ?: ref.id
    val variant = ref.variant
    return if (variant != null) "$base · ${ModelVariant.label(variant)}" else base
}

@Composable
fun TranscriptionSettingsRows(store: SettingsStore) {
    val hasServer by store.observe { it.server != null }
    if (!hasServer) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp)) {
            SettingsFooterText(stringResource(R.string.settings_transcription_no_server))
        }
    } else {
        val childStore = rememberTranscriptionStore(store)
        val state by childStore.observe { it }
        val byServer by remember { shared(TranscriptionSettings.byServer).flow }.collectAsState()
        LaunchedEffect(childStore, state.server.persistenceID) {
            if (!state.isLoading && state.models.isEmpty() && state.loadError == null && state.support != TranscriptionSupport.Unsupported) {
                childStore.send(TranscriptionSettingsFeature.Action.Task)
            }
        }

        if (state.support == TranscriptionSupport.Unsupported) {
            Column(Modifier.fillMaxWidth()) {
                Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp)) {
                    SettingsFooterText(stringResource(ServerR.string.server_error_transcription_unsupported))
                }
                SettingsDivider()
                SettingsButtonRow(
                    stringResource(CoreR.string.common_try_again),
                    onClick = { childStore.send(TranscriptionSettingsFeature.Action.Task) },
                )
            }
        } else {
            val settings = byServer[state.server.persistenceID] ?: TranscriptionSettings()
            val resolved = resolveTranscription(settings, state.models)
            val resolvedEntry = resolved.model?.let { state.models.findModel(it) }
            val localModel = settings.model
            val resolvedModel = resolved.model
            val modelSummary = when {
                localModel != null -> modelDisplayName(localModel, resolvedEntry)
                resolvedModel != null -> stringResource(
                    R.string.settings_transcription_default_with_model,
                    modelDisplayName(resolvedModel, resolvedEntry),
                )
                !state.isLoading && state.loadError == null && resolved.source == ResolvedTranscription.Source.None ->
                    stringResource(R.string.settings_transcription_model_missing)
                else -> stringResource(R.string.settings_connections_account_default)
            }
            val variants = resolvedEntry?.model?.variants.orEmpty()
            val currentVariant = resolved.model?.variant
            val sortedVariants = ModelVariant.sorted(variants)

            Column(Modifier.fillMaxWidth()) {
                SettingsRowFrame(
                    modifier = Modifier.testTag("transcription-model-row"),
                    onClick = { store.send(SettingsFeature.Action.PagePushed(SettingsPage.TranscriptionModel)) },
                ) {
                    SettingsRowText(stringResource(R.string.settings_transcription_model), modelSummary, modifier = Modifier.weight(1f))
                    OpenCodeIcon(
                        SFSymbol.ChevronRight,
                        contentDescription = null,
                        size = 16.dp,
                        tint = OpenCodeTheme.colors.tertiaryText,
                    )
                }
                if (sortedVariants.isNotEmpty() || currentVariant != null) {
                    SettingsDivider()
                    val lowestChatVariant = if (resolvedEntry != null && !resolvedEntry.isDedicated) sortedVariants.firstOrNull() else null
                    val recommendedCaption = stringResource(R.string.settings_connections_recommended)
                    val options = buildList<SettingsMenuOption<String?>> {
                        add(SettingsMenuOption(null, stringResource(R.string.settings_connections_account_default)))
                        for (variant in sortedVariants) {
                            add(SettingsMenuOption(variant, ModelVariant.label(variant), caption = if (variant == lowestChatVariant) recommendedCaption else null))
                        }
                        if (currentVariant != null && currentVariant !in sortedVariants) {
                            add(SettingsMenuOption(currentVariant, ModelVariant.label(currentVariant)))
                        }
                    }
                    SettingsMenuRow(
                        title = stringResource(R.string.settings_transcription_variant),
                        value = currentVariant?.let { ModelVariant.label(it) } ?: stringResource(R.string.settings_connections_account_default),
                        selection = currentVariant,
                        options = options,
                        onSelect = { childStore.send(TranscriptionSettingsFeature.Action.VariantPicked(it)) },
                        modifier = Modifier.testTag("transcription-variant-row"),
                    )
                }
                state.loadError?.let { error ->
                    SettingsDivider()
                    SettingsValueRow(stringResource(R.string.settings_models_load_failed_title), error)
                    SettingsDivider()
                    SettingsButtonRow(
                        stringResource(CoreR.string.common_try_again),
                        onClick = { childStore.send(TranscriptionSettingsFeature.Action.Task) },
                    )
                }
                val reduceMotion = rememberReduceMotion()
                var advancedOpen by rememberSaveable(state.server.persistenceID) {
                    mutableStateOf(!settings.language.isNullOrBlank() || !settings.prompt.isNullOrBlank())
                }
                val chevronSign = if (LocalLayoutDirection.current == LayoutDirection.Rtl) -1f else 1f
                val rotation by animateFloatAsState(
                    if (advancedOpen) 90f * chevronSign else 0f,
                    if (reduceMotion) snap() else MotionRole.Layout.animation(),
                    label = "transcription-advanced-chevron",
                )
                SettingsDivider()
                SettingsRowFrame(
                    modifier = Modifier
                        .toggleable(value = advancedOpen, role = Role.Button, onValueChange = { advancedOpen = it })
                        .testTag("transcription-advanced-toggle"),
                    onClick = null,
                ) {
                    Text(
                        stringResource(R.string.settings_transcription_advanced),
                        style = SettingsText.title,
                        color = OpenCodeTheme.colors.text,
                        modifier = Modifier.weight(1f),
                    )
                    OpenCodeIcon(
                        SFSymbol.ChevronRight,
                        contentDescription = null,
                        size = 18.dp,
                        tint = OpenCodeTheme.colors.tertiaryText,
                        modifier = Modifier.rotate(rotation),
                    )
                }
                if (advancedOpen) {
                    SettingsDivider()
                    Column(
                        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Text(stringResource(R.string.settings_transcription_language), style = SettingsText.title, color = OpenCodeTheme.colors.text)
                        OpenCodeTextField(
                            value = settings.language.orEmpty(),
                            onValueChange = { childStore.send(TranscriptionSettingsFeature.Action.LanguageChanged(it)) },
                            modifier = Modifier.fillMaxWidth(),
                            placeholder = stringResource(R.string.settings_transcription_language_placeholder),
                            singleLine = true,
                            keyboardOptions = KeyboardOptions(autoCorrectEnabled = false),
                            textStyle = SettingsText.title.copy(textDirection = TextDirection.Ltr),
                        )
                        SettingsFooterText(stringResource(R.string.settings_transcription_language_footer))
                    }
                    SettingsDivider()
                    Column(
                        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Text(stringResource(R.string.settings_transcription_prompt), style = SettingsText.title, color = OpenCodeTheme.colors.text)
                        OpenCodeTextField(
                            value = settings.prompt.orEmpty(),
                            onValueChange = { childStore.send(TranscriptionSettingsFeature.Action.PromptChanged(it)) },
                            modifier = Modifier.fillMaxWidth(),
                            placeholder = stringResource(R.string.settings_transcription_prompt_placeholder),
                            singleLine = false,
                            minLines = 3,
                            maxLines = 6,
                        )
                        SettingsFooterText(stringResource(R.string.settings_transcription_prompt_footer))
                    }
                }
            }
        }
    }
}

@Composable
fun TranscriptionModelPickerView(store: SettingsStore) {
    val childStore = rememberTranscriptionStore(store)
    val state by childStore.observe { it }
    val byServer by remember { shared(TranscriptionSettings.byServer).flow }.collectAsState()
    val settings = byServer[state.server.persistenceID] ?: TranscriptionSettings()
    LaunchedEffect(childStore) {
        if (!state.isLoading && state.models.isEmpty() && state.loadError == null && state.support != TranscriptionSupport.Unsupported) {
            childStore.send(TranscriptionSettingsFeature.Action.Task)
        }
    }

    var query by rememberSaveable { mutableStateOf("") }
    val isUnsupported = state.support == TranscriptionSupport.Unsupported

    Box(Modifier.fillMaxSize()) {
        SettingsPageScaffold(title = stringResource(R.string.settings_transcription_model), store = store) {
            item(key = "search") {
                OpenCodeSearchField(
                    value = query,
                    onValueChange = { query = it },
                    placeholder = stringResource(R.string.settings_models_search_placeholder),
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
                )
            }
            val contentReady = !isUnsupported && (state.models.isNotEmpty() || (!state.isLoading && state.loadError == null))
            if (contentReady) {
                val defaultModel = resolveTranscription(TranscriptionSettings(), state.models).model
                if (query.isBlank() && defaultModel != null) {
                    settingsSection(key = "default") {
                        SettingsRowFrame(
                            modifier = Modifier
                                .semantics(mergeDescendants = true) { selected = settings.model == null }
                                .testTag("transcription-default"),
                            onClick = {
                                childStore.send(TranscriptionSettingsFeature.Action.ModelPicked(null))
                                store.send(SettingsFeature.Action.BackTapped)
                            },
                            role = Role.RadioButton,
                        ) {
                            SettingsRowText(
                                stringResource(R.string.settings_connections_account_default),
                                modelDisplayName(defaultModel, state.models.findModel(defaultModel)),
                                modifier = Modifier.weight(1f),
                            )
                            PickerCheckmark(settings.model == null)
                        }
                    }
                }
                val candidates = buildList {
                    addAll(state.models)
                    val saved = settings.model
                    if (saved != null && state.models.findModel(saved) == null) {
                        add(
                            TranscriptionModel(
                                model = OpenCodeModel(
                                    modelID = saved.id,
                                    providerID = saved.providerID,
                                    name = saved.id,
                                    variants = listOfNotNull(saved.variant),
                                ),
                                isDedicated = false,
                            ),
                        )
                    }
                }
                val ranked = if (query.isBlank()) {
                    candidates
                } else {
                    val byId = candidates.associateBy { it.model.id }
                    ModelSearch.rank(candidates.map { it.model }, query, emptySet()).mapNotNull { byId[it.id] }
                }
                val groups = LinkedHashMap<String, MutableList<TranscriptionModel>>()
                for (entry in ranked) groups.getOrPut(entry.model.providerTitle) { mutableListOf() }.add(entry)
                if (candidates.isEmpty() && query.isBlank()) {
                    item(key = "no-models") {
                        OpenCodeContentUnavailable(
                            symbol = SFSymbol.Waveform,
                            title = stringResource(R.string.settings_transcription_no_models),
                            description = stringResource(R.string.settings_transcription_no_models_description),
                            action = stringResource(CoreR.string.common_try_again),
                            onAction = { childStore.send(TranscriptionSettingsFeature.Action.Task) },
                        )
                    }
                } else if (ranked.isEmpty() && query.isNotBlank()) {
                    item(key = "no-match") {
                        OpenCodeContentUnavailable(
                            symbol = SFSymbol.Magnifyingglass,
                            title = stringResource(R.string.settings_transcription_no_matching_models),
                        )
                    }
                } else {
                    for ((providerTitle, entries) in groups) {
                        settingsSection(key = "provider-$providerTitle", header = providerTitle) {
                            entries.forEachIndexed { index, entry ->
                                if (index > 0) SettingsDivider(inset = true)
                                val ref = settings.model
                                val isSelected = ref != null && (
                                    entry.model.matches(ref) ||
                                        (entry.model.providerID == ref.providerID && entry.model.modelID == ref.id)
                                    )
                                val isRecommended = entry.model.providerID == TranscriptionSettings.DEFAULT_PROVIDER_ID &&
                                    (entry.model.key == TranscriptionSettings.DEFAULT_MODEL_ID || entry.model.modelID == TranscriptionSettings.DEFAULT_MODEL_ID)
                                val caption = if (isRecommended) stringResource(R.string.settings_connections_recommended) else null
                                SettingsRowFrame(
                                    modifier = Modifier
                                        .semantics(mergeDescendants = true) { selected = isSelected }
                                        .testTag("transcription-option-" + entry.model.id),
                                    onClick = {
                                        childStore.send(TranscriptionSettingsFeature.Action.ModelPicked(entry.model.ref(entry.defaultPickedVariant)))
                                        store.send(SettingsFeature.Action.BackTapped)
                                    },
                                    role = Role.RadioButton,
                                ) {
                                    ProviderIcon(
                                        entry.model.providerID,
                                        Modifier.size(20.dp),
                                        entry.model.canonicalProviderID,
                                        tint = OpenCodeTheme.colors.secondaryText,
                                    )
                                    SettingsRowText(entry.model.name, caption, modifier = Modifier.weight(1f))
                                    PickerCheckmark(isSelected)
                                }
                            }
                        }
                    }
                }
            }
        }
        if (state.isLoading && state.models.isEmpty()) {
            CircularProgressIndicator(Modifier.align(Alignment.Center))
        } else if (isUnsupported) {
            OpenCodeContentUnavailable(
                symbol = SFSymbol.ExclamationmarkTriangle,
                title = stringResource(R.string.settings_sessions_remote_dictation),
                modifier = Modifier.align(Alignment.Center),
                description = stringResource(ServerR.string.server_error_transcription_unsupported),
                action = stringResource(CoreR.string.common_try_again),
                onAction = { childStore.send(TranscriptionSettingsFeature.Action.Task) },
            )
        } else if (state.loadError != null && state.models.isEmpty()) {
            OpenCodeContentUnavailable(
                symbol = SFSymbol.ExclamationmarkTriangle,
                title = stringResource(R.string.settings_models_load_failed_title),
                modifier = Modifier.align(Alignment.Center),
                description = state.loadError,
                action = stringResource(CoreR.string.common_try_again),
                onAction = { childStore.send(TranscriptionSettingsFeature.Action.Task) },
            )
        }
    }
}

@Composable
private fun PickerCheckmark(selected: Boolean) {
    Box(Modifier.size(20.dp), contentAlignment = Alignment.Center) {
        if (selected) {
            OpenCodeIcon(SFSymbol.Checkmark, contentDescription = null, size = 20.dp, tint = OpenCodeTheme.colors.selection)
        }
    }
}
