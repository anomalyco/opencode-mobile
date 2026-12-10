package ai.opencode.feature.settings

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.dependency
import ai.opencode.core.haptics.Haptic
import ai.opencode.core.haptics.HapticsClient
import ai.opencode.core.log.AppLog
import ai.opencode.core.store.Effect
import ai.opencode.core.store.Reduced
import ai.opencode.core.store.Reducer
import ai.opencode.core.store.cancellable
import ai.opencode.core.strings.localized
import ai.opencode.feature.settings.serverdetails.OpenURLClient
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.OpenCodeIntegration
import ai.opencode.server.model.OpenCodeOAuthAttempt
import ai.opencode.server.model.OpenCodeOAuthStatus
import ai.opencode.server.retry.NetworkRetry
import ai.opencode.server.retry.RetryPolicy
import kotlinx.coroutines.CancellationException
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds

/**
 * Settings › Connections, where the composer's `/connect` lands: the server's providers and their
 * connections, and connecting one with an API key (`POST /api/integration/{id}/connect/key`) or a
 * browser sign-in (`POST /api/integration/{id}/connect/oauth`). SettingsFeature drops this state
 * when the pages leave, which cancels its effects.
 */
class ConnectionsFeature : Reducer<ConnectionsFeature.State, ConnectionsFeature.Action> {
    /** The connect running for a provider; [methodID] is `"key"` or the OAuth method's id. */
    data class Connecting(val integrationID: String, val methodID: String)

    data class SignIn(val integrationID: String, val methodID: String, val attempt: OpenCodeOAuthAttempt)

    /** Why the last connect failed, for its provider's sheet. */
    data class Failure(val integrationID: String, val message: String)

    data class State(
        val server: OpenCodeServer,
        val integrations: List<OpenCodeIntegration>? = null,
        val isLoading: Boolean = false,
        val error: String? = null,
        /** The provider open in the Connect Provider sheet. */
        val selectedProviderID: String? = null,
        val connecting: Connecting? = null,
        val signIn: SignIn? = null,
        val isSubmittingCode: Boolean = false,
        val failure: Failure? = null,
        /** The provider that connected last, for the sheet's confirmation. */
        val connected: String? = null,
    ) {
        val connectedIntegrations: List<OpenCodeIntegration>
            get() = integrations.orEmpty().filter { it.isConnected }

        val popularIntegrations: List<OpenCodeIntegration>
            get() = popularProviderIDs.mapNotNull { integration(it) }

        val otherIntegrations: List<OpenCodeIntegration>
            get() = integrations.orEmpty().filter { it.id !in popularProviderIDs }

        fun integration(id: String): OpenCodeIntegration? = integrations?.firstOrNull { it.id == id }

        /** Providers whose name or ID contains [query], those that start with it first. */
        fun searchResults(query: String): List<OpenCodeIntegration> {
            val trimmed = query.trim()
            if (trimmed.isEmpty()) return emptyList()
            val prefixMatches = mutableListOf<OpenCodeIntegration>()
            val otherMatches = mutableListOf<OpenCodeIntegration>()
            for (integration in integrations.orEmpty()) {
                if (integration.name.startsWith(trimmed, ignoreCase = true) || integration.id.startsWith(trimmed, ignoreCase = true)) {
                    prefixMatches += integration
                } else if (integration.name.contains(trimmed, ignoreCase = true) || integration.id.contains(trimmed, ignoreCase = true)) {
                    otherMatches += integration
                }
            }
            return prefixMatches + otherMatches
        }
    }

    sealed interface Action {
        data object Task : Action
        data object RefreshPulled : Action
        data class Loaded(val integrations: List<OpenCodeIntegration>) : Action
        data class LoadFailed(val message: String) : Action
        /** Opens the Connect Provider sheet for a provider, or closes it (null). */
        data class ProviderSelected(val id: String?) : Action
        data class KeySubmitted(val integrationID: String, val key: String) : Action
        data class SignInTapped(val integrationID: String, val methodID: String) : Action
        data object ReopenSignInURLTapped : Action
        data class SignInStarted(val signIn: SignIn) : Action
        data class CodeSubmitted(val code: String) : Action
        data class CodeSubmitFailed(val integrationID: String, val message: String) : Action
        data object SignInCancelled : Action
        data class ConnectFinished(val integrationID: String, val status: OpenCodeOAuthStatus) : Action
    }

    private enum class CancelID { Load, Connect }

    companion object {
        /** Well-known providers, listed first in Add Provider when the server has them. */
        val popularProviderIDs = listOf("opencode", "anthropic", "openai", "google", "openrouter", "xai", "github-copilot", "vercel")

        private val signInPollInterval: Duration = 2.seconds
        private const val signInPollLimit = 150
    }

