package ai.opencode.feature.system.share

import ai.opencode.core.haptics.HapticsClient
import ai.opencode.feature.system.share.ShareDictationController.Arm
import ai.opencode.feature.system.share.ShareDictationController.Phase
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

// Share sheet dictation: the composer's mic in the share sheet. The words land in the draft only
// when the recording ends, and the sheet sends only when asked to while it's in front.

/** A speech engine the test speaks through: one transcript channel per press. */
private class FakeEngine {
    val channels = mutableMapOf<Int, Channel<String>>()
    val stopped = mutableListOf<Int>()
    val cancelled = mutableListOf<Int>()
    private var next = 0

    val client = ShareDictationClient(
        begin = {
            next += 1
            channels[next] = Channel(Channel.UNLIMITED)
            next
        },
        start = { channels.getValue(it) },
        stop = { stopped += it },
        cancel = { press ->
            cancelled += press
            channels[press]?.close()
        },
    )

    fun hear(words: String, press: Int = 1) {
        channels.getValue(press).trySend(words)
    }

    fun finish(press: Int = 1) {
        channels.getValue(press).close()
    }

    fun fail(error: Exception, press: Int = 1) {
        channels.getValue(press).close(error)
    }
}

/** The share model's draft and Send, as the controller sees them. */
private class Draft(var text: String) {
    var writes = 0
    val sent = mutableListOf<String>()

    fun controller(scope: CoroutineScope, engine: FakeEngine): ShareDictationController {
        val controller = ShareDictationController(scope, engine.client, HapticsClient())
        controller.onLanded = { words, send ->
            writes += 1
            text = ShareDictationText.combined(text, words)
            if (send) sent += text
        }
        return controller
    }
}

@OptIn(ExperimentalCoroutinesApi::class)
class ShareDictationTests {
    private fun TestScope.recording(draft: Draft, engine: FakeEngine): ShareDictationController {
        val controller = draft.controller(backgroundScope, engine)
        controller.pressBegan()
        runCurrent()
        return controller
    }

    @Test
    fun liveWordsStayOutOfTheDraftUntilStopLandsThem() = runTest {
        val draft = Draft("Look at this")
        val engine = FakeEngine()
        val controller = recording(draft, engine)
        controller.pressLocked()
        engine.hear("it crashes")
        runCurrent()
        assertEquals("Look at this", draft.text)
        assertEquals(0, draft.writes)

        controller.stop()
        runCurrent()
        assertEquals(listOf(1), engine.stopped)
        engine.hear("it crashes on launch")
        engine.finish()
        runCurrent()
        assertEquals("Look at this it crashes on launch", draft.text)
        assertTrue(draft.sent.isEmpty())
        assertEquals(Phase.Idle, controller.current.phase)
    }

    @Test
    fun stoppingWithNoSpeechLeavesTypedDraftAlone() = runTest {
        val draft = Draft("Typed")
        val engine = FakeEngine()
        val controller = recording(draft, engine)
        controller.pressLocked()
        controller.stop()
        engine.finish()
        runCurrent()
        assertEquals("Typed", draft.text)
        assertTrue(draft.sent.isEmpty())
    }

    @Test
    fun cancelDiscardsTheWordsAndNeverWritesTheDraft() = runTest {
        val draft = Draft("Typed")
        val engine = FakeEngine()
        val controller = recording(draft, engine)
        controller.pressLocked()
        engine.hear("never mind")
        runCurrent()
        controller.cancel()
        runCurrent()
        assertEquals(listOf(1), engine.cancelled)
        assertEquals(0, draft.writes)
        assertEquals("Typed", draft.text)
        assertEquals(Phase.Idle, controller.current.phase)
        assertNull(controller.current.hold)
    }

    @Test
    fun sendFinalizesTheWordsIntoTheDraftAndSendsOnce() = runTest {
        val draft = Draft("")
        val engine = FakeEngine()
        val controller = recording(draft, engine)
        controller.pressLocked()
        engine.hear("ship it")
        runCurrent()
        controller.send()
        controller.send()
        engine.finish()
        runCurrent()
        assertEquals(listOf("ship it"), draft.sent)
    }

    @Test
    fun tappingSendWhileStopIsFinalizingUpgradesToSendOnce() = runTest {
        val draft = Draft("")
        val engine = FakeEngine()
        val controller = recording(draft, engine)
        controller.pressLocked()
        controller.stop()
        runCurrent()
        controller.send()
        assertEquals(Phase.Finishing(send = true), controller.current.phase)
        engine.hear("done")
        engine.finish()
        runCurrent()
        assertEquals(listOf("done"), draft.sent)
        assertEquals(listOf(1), engine.stopped)
    }

    @Test
    fun releasingAHoldWithNothingArmedFinalizesAndSends() = runTest {
        val draft = Draft("")
        val engine = FakeEngine()
        val controller = recording(draft, engine)
        engine.hear("hello")
        runCurrent()
        controller.pressReleased()
        assertEquals(Phase.Finishing(send = true), controller.current.phase)
        engine.finish()
        runCurrent()
        assertEquals(listOf("hello"), draft.sent)
    }

