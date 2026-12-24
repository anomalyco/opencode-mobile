package ai.opencode.feature.voice

import ai.opencode.core.dependencies.withDependencies
import ai.opencode.core.sharing.ExperimentalFeature
import ai.opencode.core.sharing.ExperimentalFeatures
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant

/**
 * Call Memory (experimental `voiceCallMemory`): what a call starts knowing of earlier calls, and
 * `recall_calls`' search over them.
 */
class VoiceCallMemoryTests {
    private val now: Instant = Instant.ofEpochSecond(1_000_000)

    private fun record(minutesAgo: Long, title: String? = null, log: List<String>, tail: List<String> = emptyList()) =
        VoiceTranscriptRecord(endedAt = now.minusSeconds(minutesAgo * 60), tail = tail, log = log, title = title)

    @Test
    fun aCallBackSoonCarriesOnFromBothSidesOfTheLastCall() {
        val log = (1..14).map { if (it % 2 == 0) "assistant: reply $it" else "user: ask $it" }
        val recall = VoiceCallMemory.recall(mapOf("srv:a" to record(12, log = log)), serverID = "srv", key = "srv:a", now = now)
        val last = requireNotNull(recall.lastCall)
        assertTrue(last.resumes)
        assertEquals(12, last.minutesAgo)
        assertEquals(log.takeLast(VoiceCallMemory.resumeTurns), last.lines)
        assertTrue(VoiceCallMemory.openingNotice(recall)?.contains("12 minutes ago") == true)
    }

    @Test
    fun anOlderCallLeavesOnlyWhatTheUserSaidLast() {
        val log = listOf("user: fix the routing bug", "assistant: on it", "user: and ping Ryan", "assistant: sent")
        val recall = VoiceCallMemory.recall(mapOf("srv:a" to record(3 * 60, log = log)), serverID = "srv", key = "srv:a", now = now)
        val last = recall.lastCall!!
        assertFalse(last.resumes)
        assertEquals(listOf("user: and ping Ryan"), last.lines)
        assertNull("Only a call back soon opens by itself", VoiceCallMemory.openingNotice(recall))
    }

    @Test
    fun aRecordWithOnlyATailStillRemembersTheUser() {
        val recall = VoiceCallMemory.recall(
            mapOf("srv:a" to record(5, log = emptyList(), tail = listOf("user: check the deploy"))),
            serverID = "srv", key = "srv:a", now = now,
        )
        assertEquals(listOf("user: check the deploy"), recall.lastCall?.lines)
    }

    @Test
    fun otherSessionsAreThisServersNewestFirst() {
        val records = mapOf(
            "srv:a" to record(1, title = "On screen", log = listOf("user: here")),
            "srv:b" to record(90, title = "Billing", log = listOf("user: refund flow", "assistant: ok")),
            "srv:c" to record(30, title = "Routing", log = listOf("user: shadow mode")),
            "other:d" to record(2, title = "Elsewhere", log = listOf("user: nope")),
            "srv:e" to record(10, title = "Silent", log = listOf("assistant: only me")),
        )
        val recall = VoiceCallMemory.recall(records, serverID = "srv", key = "srv:a", now = now)
        assertEquals(
            listOf(
                VoiceCallMemory.SessionNote(title = "Routing", minutesAgo = 30, lastUserLine = "shadow mode"),
                VoiceCallMemory.SessionNote(title = "Billing", minutesAgo = 90, lastUserLine = "refund flow"),
            ),
            recall.otherSessions,
        )
    }

    @Test
    fun theSectionReplacesPreviousVoiceCallOnlyWithTheExperimentOn() {
        val context = VoiceInstructions.Context(
            sessionTitle = "Routing", directoryName = "infra", recentMessages = emptyList(),
            previousTail = listOf("user: earlier"), previousEndedAt = now, managesSessions = true,
        )
        val off = VoiceInstructions.buildLive(context)
        assertTrue(off.contains("# Previous Voice Call"))
        assertFalse(off.contains("# Call Memory"))

        val memory = VoiceCallMemory.recall(
            mapOf("srv:a" to record(5, log = listOf("user: earlier", "assistant: sure"))),
            serverID = "srv", key = "srv:a", now = now,
        )
        val on = VoiceInstructions.buildLive(context.copy(memory = memory))
        assertTrue(on.contains("# Call Memory"))
        assertTrue("A call back carries both sides", on.contains("assistant: sure"))
        assertTrue(on.contains("delegate it: the delegator can search them"))
        assertFalse(on.contains("# Previous Voice Call"))
    }

    @Test
    fun searchRanksSharedWordsThenTitleThenRecency() {
        val entries = listOf(
            VoiceCallMemory.Entry(
                sessionID = "a", title = "Routing bot", endedAt = now.minusSeconds(60),
                log = listOf("user: the routing bot keeps flapping", "assistant: checking", "user: lunch later"),
            ),
            VoiceCallMemory.Entry(sessionID = "b", title = "Billing", endedAt = now, log = listOf("user: flapping again in billing")),
        )
        val hits = VoiceCallMemory.search(entries, query = "what did we say about the routing flapping", limit = 8)
        assertEquals(listOf("user: the routing bot keeps flapping", "user: flapping again in billing"), hits.map { it.line })
        assertEquals("assistant: checking", hits.first().after)
        assertTrue("Only filler words", VoiceCallMemory.search(entries, query = "what did we talk about", limit = 8).isEmpty())
    }

    @Test
    fun searchNamesASessionByTitleAndListsEachLineOnce() {
        val shared = listOf("user: ship the logo")
        val entries = listOf(
            VoiceCallMemory.Entry(sessionID = "a", title = "Logo", endedAt = now, log = shared),
            VoiceCallMemory.Entry(sessionID = "b", title = "Other", endedAt = now.minusSeconds(60), log = shared),
            VoiceCallMemory.Entry(sessionID = "c", title = "Billing refunds", endedAt = now, log = listOf("user: nothing here", "assistant: ok")),
        )
        assertEquals(listOf("a"), VoiceCallMemory.search(entries, query = "logo", limit = 8).map { it.sessionID })
        val byTitle = VoiceCallMemory.search(entries, query = "refunds", limit = 8)
        assertEquals(listOf("user: nothing here"), byTitle.map { it.line })
    }

    @Test
    fun recallCallsIsInTheSchemaOnlyWithTheExperimentOn() {
        val names = { VoiceDelegator.tools.mapNotNull { it["name"]?.jsonPrimitive?.content } }
        withDependencies({ this[ExperimentalFeatures] = ExperimentalFeatures.testValue }) {
            assertFalse(names().contains("recall_calls"))
        }
        withDependencies({ this[ExperimentalFeatures] = ExperimentalFeatures.enabling(setOf(ExperimentalFeature.voiceCallMemory)) }) {
            assertTrue(names().contains("recall_calls"))
        }
    }

    @Test
    fun agesReadNaturally() {
        assertEquals("under a minute ago", VoiceCallMemory.ago(0))
        assertEquals("25 minutes ago", VoiceCallMemory.ago(25))
        assertEquals("2 hours ago", VoiceCallMemory.ago(150))
        assertEquals("3 days ago", VoiceCallMemory.ago(3 * 24 * 60))
    }
}