package ai.opencode.feature.settings

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.TestClock
import ai.opencode.core.haptics.HapticsClient
import ai.opencode.core.store.TestStore
import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.feature.settings.ConnectionsFeature.Action
import ai.opencode.feature.settings.ConnectionsFeature.Connecting
import ai.opencode.feature.settings.ConnectionsFeature.Failure
import ai.opencode.feature.settings.ConnectionsFeature.SignIn
import ai.opencode.feature.settings.ConnectionsFeature.State
import ai.opencode.feature.settings.serverdetails.OpenURLClient
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.OpenCodeAccount
import ai.opencode.server.model.OpenCodeIntegration
import ai.opencode.server.model.OpenCodeOAuthAttempt
import ai.opencode.server.model.OpenCodeOAuthStatus
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.net.URI
import kotlin.time.Duration.Companion.seconds

/** Settings › Connections, where the composer's `/connect` lands. */
class ConnectionsTests {
    @get:Rule val isolation = TestIsolationRule()

    private val server = OpenCodeServer(url = "http://127.0.0.1:4096", username = "opencode", password = "secret")

    private val openAI = OpenCodeIntegration(
        id = "openai",
        name = "OpenAI",
        methods = listOf(
            OpenCodeIntegration.Method.OAuth(id = "chatgpt-token-sharing", label = "Sign in with ChatGPT"),
            OpenCodeIntegration.Method.Key(label = null),
        ),
        accounts = emptyList(),
    )

    private val anthropic = OpenCodeIntegration(
        id = "anthropic",
        name = "Anthropic",
        methods = listOf(OpenCodeIntegration.Method.Key(label = null)),
        accounts = listOf(OpenCodeAccount(integrationID = "anthropic", provider = "Anthropic", label = "default", method = OpenCodeAccount.Method.Key)),
    )

    private val chatGPT = Connecting(integrationID = "openai", methodID = "chatgpt-token-sharing")

    @Test fun savingAPIKeyRefreshesListAndNotifiesModelRefresh() = runTest {
        val submitted = Locked(listOf<Pair<String, String>>())
        val haptics = HapticsRecorder()
        val updatedOpenAI = openAI.copy(
            accounts = listOf(OpenCodeAccount(integrationID = "openai", provider = "OpenAI", label = "OpenAI", method = OpenCodeAccount.Method.Key)),
        )
        val settings = SettingsFeature.State(
            server = server,
            path = listOf(SettingsPage.Connections),
            connections = State(server, integrations = listOf(openAI, anthropic), selectedProviderID = "openai"),
        )
        val store = TestStore(settings, SettingsFeature(), this) {
            this[HapticsClient] = haptics.client
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                connectIntegrationKey = { _, id, key -> submitted.update { it + (id to key) } },
                integrations = { listOf(updatedOpenAI, anthropic) },
            )
        }
        fun page(action: Action) = SettingsFeature.Action.Connections(action)
        fun SettingsFeature.State.page(update: (State) -> State) = copy(connections = connections?.let(update))