    override fun reduce(state: State, action: Action): Reduced<State, Action> = when (action) {
        Action.Task -> if (state.integrations != null) Reduced(state) else load(state)

        Action.RefreshPulled -> load(state)

        is Action.Loaded -> Reduced(state.copy(isLoading = false, error = null, integrations = action.integrations))

        is Action.LoadFailed -> Reduced(state.copy(isLoading = false, error = action.message))

        is Action.ProviderSelected -> providerSelected(state, action.id)

        is Action.KeySubmitted -> keySubmitted(state, action.integrationID, action.key.trim())

        is Action.SignInTapped -> signInTapped(state, action.integrationID, action.methodID)

        Action.ReopenSignInURLTapped -> {
            val url = state.signIn?.attempt?.url
            if (url == null) Reduced(state) else Reduced(state, Effect.merge(play(Haptic.tap), Effect.run { _ -> dependency(OpenURLClient).open(url) }))
        }

        is Action.SignInStarted -> signInStarted(state, action.signIn)

        is Action.CodeSubmitted -> codeSubmitted(state, action.code.trim())

        is Action.CodeSubmitFailed -> {
            val name = state.integration(action.integrationID)?.name ?: action.integrationID
            val message = action.message.trim().ifEmpty { localized(R.string.settings_connections_code_failed, name) }
            Reduced(state.copy(isSubmittingCode = false, failure = Failure(action.integrationID, message)), play(Haptic.error))
        }

        Action.SignInCancelled ->
            if (state.signIn == null) {
                Reduced(state)
            } else {
                Reduced(clearInFlightConnect(state), Effect.merge(play(Haptic.cancel), Effect.cancel(CancelID.Connect), cancelSignIn(state)))
            }

        is Action.ConnectFinished -> connectFinished(state, action.integrationID, action.status)
    }

    /** Tells the server to drop [state]'s running sign-in, if it has one. */
    private fun cancelSignIn(state: State): Effect<Action> {
        val signIn = state.signIn ?: return Effect.none()
        return cancelAttempt(state.server, signIn)
    }

    private fun cancelAttempt(server: OpenCodeServer, signIn: SignIn): Effect<Action> = Effect.run {
        try {
            dependency(OpenCodeClient).cancelIntegrationOAuth(server, signIn.integrationID, signIn.attempt.attemptID)
        } catch (_: OpenCodeClientError) {
        }
    }

    private fun play(haptic: Haptic): Effect<Action> = Effect.run { _ -> dependency(HapticsClient).play(haptic) }

    private fun begin(state: State, integrationID: String, methodID: String): State =
        state.copy(connecting = Connecting(integrationID, methodID), isSubmittingCode = false, failure = null, connected = null)

    private fun clearInFlightConnect(state: State): State = state.copy(connecting = null, signIn = null, isSubmittingCode = false)

    private fun providerSelected(state: State, id: String?): Reduced<State, Action> {
        if (state.selectedProviderID == id) return Reduced(state)
        var next = state.copy(selectedProviderID = id)
        if (next.failure?.integrationID != id) next = next.copy(failure = null)
        if (next.connected != id) next = next.copy(connected = null)

        val leavesSignIn = state.signIn != null && state.signIn.integrationID != id
        val leavesStartingSignIn = state.connecting != null && state.connecting.integrationID != id && state.connecting.methodID != "key"
        if (!leavesSignIn && !leavesStartingSignIn) return Reduced(next)
        val cancelAttempt = if (leavesSignIn) cancelSignIn(state) else Effect.none()
        return Reduced(clearInFlightConnect(next), Effect.merge(Effect.cancel(CancelID.Connect), cancelAttempt))
    }

    private fun keySubmitted(state: State, integrationID: String, key: String): Reduced<State, Action> {
        if (key.isEmpty() || state.connecting != null) return Reduced(state)
        val server = state.server
        return Reduced(
            begin(state, integrationID, "key"),
            Effect.merge(
                play(Haptic.tap),
                Effect.run<Action> { send ->
                    try {
                        dependency(OpenCodeClient).connectIntegrationKey(server, integrationID, key)
                        send(Action.ConnectFinished(integrationID, OpenCodeOAuthStatus.Complete))
                    } catch (error: OpenCodeClientError) {
                        send(Action.ConnectFinished(integrationID, OpenCodeOAuthStatus.Failed(error.message)))
                    }
                }.cancellable(CancelID.Connect, cancelInFlight = true),
            ),
        )
    }

    private fun signInTapped(state: State, integrationID: String, methodID: String): Reduced<State, Action> {
        if (state.connecting != null) return Reduced(state)
        val server = state.server
        return Reduced(
            begin(state, integrationID, methodID),
            Effect.merge(
                play(Haptic.tap),
                Effect.run<Action> { send ->
                    try {
                        val attempt = dependency(OpenCodeClient).startIntegrationOAuthMethod(server, integrationID, methodID)
                        send(Action.SignInStarted(SignIn(integrationID, methodID, attempt)))
                    } catch (error: OpenCodeClientError) {
                        send(Action.ConnectFinished(integrationID, OpenCodeOAuthStatus.Failed(error.message)))
                    }
                }.cancellable(CancelID.Connect, cancelInFlight = true),
            ),
        )
    }