    @Test
    fun releasingWhileStillPreparingLocksHandsFreeInsteadOfSending() = runTest {
        val draft = Draft("")
        val engine = FakeEngine()
        val controller = draft.controller(backgroundScope, engine)
        controller.pressBegan()
        assertEquals(Phase.Starting, controller.current.phase)
        controller.pressReleased()
        assertEquals(true, controller.current.hold?.isLocked)
        runCurrent()
        assertEquals(Phase.Recording, controller.current.phase)
        assertTrue(engine.stopped.isEmpty())
    }

    @Test
    fun aQuickTapLocksHandsFree() = runTest {
        val engine = FakeEngine()
        val controller = recording(Draft(""), engine)
        controller.pressLocked()
        assertEquals(ShareDictationController.Hold(isLocked = true), controller.current.hold)
        assertEquals(Phase.Recording, controller.current.phase)
    }

    @Test
    fun slidingUpArmsLockAndLettingGoLocksBySliding() = runTest {
        val engine = FakeEngine()
        val controller = recording(Draft(""), engine)
        controller.pressArmed(Arm.Lock)
        controller.pressReleased()
        assertEquals(ShareDictationController.Hold(isLocked = true, armed = Arm.Lock), controller.current.hold)
        assertTrue(engine.stopped.isEmpty())
    }

    @Test
    fun slidingLeftArmsCancelAndLettingGoCancels() = runTest {
        val draft = Draft("Typed")
        val engine = FakeEngine()
        val controller = recording(draft, engine)
        engine.hear("oops")
        runCurrent()
        controller.pressArmed(Arm.Cancel)
        controller.pressReleased()
        runCurrent()
        assertEquals(listOf(1), engine.cancelled)
        assertEquals("Typed", draft.text)
        assertEquals(0, draft.writes)
    }

    @Test
    fun theSystemTakingTheTouchLocksAndNeverSends() = runTest {
        val draft = Draft("")
        val engine = FakeEngine()
        val controller = recording(draft, engine)
        controller.pressLocked(isTapped = false)
        controller.pressReleased()
        runCurrent()
        assertEquals(true, controller.current.hold?.isLocked)
        assertTrue(draft.sent.isEmpty())
    }

    @Test
    fun aPressWhileARecordingFinishesStartsNothing() = runTest {
        val engine = FakeEngine()
        val controller = recording(Draft(""), engine)
        controller.pressLocked()
        controller.stop()
        controller.pressBegan()
        runCurrent()
        assertEquals(1, engine.channels.size)
    }

    @Test
    fun lettingGoWhileTheHostIsInactiveLocksInsteadOfSending() = runTest {
        val draft = Draft("")
        val engine = FakeEngine()
        val controller = recording(draft, engine)
        controller.isHostActive = false
        controller.pressReleased()
        runCurrent()
        assertEquals(true, controller.current.hold?.isLocked)
        assertTrue(engine.stopped.isEmpty())
        assertTrue(draft.sent.isEmpty())
    }

    @Test
    fun aSendFinishingBehindTheHostLeavesTheWordsInTheDraft() = runTest {
        val draft = Draft("")
        val engine = FakeEngine()
        val controller = recording(draft, engine)
        controller.pressLocked()
        controller.send()
        controller.isHostActive = false
        engine.hear("later")
        engine.finish()
        runCurrent()
        assertEquals("later", draft.text)
        assertTrue(draft.sent.isEmpty())
    }

    @Test
    fun sendTappedBehindTheHostFinishesIntoTheDraft() = runTest {
        val draft = Draft("")
        val engine = FakeEngine()
        val controller = recording(draft, engine)
        controller.pressLocked()
        controller.isHostActive = false
        controller.send()
        assertEquals(Phase.Finishing(send = false), controller.current.phase)
        engine.hear("kept")
        engine.finish()
        runCurrent()
        assertEquals("kept", draft.text)
        assertTrue(draft.sent.isEmpty())
    }

    @Test
    fun teardownCancelsSynchronouslyKeepsNothingAndNeverSends() = runTest {
        val draft = Draft("Typed")
        val engine = FakeEngine()
        val controller = recording(draft, engine)
        engine.hear("gone")
        runCurrent()
        controller.teardown()
        assertEquals(Phase.Idle, controller.current.phase)
        runCurrent()
        assertEquals(listOf(1), engine.cancelled)
        assertEquals(0, draft.writes)
        assertTrue(draft.sent.isEmpty())
    }

    @Test
    fun aFailureKeepsTheWordsHeardAndShowsTheError() = runTest {
        val draft = Draft("")
        val engine = FakeEngine()
        val controller = recording(draft, engine)
        controller.pressLocked()
        engine.hear("half a")
        engine.fail(IllegalStateException("Microphone unavailable"))
        runCurrent()
        assertEquals("half a", draft.text)
        assertTrue(draft.sent.isEmpty())
        assertEquals("Microphone unavailable", controller.current.errorMessage)
    }

    @Test
    fun dictatedWordsJoinTheDraftWithOneSpace() {
        assertEquals("Hello world", ShareDictationText.combined("Hello", " world "))
        assertEquals("Hello world", ShareDictationText.combined("Hello ", "world"))
        assertEquals("Hello.", ShareDictationText.combined("Hello", "."))
        assertEquals("Typed", ShareDictationText.combined("Typed", "  "))
        assertEquals("words", ShareDictationText.combined("", "words"))
    }
}