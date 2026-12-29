package ai.opencode.feature.settings

import ai.opencode.core.haptics.HapticsClient
import ai.opencode.core.sharing.SharedStore
import ai.opencode.core.store.TestStore
import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.feature.settings.ModelVisibilityFeature.Action
import ai.opencode.feature.settings.ModelVisibilityFeature.State
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.ModelVisibility
import ai.opencode.server.model.OpenCodeModel
import ai.opencode.server.model.OpenCodeModelCatalog
import ai.opencode.server.model.OpenCodeModelRef
import ai.opencode.server.model.TranscriptionModel
import ai.opencode.server.model.TranscriptionSettings
import ai.opencode.server.model.TranscriptionSupport
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

/**
 * The "Settings › Models" section (`ModelVisibilitySettingsFeature` → Android's
 * [ModelVisibilityFeature]).
 *
 * Android's state reads it live from the shared key, so each step checks the key after the send.
 */
class ModelVisibilityTests {
    @get:Rule val isolation = TestIsolationRule()

    private val server = OpenCodeServer(url = "http://localhost:9", username = "", password = "")

    private val cirrus = OpenCodeModel(modelID = "cirrus-4", providerID = "opencode", name = "Cirrus 4")
    private val mini = OpenCodeModel(modelID = "cirrus-4-mini", providerID = "opencode", name = "Cirrus 4 Mini")
    private val router = OpenCodeModel(modelID = "vendor/cirrus-4", providerID = "openrouter", name = "Cirrus 4")
    private val basalt = OpenCodeModel(modelID = "basalt-pro", providerID = "halcyon", name = "Basalt Pro")
    private val catalog get() = listOf(cirrus, mini, router, basalt)

    private val key = ModelVisibility.modelVisibilityByServer

    @Test fun settingsTogglesWriteThisServersChoice() = runTest {
        val shared = SettingsTestShared()
        val models = catalog
        val store = TestStore(State(server), ModelVisibilityFeature(), this) {
            this[SharedStore] = shared.store
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                modelCatalog = { _, directory ->
                    assertNull(directory)
                    OpenCodeModelCatalog(models = models, defaultModel = null)
                },
            )
            this[HapticsClient] = HapticsRecorder().client
        }
        val id = server.persistenceID

        store.send(Action.Task) { it.copy(isLoading = true) }
        store.receive(Action.ModelsLoaded(Result.success(OpenCodeModelCatalog(models, null)))) { it.copy(isLoading = false, models = catalog) }
        assertEquals(listOf("opencode", "openrouter", "halcyon"), store.state.providers.map { it.id })

        store.send(Action.ModelToggled(mini, on = false))
        assertEquals(mapOf(id to ModelVisibility(hiddenModelIDs = setOf(mini.id))), shared.get(key))
        store.withDependencies { assertEquals("1 of 2", store.state.summary(store.state.providers[0])) }

        store.send(Action.ProviderToggled("halcyon", shown = false))
        assertEquals(mapOf(id to ModelVisibility(hiddenProviderIDs = setOf("halcyon"), hiddenModelIDs = setOf(mini.id))), shared.get(key))
        store.withDependencies { assertEquals("Hidden", store.state.summary(store.state.providers[2])) }

        store.send(Action.ModeChanged(ModelVisibility.Mode.onlyShow))
        val onlyShow = ModelVisibility(mode = ModelVisibility.Mode.onlyShow, hiddenProviderIDs = setOf("halcyon"), hiddenModelIDs = setOf(mini.id))
        assertEquals(mapOf(id to onlyShow), shared.get(key))
        store.send(Action.ModelToggled(mini, on = false))
        assertEquals(mapOf(id to onlyShow), shared.get(key))

