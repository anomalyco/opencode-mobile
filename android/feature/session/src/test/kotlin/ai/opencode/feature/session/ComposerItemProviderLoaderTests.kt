package ai.opencode.feature.session

import ai.opencode.feature.session.ComposerControls.DictationControls
import ai.opencode.feature.session.ComposerControls.MicPlacement
import org.junit.Assert.assertEquals
import org.junit.Test

class ComposerItemProviderLoaderTests {
    private data class Case(
        val isDictating: Boolean,
        val isFinishing: Boolean,
        val isRunning: Boolean,
        val canSend: Boolean,
        val expanded: Boolean,
        val expected: ComposerControls,
    )

    /**
     * The composer never offers a call; calls start from the drawer's Call button. With a dimmed
     * Send kept in place, empty and idle shows it with dictation beside it, typing lights it, and a
     * run puts Stop there.
     */
    @Test
    fun composerKeepsDictationAndNeverACall() {
        val cases = listOf(
            Case(false, false, false, false, false, ComposerControls(ComposerTrailingControl.Send(enabled = false), MicPlacement.trailing, null)),
            Case(false, false, false, false, true, ComposerControls(ComposerTrailingControl.Send(enabled = false), MicPlacement.leading, null)),
            Case(false, false, false, true, true, ComposerControls(ComposerTrailingControl.Send(enabled = true), MicPlacement.leading, null)),
            // Mid-run and empty: mic · Stop, nothing between them.
            Case(false, false, true, false, false, ComposerControls(ComposerTrailingControl.Stop, MicPlacement.trailing, null)),
            Case(false, false, true, false, true, ComposerControls(ComposerTrailingControl.Stop, MicPlacement.leading, null)),
            // Mid-run and typing: Send replaces Stop.
            Case(false, false, true, true, true, ComposerControls(ComposerTrailingControl.Send(enabled = true), MicPlacement.leading, null)),
            Case(true, false, false, false, true, ComposerControls(ComposerTrailingControl.Mic, MicPlacement.none, DictationControls(isFinishing = false))),
        )
        for (case in cases) {
            val controls = ComposerControls.make(
                isDictating = case.isDictating,
                isFinishing = case.isFinishing,
                isRunning = case.isRunning,
                canSend = case.canSend,
                expanded = case.expanded,
                keepsSendVisible = true,
            )
            assertEquals(case.toString(), case.expected, controls)
        }
    }

    @Test
    fun composerControlPresentation() {
        val cases = listOf(
            Case(false, false, false, false, false, ComposerControls(ComposerTrailingControl.Mic, MicPlacement.none, null)),
            Case(false, false, true, false, false, ComposerControls(ComposerTrailingControl.Stop, MicPlacement.trailing, null)),
            Case(false, false, false, true, true, ComposerControls(ComposerTrailingControl.Send(enabled = true), MicPlacement.leading, null)),
            Case(true, false, true, true, true, ComposerControls(ComposerTrailingControl.Send(enabled = true), MicPlacement.none, DictationControls(isFinishing = false))),
            Case(false, true, true, true, true, ComposerControls(ComposerTrailingControl.Send(enabled = true), MicPlacement.none, DictationControls(isFinishing = true))),
        )
        for (case in cases) {
            val controls = ComposerControls.make(
                isDictating = case.isDictating,
                isFinishing = case.isFinishing,
                isRunning = case.isRunning,
                canSend = case.canSend,
                expanded = case.expanded,
            )
            assertEquals(case.toString(), case.expected, controls)
        }
    }
}
