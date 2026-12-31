package ai.opencode.feature.drawer

import ai.opencode.core.dependencies.dependency
import ai.opencode.core.store.Effect
import ai.opencode.core.store.Reduced
import ai.opencode.core.store.cancellable
import ai.opencode.feature.drawer.HomeFeature.Action
import ai.opencode.feature.drawer.HomeFeature.State
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.model.OpenCodeJob
import ai.opencode.server.model.SessionActivity
import ai.opencode.server.retry.RetryPolicy
import ai.opencode.server.retry.withRetryPolicy
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive

/** Working background jobs across the server: each job's ID and the session that owns it. */
data class HomeRunningJobs(
    val owners: Map<String, String> = emptyMap(),
    val sync: Sync = Sync.Needed,
    /** The newest read's generation; kept across resets so a late result never matches. */
    val generation: Int = 0,
) {
    sealed interface Sync {
        data object Needed : Sync
        /** [changes] (null for a finished job) and [deleted] sessions arrived after the read began. */
        data class Syncing(
            val generation: Int,
            val changes: Map<String, String?> = emptyMap(),
            val deleted: Set<String> = emptySet(),
        ) : Sync
        data object Synced : Sync
        data object Unsupported : Sync
    }

    sealed interface Read {
        data class Listed(val owners: Map<String, String>) : Read
        data object Unsupported : Read
        data object Failed : Read
    }

    fun needsSync(isLive: Boolean): Boolean = when (sync) {
        Sync.Needed -> true
        Sync.Synced -> !isLive
        is Sync.Syncing, Sync.Unsupported -> false
    }

    fun syncing(): HomeRunningJobs = copy(sync = Sync.Syncing(generation + 1), generation = generation + 1)

    fun invalidated(): HomeRunningJobs = if (sync == Sync.Needed) this else copy(sync = Sync.Needed)

    fun cleared(): HomeRunningJobs = HomeRunningJobs(generation = generation)

    fun applying(job: OpenCodeJob): HomeRunningJobs {
        val owner = job.ownerSessionID.takeIf { job.isWorkingBackground }
        if (owner == null && job.kind != OpenCodeJob.Kind.CodeMode && job.kind != OpenCodeJob.Kind.Shell && job.id !in owners) return this
        val next = owners.applying(job.id, owner)
        val nextSync = if (sync is Sync.Syncing) sync.copy(changes = sync.changes + (job.id to owner)) else sync
        return if (next == owners && nextSync == sync) this else copy(owners = next, sync = nextSync)
    }

    fun settled(read: Read, generation: Int, parents: () -> Map<String, String>): HomeRunningJobs {
        if (sync !is Sync.Syncing || sync.generation != generation) return this
        return when (read) {
            Read.Failed -> copy(sync = Sync.Needed)
            Read.Unsupported -> copy(owners = emptyMap(), sync = Sync.Unsupported)
            is Read.Listed -> {
                var next = read.owners
                for ((id, owner) in sync.changes) next = next.applying(id, owner)
                if (sync.deleted.isNotEmpty()) next = next.outside(sync.deleted, parents())
                copy(owners = next, sync = Sync.Synced)
            }
        }
    }

    fun purging(sessionID: String, parents: () -> Map<String, String>): HomeRunningJobs {
        if (owners.isEmpty() && sync !is Sync.Syncing) return this
        val links = parents()
        val gone = setOf(sessionID) + links.keys.filter { SessionActivity.hasAncestor(it, sessionID, links) }
        return copy(
            owners = owners.outside(gone, links),
            sync = if (sync is Sync.Syncing) sync.copy(deleted = sync.deleted + gone) else sync,
        )
    }
}
private fun Map<String, String>.applying(id: String, owner: String?): Map<String, String> = when {
    this[id] == owner -> this
    owner == null -> this - id
    else -> this + (id to owner)
}

private fun Map<String, String>.outside(gone: Set<String>, parents: Map<String, String>): Map<String, String> =
    filterValues { owner -> owner !in gone && gone.none { SessionActivity.hasAncestor(owner, it, parents) } }

internal fun refreshRunningJobs(state: State, isLive: Boolean = false): HomeReduced {
    val read = dependency(OpenCodeClient).allRunningJobs
    if (read == null || !state.runningJobs.needsSync(isLive)) return Reduced(state)
    val server = state.server
    val syncing = state.runningJobs.syncing()
    val generation = syncing.generation
    return Reduced(
        state.copy(runningJobs = syncing),
        Effect.run<Action> { send ->
            val result = try {
                val jobs = withRetryPolicy(RetryPolicy.once) { read(server) }
                HomeRunningJobs.Read.Listed(jobs.filter { it.isWorkingBackground }.associate { it.id to it.ownerSessionID })
            } catch (cancellation: CancellationException) {
                throw cancellation
            } catch (error: Exception) {
                val status = (error as? OpenCodeClientError)?.statusCode
                if (status == 404 || status == 405 || status == 501) HomeRunningJobs.Read.Unsupported else HomeRunningJobs.Read.Failed
            }
            if (currentCoroutineContext().isActive) send(Action.RunningJobsRefreshed(server.persistenceID, generation, result))
        }.cancellable(HomeFeature.CancelID.RunningJobs, cancelInFlight = true),
    )
}

internal fun HomeFeature.runningJobsRefreshed(state: State, action: Action.RunningJobsRefreshed): HomeReduced {
    if (action.serverID != state.server.persistenceID) return Reduced(state)
    return applyingRunningJobs(state, state.runningJobs.settled(action.read, action.generation) { state.knownParents })
}

internal fun HomeFeature.runningJobUpdated(state: State, job: OpenCodeJob): HomeReduced =
    applyingRunningJobs(state, state.runningJobs.applying(job))

private fun HomeFeature.applyingRunningJobs(state: State, next: HomeRunningJobs): HomeReduced {
    if (next == state.runningJobs) return Reduced(state)
    val s = state.copy(runningJobs = next)
    if (next.owners == state.runningJobs.owners) return Reduced(s)
    val started = next.owners.values.toSet() - state.runningJobs.owners.values.toSet()
    val parents = if (started.isEmpty()) emptyMap() else state.knownParents
    val recorded = s.recordingActiveAncestry(started, parents)
    val ancestry = if (started.any { !recorded.isAttributed(it, parents) }) resolveActiveAncestry(recorded) else Effect.none()
    val attention = if (recorded.isConnected &&
        HomeFeature.attentionDirectories(recorded).toSet() != HomeFeature.attentionDirectories(state).toSet()
    ) {
        refreshAttention(recorded)
    } else {
        Effect.none()
    }
    return Reduced(recorded, Effect.merge(attention, ancestry))
}
