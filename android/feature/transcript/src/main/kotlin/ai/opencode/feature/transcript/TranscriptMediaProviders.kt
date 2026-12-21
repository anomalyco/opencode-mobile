package ai.opencode.feature.transcript

import ai.opencode.core.dependencies.PasteboardClient
import ai.opencode.core.dependencies.dependency
import ai.opencode.core.haptics.Haptic
import ai.opencode.core.haptics.HapticsClient
import ai.opencode.feature.media.AgentFileMarkdown
import ai.opencode.feature.media.LocalAgentFileFolders
import ai.opencode.feature.media.LocalAgentImageBlock
import ai.opencode.feature.media.LocalAgentImageSiblings
import ai.opencode.feature.media.TranscriptMetrics
import ai.opencode.feature.media.LinkMenuAction
import ai.opencode.feature.media.LinkShareSheet
import ai.opencode.feature.media.LocalAgentFileMarkdown
import ai.opencode.feature.media.OpenURLClient
import ai.opencode.feature.transcript.markdown.OpenCodeMarkdownBlock
import ai.opencode.feature.transcript.markdown.ui.InlineLinkStyle
import ai.opencode.feature.transcript.markdown.ui.LocalInlineLinkStyle
import ai.opencode.feature.transcript.links.BlockImageLinks
import ai.opencode.feature.transcript.links.rememberImageLinkPlan
import ai.opencode.feature.transcript.markdown.ui.MarkdownBlockView
import ai.opencode.feature.transcript.markdown.ui.MarkdownLinks
import ai.opencode.feature.transcript.markdown.ui.currentMarkdownStyle
import ai.opencode.feature.transcript.markdown.ui.namedFolders
import ai.opencode.feature.transcript.markdown.ui.namedImages
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.AgentFileReference
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.testTag
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * What `:feature:media` draws with the transcript's renderer, provided once at the app root:
 * Markdown files in the file viewer render as a reply does.
 */
@Composable
fun TranscriptMediaProviders(content: @Composable () -> Unit) {
    CompositionLocalProvider(LocalAgentFileMarkdown provides AgentFileMarkdownRenderer, content = content)
}

/**
 * A Markdown file's page: the document as history (no reveal), file cards rather than image
 * previews, links as written. File links push the file; web links open in the browser, and hold
 * menus act on the link here.
 */
private val AgentFileMarkdownRenderer: AgentFileMarkdown = { source, server, directory, onOpenFile ->
    AgentFileMarkdownDocument(source, server, directory, onOpenFile)
}

@Composable
private fun AgentFileMarkdownDocument(
    source: String,
    server: OpenCodeServer,
    directory: String?,
    onOpenFile: (AgentFileReference) -> Unit,
) {
    val scope = rememberCoroutineScope()
    // Parsed off the main thread, without the streaming cache: a long report would evict it.
    val parsed by produceState<List<OpenCodeMarkdownBlock>?>(null, source) {
        value = withContext(Dispatchers.Default) { OpenCodeMarkdownBlock.blocks(source, inlineCache = null) }
    }
    val blocks = parsed ?: return
    val context = remember(server, directory, onOpenFile) {
        TranscriptRowContext(
            server = server,
            sessionID = null,
            directory = directory,
            disclosure = TranscriptDisclosureState(),
            send = { action -> perform(action, scope, onOpenFile) },
            imagePreviews = false,
        )
    }
    val style = currentMarkdownStyle()
    val imageLinks = rememberImageLinkPlan(blocks, isGrowing = false)
    val layoutDirection = LocalLayoutDirection.current
    val bars = WindowInsets.navigationBars.asPaddingValues()
    CompositionLocalProvider(
        LocalTranscriptRowContext provides context,
        LocalInlineLinkStyle provides InlineLinkStyle.Today,
        LocalAgentImageSiblings provides remember(blocks) { namedImages(blocks) },
        LocalAgentFileFolders provides remember(blocks) { namedFolders(blocks) },
    ) {
        LazyColumn(
            Modifier.fillMaxSize().testTag("agent-file-markdown"),
            contentPadding = PaddingValues(
                start = bars.calculateStartPadding(layoutDirection),
                top = TranscriptMetrics.turn,
                end = bars.calculateEndPadding(layoutDirection),
                bottom = TranscriptMetrics.turn + bars.calculateBottomPadding(),
            ),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            items(count = blocks.size, key = { blocks[it].id }) { index ->
                val block = blocks[index]
                Column(
                    Modifier
                        .widthIn(max = TranscriptMetrics.readableColumnWidth)
                        .fillMaxWidth()
                        .padding(horizontal = TranscriptMetrics.contentGutter),
                ) {
                    CompositionLocalProvider(LocalAgentImageBlock provides block.id) {
                        MarkdownBlockView(block, gap = style.gap(if (index == 0) null else blocks[index - 1].kind, block.kind))
                        imageLinks[block.id]?.let { BlockImageLinks(block, it) }
                    }
                }
            }
        }
    }
}

/** The document's links and copies, outside a session. */
private fun perform(action: TranscriptAction, scope: CoroutineScope, onOpenFile: (AgentFileReference) -> Unit) {
    when (action) {
        is TranscriptAction.OpenFile -> onOpenFile(action.file)
        is TranscriptAction.LinkTapped -> {
            val file = MarkdownLinks.fileReference(action.url)
            if (file != null) onOpenFile(file) else scope.launch { dependency(OpenURLClient).open(action.url) }
        }
        is TranscriptAction.LinkMenu -> when (action.action) {
            LinkMenuAction.OpenInSafari -> scope.launch { dependency(OpenURLClient).openInBrowser(action.url) }
            LinkMenuAction.OpenInApp, LinkMenuAction.OpenInAppBrowser -> scope.launch { dependency(OpenURLClient).open(action.url) }
            LinkMenuAction.Copy -> scope.launch { dependency(PasteboardClient).setURL(action.url) }
            LinkMenuAction.Share -> dependency(LinkShareSheet).present(action.url)
            LinkMenuAction.OpenSession, LinkMenuAction.CopySessionID -> Unit
        }
        // A code block's Copy button (Android), as `SessionFeature` handles it in a session.
        is TranscriptAction.CopyTextTapped -> {
            if (action.text.isNotEmpty()) {
                dependency(HapticsClient).play(Haptic.tap)
                scope.launch { dependency(PasteboardClient).setString(action.text) }
            }
        }
        else -> Unit
    }
}