        store.send(Action.ResetTapped)
        assertEquals(emptyMap<String, ModelVisibility>(), shared.get(key))
        store.send(Action.ResetTapped)
        store.finish()
    }

    @Test fun settingsForgetsUnavailableModelsOnceTheCatalogLoads() = runTest {
        val shared = SettingsTestShared()
        val models = catalog
        val id = server.persistenceID
        val saved = ModelVisibility(
            mode = ModelVisibility.Mode.onlyShow,
            hiddenProviderIDs = setOf("gone-provider"),
            shownModelIDs = setOf("opencode/retired-model", basalt.id),
        )
        shared.set(key, mapOf(id to saved))
        val log = HapticsRecorder()
        val store = TestStore(State(server), ModelVisibilityFeature(), this) {
            this[SharedStore] = shared.store
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(modelCatalog = { _, _ -> OpenCodeModelCatalog(models = models, defaultModel = null) })
            this[HapticsClient] = log.client
        }

        store.withDependencies { assertTrue("Nothing is stale before a catalog loads", store.state.staleEntries().isEmpty) }
        store.send(Action.ForgetUnavailableTapped)
        store.send(Action.Task) { it.copy(isLoading = true) }
        store.receive(Action.ModelsLoaded(Result.success(OpenCodeModelCatalog(models, null)))) { it.copy(isLoading = false, models = models) }
        store.withDependencies { assertEquals(listOf("gone-provider", "opencode/retired-model"), store.state.staleEntries().all) }
        store.send(Action.ForgetUnavailableTapped)
        assertEquals(mapOf(id to ModelVisibility(mode = ModelVisibility.Mode.onlyShow, shownModelIDs = setOf(basalt.id))), shared.get(key))
        store.withDependencies { assertTrue(store.state.staleEntries().isEmpty) }
        store.finish()
        assertEquals(listOf("tap"), log.value)
    }

    @Test fun aFailedCatalogReadMarksNothingStale() = runTest {
        val shared = SettingsTestShared()
        val failure = OpenCodeClientError(message = "The server returned HTTP 502.", statusCode = 502)
        shared.set(key, mapOf(server.persistenceID to ModelVisibility(hiddenModelIDs = setOf(mini.id))))
        val store = TestStore(State(server), ModelVisibilityFeature(), this) {
            this[SharedStore] = shared.store
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(modelCatalog = { _, _ -> throw failure })
        }
        store.send(Action.Task) { it.copy(isLoading = true) }
        store.receive(Action.ModelsLoaded(Result.failure(failure))) { it.copy(isLoading = false, loadError = failure.message) }
        store.withDependencies { assertTrue(store.state.staleEntries().isEmpty) }
        store.finish()
    }

    @Test fun undoingEveryChangeForgetsTheServer() = runTest {
        val shared = SettingsTestShared()
        val store = TestStore(State(server), ModelVisibilityFeature(), this) { this[SharedStore] = shared.store }
        store.send(Action.ModelToggled(mini, on = false))
        assertEquals(mapOf(server.persistenceID to ModelVisibility(hiddenModelIDs = setOf(mini.id))), shared.get(key))
        store.send(Action.ModelToggled(mini, on = true))
        assertEquals(emptyMap<String, ModelVisibility>(), shared.get(key))
        store.finish()
    }

    @Test fun transcriptionSettingsLoadsModelsAndSupport() = runTest {
        val shared = SettingsTestShared()
        val dedicated = TranscriptionModel(OpenCodeModel("whisper-1", "openai", "Whisper"), isDedicated = true)
        val chat = TranscriptionModel(OpenCodeModel("srv-default", "p", "Server Model", variants = listOf("high", "low")), isDedicated = false)
        val loaded = listOf(dedicated, chat)
        val store = TestStore(
            TranscriptionSettingsFeature.State(server),
            TranscriptionSettingsFeature(),
            this,
        ) {
            this[SharedStore] = shared.store
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                transcriptionSupport = { _ -> TranscriptionSupport.Supported },
                transcriptionModels = { _, _ -> loaded },
            )
        }
        store.send(TranscriptionSettingsFeature.Action.Task) { it.copy(isLoading = true, loadError = null) }
        store.receive(TranscriptionSettingsFeature.Action.Loaded(TranscriptionSupport.Supported, Result.success(loaded))) {
            it.copy(isLoading = false, support = TranscriptionSupport.Supported, models = loaded, loadError = null)
        }
        assertEquals(loaded, store.state.models)
        assertEquals(TranscriptionSupport.Supported, store.state.support)
        assertNull(store.state.loadError)
        store.finish()

        val failure = OpenCodeClientError(message = "models failed", statusCode = 503)
        val failing = TestStore(
            TranscriptionSettingsFeature.State(server, support = TranscriptionSupport.Supported, models = loaded),
            TranscriptionSettingsFeature(),
            this,
        ) {
            this[SharedStore] = shared.store
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                transcriptionSupport = { _ -> TranscriptionSupport.Supported },
                transcriptionModels = { _, _ -> throw failure },
            )
        }
        failing.send(TranscriptionSettingsFeature.Action.Task) { it.copy(isLoading = true, loadError = null) }
        failing.receive(TranscriptionSettingsFeature.Action.Loaded(TranscriptionSupport.Supported, Result.failure(failure))) {
            it.copy(isLoading = false, support = TranscriptionSupport.Supported, loadError = failure.message)
        }
        assertEquals(loaded, failing.state.models)
        assertEquals(TranscriptionSupport.Supported, failing.state.support)
        failing.finish()
    }

    @Test fun transcriptionSettingsUnsupportedServerHidesModelsAndLoadError() = runTest {
        val shared = SettingsTestShared()
        val loaded = listOf(TranscriptionModel(OpenCodeModel("whisper-1", "openai", "Whisper"), isDedicated = true))
        val failure = OpenCodeClientError(message = "models failed", statusCode = 503)
        for (throws in listOf(true, false)) {
            val store = TestStore(
                TranscriptionSettingsFeature.State(server, models = loaded, loadError = "stale"),
                TranscriptionSettingsFeature(),
                this,
            ) {
                this[SharedStore] = shared.store
                this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                    transcriptionSupport = { _ -> TranscriptionSupport.Unsupported },
                    transcriptionModels = { _, _ -> if (throws) throw failure else loaded },
                )
            }
            store.send(TranscriptionSettingsFeature.Action.Task) { it.copy(isLoading = true, loadError = null) }
            val models: Result<List<TranscriptionModel>> = if (throws) Result.failure(failure) else Result.success(loaded)
            store.receive(TranscriptionSettingsFeature.Action.Loaded(TranscriptionSupport.Unsupported, models)) {
                it.copy(isLoading = false, support = TranscriptionSupport.Unsupported, models = emptyList(), loadError = null)
            }
            assertEquals(TranscriptionSupport.Unsupported, store.state.support)
            assertTrue(store.state.models.isEmpty())
            assertNull(store.state.loadError)
            store.finish()
        }
    }

    @Test fun transcriptionSettingsPersistsPerServerAndRemovesEmptyEntry() = runTest {
        val shared = SettingsTestShared()
        val settingsKey = TranscriptionSettings.byServer
        val id = server.persistenceID
        val dedicated = TranscriptionModel(OpenCodeModel("whisper-1", "openai", "Whisper"), isDedicated = true)
        val helium = TranscriptionModel(
            OpenCodeModel("gemini-helium", "opencode", "Gemini Helium", variants = listOf("high", "low")),
            isDedicated = false,
        )
        val initial = TranscriptionSettingsFeature.State(
            server,
            models = listOf(dedicated, helium),
            support = TranscriptionSupport.Supported,
        )
        val store = TestStore(initial, TranscriptionSettingsFeature(), this) { this[SharedStore] = shared.store }

        store.send(TranscriptionSettingsFeature.Action.LanguageChanged("fr"))
        assertEquals("fr", shared.get(settingsKey)[id]?.language)
        store.send(TranscriptionSettingsFeature.Action.LanguageChanged("  "))
        assertEquals(emptyMap<String, TranscriptionSettings>(), shared.get(settingsKey))

        store.send(TranscriptionSettingsFeature.Action.VariantPicked("low"))
        assertEquals(OpenCodeModelRef("gemini-helium", "opencode", "low"), shared.get(settingsKey)[id]?.model)
        store.send(TranscriptionSettingsFeature.Action.VariantPicked(null))
        assertEquals(OpenCodeModelRef("gemini-helium", "opencode", null), shared.get(settingsKey)[id]?.model)

        store.send(TranscriptionSettingsFeature.Action.ModelPicked(dedicated.model.ref(dedicated.defaultPickedVariant)))
        assertEquals(OpenCodeModelRef("whisper-1", "openai", null), shared.get(settingsKey)[id]?.model)
        store.send(TranscriptionSettingsFeature.Action.PromptChanged("names"))
        store.send(TranscriptionSettingsFeature.Action.ModelPicked(null))
        assertEquals(TranscriptionSettings(prompt = "names"), shared.get(settingsKey)[id])
        store.send(TranscriptionSettingsFeature.Action.PromptChanged(""))
        assertEquals(emptyMap<String, TranscriptionSettings>(), shared.get(settingsKey))
        store.finish()
    }
}