    private fun signInStarted(state: State, signIn: SignIn): Reduced<State, Action> {
        val server = state.server
        if (state.selectedProviderID != signIn.integrationID || state.connecting != Connecting(signIn.integrationID, signIn.methodID)) {
            return Reduced(state, cancelAttempt(server, signIn))
        }
        val open: Effect<Action> = Effect.run { _ -> dependency(OpenURLClient).open(signIn.attempt.url) }
        if (signIn.attempt.mode != OpenCodeOAuthAttempt.Mode.Auto) return Reduced(state.copy(signIn = signIn), open)
        return Reduced(
            state.copy(signIn = signIn),
            Effect.merge(
                open,
                Effect.run<Action> { send ->
                    val status = NetworkRetry.policy.withValue(RetryPolicy.once) { poll(server, signIn) }
                    send(Action.ConnectFinished(signIn.integrationID, status))
                }.cancellable(CancelID.Connect, cancelInFlight = true),
            ),
        )
    }

    private fun codeSubmitted(state: State, code: String): Reduced<State, Action> {
        val signIn = state.signIn ?: return Reduced(state)
        val isAuto = signIn.attempt.mode == OpenCodeOAuthAttempt.Mode.Auto
        if (isAuto && !signIn.attempt.paste) return Reduced(state)
        if (state.isSubmittingCode || code.isEmpty()) return Reduced(state)
        val server = state.server
        return Reduced(
            state.copy(isSubmittingCode = true, failure = null),
            Effect.merge(
                play(Haptic.tap),
                Effect.run<Action> { send ->
                    try {
                        val client = dependency(OpenCodeClient)
                        client.completeIntegrationOAuth(server, signIn.integrationID, signIn.attempt.attemptID, code)
                        // A pasted redirect URL finishes an `auto` sign-in on the server; its status says how it went.
                        val status = if (isAuto) {
                            NetworkRetry.policy.withValue(RetryPolicy.once) { poll(server, signIn, checksFirst = true) }
                        } else {
                            OpenCodeOAuthStatus.Complete
                        }
                        send(Action.ConnectFinished(signIn.integrationID, status))
                    } catch (error: OpenCodeClientError) {
                        send(Action.CodeSubmitFailed(signIn.integrationID, error.message))
                    }
                }.cancellable(CancelID.Connect, cancelInFlight = true),
            ),
        )
    }

    private fun connectFinished(state: State, integrationID: String, status: OpenCodeOAuthStatus): Reduced<State, Action> {
        val next = clearInFlightConnect(state)
        if (status == OpenCodeOAuthStatus.Complete) {
            val loading = load(next.copy(connected = integrationID))
            return Reduced(loading.state, Effect.merge(play(Haptic.success), loading.effect))
        }
        val name = state.integration(integrationID)?.name ?: integrationID
        val detail = (status as? OpenCodeOAuthStatus.Failed)?.message.orEmpty()
        val message = when {
            status == OpenCodeOAuthStatus.Expired -> localized(R.string.settings_connections_sign_in_expired, name)
            detail.isNotEmpty() -> detail
            else -> localized(R.string.settings_connections_connect_failed, name)
        }
        AppLog.network.notice("provider connect ended without completing")
        val cleanup = if (status == OpenCodeOAuthStatus.Expired) cancelSignIn(state) else Effect.none()
        return Reduced(next.copy(failure = Failure(integrationID, message)), Effect.merge(cleanup, play(Haptic.error)))
    }

    /** Checks the sign-in every [signInPollInterval] until it settles; [checksFirst] checks once before the first wait. */
    private suspend fun poll(server: OpenCodeServer, signIn: SignIn, checksFirst: Boolean = false): OpenCodeOAuthStatus {
        val client = dependency(OpenCodeClient)
        val clock = dependency(Clock)
        repeat(signInPollLimit) { attempt ->
            try {
                if (attempt > 0 || !checksFirst) clock.sleep(signInPollInterval)
                val status = client.integrationOAuthStatus(server, signIn.integrationID, signIn.attempt.attemptID)
                if (status != OpenCodeOAuthStatus.Pending) return status
            } catch (cancellation: CancellationException) {
                throw cancellation
            } catch (_: Exception) {
            }
        }
        return OpenCodeOAuthStatus.Expired
    }

    private fun load(state: State): Reduced<State, Action> {
        val server = state.server
        return Reduced(
            state.copy(isLoading = true),
            Effect.run<Action> { send ->
                try {
                    send(Action.Loaded(dependency(OpenCodeClient).integrations(server)))
                } catch (error: OpenCodeClientError) {
                    send(Action.LoadFailed(error.message))
                }
            }.cancellable(CancelID.Load, cancelInFlight = true),
        )
    }
}