        store.send(page(Action.KeySubmitted(integrationID = "openai", key = "  sk-test-123  "))) {
            it.page { c -> c.copy(connecting = Connecting(integrationID = "openai", methodID = "key")) }
        }
        store.receive(page(Action.ConnectFinished("openai", OpenCodeOAuthStatus.Complete))) {
            it.page { c -> c.copy(connecting = null, connected = "openai", isLoading = true) }
        }
        store.receive(SettingsFeature.Action.Delegate(SettingsFeature.SettingsDelegate.ConnectionsChanged))
        store.receive(page(Action.Loaded(listOf(updatedOpenAI, anthropic)))) {
            it.page { c -> c.copy(isLoading = false, integrations = listOf(updatedOpenAI, anthropic)) }
        }
        store.finish()
        assertEquals(listOf("openai" to "sk-test-123"), submitted.value)
        assertEquals(listOf("tap", "success"), haptics.value)
    }

    @Test fun oauthFlowOpensBrowserPollsUntilCompleteAndCanBeCancelled() = runTest {
        val clock = TestClock()
        val opened = Locked(listOf<URI>())
        val polls = Locked(0)
        val cancelled = Locked(listOf<String>())
        val haptics = HapticsRecorder()
        val attempt = OpenCodeOAuthAttempt(
            attemptID = "att_1",
            url = URI("https://auth.openai.com/authorize"),
            instructions = "Complete sign-in in your browser.",
            mode = OpenCodeOAuthAttempt.Mode.Auto,
            paste = true,
        )
        val store = TestStore(State(server, integrations = listOf(openAI), selectedProviderID = "openai"), ConnectionsFeature(), this) {
            this[Clock] = clock
            this[HapticsClient] = haptics.client
            this[OpenURLClient] = OpenURLClient { url -> opened.update { it + url } }
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                startIntegrationOAuthMethod = { _, id, methodID ->
                    assertEquals("openai", id)
                    assertEquals("chatgpt-token-sharing", methodID)
                    attempt
                },
                integrationOAuthStatus = { _, _, _ ->
                    polls.update { it + 1 }
                    if (polls.value >= 2) OpenCodeOAuthStatus.Complete else OpenCodeOAuthStatus.Pending
                },
                cancelIntegrationOAuth = { _, _, attemptID -> cancelled.update { it + attemptID } },
                integrations = { listOf(openAI) },
            )
        }

        val signIn = SignIn(integrationID = "openai", methodID = "chatgpt-token-sharing", attempt = attempt)
        store.send(Action.SignInTapped(integrationID = "openai", methodID = "chatgpt-token-sharing")) { it.copy(connecting = chatGPT) }
        store.receive(Action.SignInStarted(signIn)) { it.copy(signIn = signIn) }

        clock.advance(4.seconds)
        store.receive(Action.ConnectFinished("openai", OpenCodeOAuthStatus.Complete)) {
            it.copy(connecting = null, signIn = null, connected = "openai", isLoading = true)
        }
        store.receive(Action.Loaded(listOf(openAI))) { it.copy(isLoading = false) }
        store.finish()
        assertEquals(listOf(attempt.url), opened.value)
        assertTrue(cancelled.value.isEmpty())
        assertEquals(listOf("tap", "success"), haptics.value)
    }

    @Test fun cancellingSignInStopsPollingAndDeletesAttempt() = runTest {
        val clock = TestClock()
        val polls = Locked(0)
        val cancelled = Locked(listOf<String>())
        val attempt = OpenCodeOAuthAttempt(
            attemptID = "att_cancel",
            url = URI("https://opencode.ai/console/device"),
            instructions = "Enter code: ABCD-1234",
            mode = OpenCodeOAuthAttempt.Mode.Auto,
        )
        val store = TestStore(State(server, integrations = listOf(openAI), selectedProviderID = "openai"), ConnectionsFeature(), this) {
            this[Clock] = clock
            this[HapticsClient] = HapticsRecorder().client
            this[OpenURLClient] = OpenURLClient { }
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                startIntegrationOAuthMethod = { _, _, _ -> attempt },
                integrationOAuthStatus = { _, _, _ ->
                    polls.update { it + 1 }
                    OpenCodeOAuthStatus.Pending
                },
                cancelIntegrationOAuth = { _, _, id -> cancelled.update { it + id } },
            )
        }

        val signIn = SignIn(integrationID = "openai", methodID = "chatgpt-token-sharing", attempt = attempt)
        store.send(Action.SignInTapped(integrationID = "openai", methodID = "chatgpt-token-sharing")) { it.copy(connecting = chatGPT) }
        store.receive(Action.SignInStarted(signIn)) { it.copy(signIn = signIn) }
        clock.advance(2.seconds)
        store.send(Action.SignInCancelled) { it.copy(connecting = null, signIn = null) }
        val pollsAtCancel = polls.value
        clock.advance(30.seconds)
        store.finish()
        assertEquals(pollsAtCancel, polls.value)
        assertEquals(listOf("att_cancel"), cancelled.value)
    }

    @Test fun dismissingSheetWhileOAuthStartsDeletesOrphanedAttemptWithoutOpeningBrowser() = runTest {
        val opened = Locked(listOf<URI>())
        val cancelled = Locked(listOf<String>())
        val startGate = CompletableDeferred<Unit>()
        val attempt = OpenCodeOAuthAttempt(
            attemptID = "att_orphan",
            url = URI("https://auth.openai.com/authorize"),
            instructions = "",
            mode = OpenCodeOAuthAttempt.Mode.Auto,
        )
        val store = TestStore(State(server, integrations = listOf(openAI), selectedProviderID = "openai"), ConnectionsFeature(), this) {
            this[HapticsClient] = HapticsRecorder().client
            this[OpenURLClient] = OpenURLClient { url -> opened.update { it + url } }
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                startIntegrationOAuthMethod = { _, _, _ ->
                    startGate.await()
                    attempt
                },
                cancelIntegrationOAuth = { _, _, id -> cancelled.update { it + id } },
            )
        }

        store.send(Action.SignInTapped(integrationID = "openai", methodID = "chatgpt-token-sharing")) { it.copy(connecting = chatGPT) }
        store.send(Action.ProviderSelected(null)) { it.copy(selectedProviderID = null, connecting = null) }
        startGate.complete(Unit)
        store.finish()
        assertTrue(opened.value.isEmpty())

        // A sign-in that started just as the sheet closed is dropped on the server, and no page opens.
        store.send(Action.SignInStarted(SignIn(integrationID = "openai", methodID = "chatgpt-token-sharing", attempt = attempt)))
        store.finish()
        assertTrue(opened.value.isEmpty())
        assertEquals(listOf("att_orphan"), cancelled.value)
    }

    @Test fun failedCodeSubmitKeepsSignInAliveForRetry() = runTest {
        val attempt = OpenCodeOAuthAttempt(
            attemptID = "att_code",
            url = URI("https://example.com/oauth"),
            instructions = "Paste the code.",
            mode = OpenCodeOAuthAttempt.Mode.Code,
        )
        val signIn = SignIn(integrationID = "openai", methodID = "chatgpt-token-sharing", attempt = attempt)
        val initial = State(server, integrations = listOf(openAI), selectedProviderID = "openai", connecting = chatGPT, signIn = signIn)
        var rejects = true
        val store = TestStore(initial, ConnectionsFeature(), this) {
            this[HapticsClient] = HapticsRecorder().client
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                completeIntegrationOAuth = { _, _, _, _ -> if (rejects) throw OpenCodeClientError("Invalid code") },
                integrationOAuthStatus = { _, _, _ -> OpenCodeOAuthStatus.Failed("Invalid code") },
            )
        }

        store.send(Action.CodeSubmitted("bad-code")) { it.copy(isSubmittingCode = true) }
        store.receive(Action.CodeSubmitFailed(integrationID = "openai", message = "Invalid code")) {
            it.copy(isSubmittingCode = false, failure = Failure(integrationID = "openai", message = "Invalid code"))
        }
        assertEquals(signIn, store.state.signIn)

        rejects = false
        store.send(Action.CodeSubmitted("good-code")) { it.copy(isSubmittingCode = true, failure = null) }
        store.receive(Action.ConnectFinished(integrationID = "openai", status = OpenCodeOAuthStatus.Failed("Invalid code"))) {
            it.copy(connecting = null, signIn = null, isSubmittingCode = false, failure = Failure(integrationID = "openai", message = "Invalid code"))
        }
        store.finish()
    }
}