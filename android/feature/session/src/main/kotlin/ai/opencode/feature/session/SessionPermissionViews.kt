package ai.opencode.feature.session

import ai.opencode.core.R as CoreR
import ai.opencode.core.motion.Motion
import ai.opencode.core.motion.MotionPhase
import ai.opencode.core.motion.motionPress
import ai.opencode.core.ui.OpenCodeFonts
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodeMinTapTarget
import ai.opencode.core.ui.OpenCodeShape
import ai.opencode.core.ui.OpenCodeSurfaces
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.openCodeHairline
import ai.opencode.core.ui.openCodeTapTarget
import ai.opencode.feature.composer.PermissionSummary
import ai.opencode.feature.composer.R as ComposerR
import ai.opencode.server.model.OpenCodeToolCall
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.LocalIndication
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.placeCursorAtEnd
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.testTag
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest

internal data class DenyingPermission(val id: String, val summary: PermissionSummary)

internal const val PERMISSION_UNDO_LINE_HEIGHT_DP = 28f

@Composable
internal fun PermissionUndoLine(
    notice: PermissionUndoNotice?,
    reducedMotion: Boolean,
    onUndo: () -> Unit,
    onTopInWindow: (Float) -> Unit,
    modifier: Modifier = Modifier,
) {
    var shown by remember { mutableStateOf(notice) }
    if (notice != null) shown = notice
    val currentOnTop by rememberUpdatedState(onTopInWindow)
    LaunchedEffect(notice == null) {
        if (notice == null) currentOnTop(Float.NaN)
    }
    DisposableEffect(Unit) {
        onDispose { currentOnTop(Float.NaN) }
    }
    AnimatedVisibility(
        visible = notice != null,
        enter = fadeIn(Motion.swap.animation(MotionPhase.Enter, reducedMotion)),
        exit = fadeOut(Motion.swap.animation(MotionPhase.Exit, reducedMotion)),
        modifier = modifier,
    ) {
        val current = shown ?: return@AnimatedVisibility
        val colors = OpenCodeTheme.colors
        val enter = Motion.swap.animation<Float>(MotionPhase.Enter, reducedMotion)
        val exit = Motion.swap.animation<Float>(MotionPhase.Exit, reducedMotion)
        Box(
            Modifier
                .fillMaxWidth()
                .height(24.dp)
                .padding(horizontal = 4.dp)
                .onGloballyPositioned {
                    if (notice != null) currentOnTop(it.boundsInWindow().top)
                }
                .semantics {
                    liveRegion = LiveRegionMode.Polite
                    testTag = "permission-undo-line"
                },
            contentAlignment = Alignment.CenterStart,
        ) {
            AnimatedContent(
                targetState = current.id to current.phase,
                transitionSpec = { (fadeIn(enter) togetherWith fadeOut(exit)) using null },
                label = "permissionUndoPhase",
            ) { (id, phase) ->
                Row(
                    Modifier.fillMaxWidth().height(24.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    when (phase) {
                        PermissionUndoNotice.Phase.Saved,
                        PermissionUndoNotice.Phase.Undoing,
                        -> {
                            val actionName = OpenCodeToolCall.displayName(current.action)
                            val canUndo = phase == PermissionUndoNotice.Phase.Saved && notice != null
                            OpenCodeIcon(
                                SFSymbol.CheckmarkCircle,
                                contentDescription = null,
                                size = 14.dp,
                                tint = colors.tertiaryText,
                            )
                            Spacer(Modifier.width(6.dp))
                            Text(
                                text = stringResource(R.string.session_permission_always_allowed, actionName),
                                style = OpenCodeTextStyles.footnote,
                                color = colors.secondaryText,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f, fill = false),
                            )
                            Text(
                                text = " · ",
                                style = OpenCodeTextStyles.footnote,
                                color = colors.tertiaryText,
                                maxLines = 1,
                            )
                            Box(
                                Modifier
                                    .layout { measurable, constraints ->
                                        val minTarget = OpenCodeMinTapTarget.roundToPx()
                                        val placeable = measurable.measure(
                                            constraints.copy(minWidth = minTarget, minHeight = minTarget, maxHeight = Constraints.Infinity),
                                        )
                                        val visualHeight = 24.dp.roundToPx()
                                        // Extend the 48 dp hit target upward so it does not overlap the pills below.
                                        layout(placeable.width, visualHeight) {
                                            placeable.placeRelative(0, visualHeight - placeable.height + 4.dp.roundToPx())
                                        }
                                    }
                                    .clickable(enabled = canUndo, role = Role.Button, onClick = onUndo)
                                    .padding(horizontal = 2.dp)
                                    .padding(bottom = 4.dp)
                                    .semantics { testTag = "permission-undo-only-once" },
                                contentAlignment = Alignment.BottomCenter,
                            ) {
                                Box(Modifier.height(24.dp), contentAlignment = Alignment.Center) {
                                    Text(
                                        text = stringResource(R.string.session_permission_only_once),
                                        style = OpenCodeTextStyles.footnote.copy(fontWeight = FontWeight.Medium),
                                        color = if (canUndo) colors.link else colors.tertiaryText,
                                        maxLines = 1,
                                    )
                                }
                            }
                            if (!reducedMotion && phase == PermissionUndoNotice.Phase.Saved) {
                                Spacer(Modifier.width(8.dp))
                                PermissionUndoDrainBar(
                                    key = id,
                                    durationMillis = PERMISSION_UNDO_DURATION.inWholeMilliseconds,
                                )
                            }
                        }

                        PermissionUndoNotice.Phase.Undone -> {
                            OpenCodeIcon(
                                SFSymbol.Checkmark,
                                contentDescription = null,
                                size = 14.dp,
                                tint = colors.diffAddedText,
                            )
                            Spacer(Modifier.width(6.dp))
                            Text(
                                text = stringResource(R.string.session_permission_allowed_once_only),
                                style = OpenCodeTextStyles.footnote,
                                color = colors.secondaryText,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }

                        PermissionUndoNotice.Phase.Failed -> {
                            OpenCodeIcon(
                                SFSymbol.ExclamationmarkTriangle,
                                contentDescription = null,
                                size = 14.dp,
                                tint = colors.danger,
                            )
                            Spacer(Modifier.width(6.dp))
                            Text(
                                text = stringResource(R.string.session_permission_undo_failed),
                                style = OpenCodeTextStyles.footnote,
                                color = colors.danger,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun PermissionUndoDrainBar(key: String, durationMillis: Long) {
    val colors = OpenCodeTheme.colors
    var remaining by remember(key) { mutableFloatStateOf(1f) }
    LaunchedEffect(key, durationMillis) {
        val totalNanos = (durationMillis * 1_000_000L).coerceAtLeast(1L)
        var startNanos = -1L
        while (remaining > 0f) {
            withFrameNanos { now ->
                if (startNanos < 0L) startNanos = now
                val elapsed = (now - startNanos).coerceAtLeast(0L)
                remaining = (1f - elapsed.toFloat() / totalNanos.toFloat()).coerceIn(0f, 1f)
            }
        }
    }
    val track = colors.border
    val fill = colors.link.copy(alpha = 0.7f)
    Box(
        Modifier
            .width(28.dp)
            .height(1.dp)
            .clearAndSetSemantics {}
            .drawBehind {
                drawRect(track)
                val fillWidth = size.width * remaining
                val left = if (layoutDirection == LayoutDirection.Rtl) size.width - fillWidth else 0f
                drawRect(fill, topLeft = Offset(left, 0f), size = Size(fillWidth, size.height))
            },
    )
}

@Composable
internal fun PermissionDenyComposer(
    target: DenyingPermission?,
    draft: String,
    onDraftChange: (String) -> Unit,
    onSubmit: (id: String, message: String?) -> Unit,
    onCancel: () -> Unit,
    mic: (@Composable () -> Unit)? = null,
) {
    var shown by remember { mutableStateOf(target) }
    var focused by remember { mutableStateOf(false) }
    if (target != null) shown = target
    val current = shown ?: return
    val open = target != null
    LaunchedEffect(open, focused) {
        if (!open) {
            if (focused) delay(300)
            shown = null
        }
    }

    val field = remember(current.id) {
        TextFieldState(draft).apply { edit { placeCursorAtEnd() } }
    }
    var lastSynced by remember(current.id) { mutableStateOf(draft) }
    val currentOnDraftChange by rememberUpdatedState(onDraftChange)
    val currentOnSubmit by rememberUpdatedState(onSubmit)
    val currentOnCancel by rememberUpdatedState(onCancel)

    LaunchedEffect(current.id, open) {
        if (!open) return@LaunchedEffect
        snapshotFlow { field.text.toString() }.collectLatest { text ->
            if (text != lastSynced) {
                lastSynced = text
                currentOnDraftChange(text)
            }
        }
    }
    LaunchedEffect(current.id, draft, open) {
        if (!open || draft == lastSynced) return@LaunchedEffect
        lastSynced = draft
        if (field.text.toString() != draft) {
            field.edit {
                replace(0, length, draft)
                placeCursorAtEnd()
            }
        }
    }

    CommentPanelBackHandler(enabled = open, onBack = { if (open) currentOnCancel() })

    val colors = OpenCodeTheme.colors
    val focus = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    LaunchedEffect(field, open) {
        if (!open) return@LaunchedEffect
        focus.requestFocus()
        keyboard?.show()
    }

    val denyLabel = stringResource(ComposerR.string.composer_request_deny)
    val denyAndSendLabel = stringResource(R.string.session_permission_deny_and_send)
    val placeholder = stringResource(R.string.session_permission_deny_placeholder)
    val cancelLabel = stringResource(CoreR.string.common_cancel)
    val hasText = field.text.isNotBlank()
    val submit = {
        if (open) {
            val message = field.text.toString().trim().ifEmpty { null }
            currentOnSubmit(current.id, message)
        }
    }

    Box(
        if (open) {
            Modifier.fillMaxWidth().semantics { testTag = "permission-deny-composer" }
        } else {
            Modifier.layout { _, _ -> layout(0, 0) {} }.clearAndSetSemantics {}
        },
    ) {
        Column(
            Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(ComposerTunables.cornerRadius.dp))
                .verticalScroll(rememberScrollState())
                .padding(start = 4.dp, end = 8.dp, top = 12.dp, bottom = 4.dp),
        ) {
            val preview = remember(denyLabel, current.summary, colors.text, colors.secondaryText, colors.tertiaryText) {
                buildAnnotatedString {
                    withStyle(SpanStyle(color = colors.text, fontWeight = FontWeight.Medium)) {
                        append(denyLabel)
                    }
                    val detail = current.summary.text.trim()
                    if (detail.isNotEmpty()) {
                        withStyle(SpanStyle(color = colors.tertiaryText)) { append(" · ") }
                        withStyle(
                            SpanStyle(
                                color = colors.secondaryText,
                                fontFamily = if (current.summary.isCode) OpenCodeFonts.monospace else null,
                            ),
                        ) {
                            append(detail)
                        }
                    }
                }
            }
            Row(
                Modifier
                    .fillMaxWidth()
                    .padding(start = 12.dp, end = 8.dp, bottom = 8.dp)
                    .height(IntrinsicSize.Min),
            ) {
                Box(
                    Modifier
                        .width(2.dp)
                        .fillMaxHeight()
                        .clip(RoundedCornerShape(1.dp))
                        .background(colors.border),
                )
                Text(
                    text = preview,
                    style = OpenCodeTextStyles.subheadline,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f).padding(start = 10.dp),
                )
            }
            Box(
                Modifier
                    .fillMaxWidth()
                    .padding(start = 12.dp, end = 8.dp, top = 2.dp, bottom = 4.dp)
                    .heightIn(min = 28.dp),
                contentAlignment = Alignment.CenterStart,
            ) {
                if (field.text.isEmpty()) {
                    Text(
                        text = placeholder,
                        style = OpenCodeTextStyles.body,
                        color = colors.tertiaryText,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.clearAndSetSemantics {},
                    )
                }
                BasicTextField(
                    state = field,
                    textStyle = OpenCodeTextStyles.body.copy(color = colors.text),
                    cursorBrush = SolidColor(colors.accent),
                    lineLimits = TextFieldLineLimits.MultiLine(minHeightInLines = 1, maxHeightInLines = 4),
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.Sentences,
                        imeAction = ImeAction.Send,
                    ),
                    onKeyboardAction = { submit() },
                    modifier = Modifier
                        .fillMaxWidth()
                        .focusRequester(focus)
                        .onFocusChanged { focused = it.isFocused }
                        .onPreviewKeyEvent { event ->
                            val sends = event.key == Key.Enter && !event.isShiftPressed
                            if (sends && event.type == KeyEventType.KeyDown) submit()
                            sends
                        }
                        .semantics {
                            contentDescription = placeholder
                            testTag = "permission-deny-input"
                        },
                )
            }
            Row(
                Modifier.fillMaxWidth().heightIn(min = OpenCodeMinTapTarget),
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Box(
                    Modifier
                        .clickable(role = Role.Button, onClickLabel = cancelLabel, onClick = { if (open) currentOnCancel() })
                        .openCodeTapTarget()
                        .semantics {
                            contentDescription = cancelLabel
                            testTag = "permission-deny-cancel"
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    OpenCodeIcon(SFSymbol.Xmark, contentDescription = null, size = 18.dp, tint = colors.secondaryText)
                }
                Spacer(Modifier.weight(1f))
                if (mic != null) mic()
                val interactions = remember { MutableInteractionSource() }
                val buttonLabel = if (hasText) denyAndSendLabel else denyLabel
                Box(
                    Modifier
                        .heightIn(min = OpenCodeMinTapTarget)
                        .clickable(
                            interactionSource = interactions,
                            indication = LocalIndication.current,
                            role = Role.Button,
                            onClick = submit,
                        )
                        .semantics {
                            contentDescription = buttonLabel
                            testTag = "permission-deny-submit"
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    Box(
                        Modifier
                            .motionPress(interactions)
                            .widthIn(min = 64.dp)
                            .heightIn(min = 34.dp)
                            .clip(OpenCodeShape.control)
                            .background(if (hasText) colors.sendButtonBackground else OpenCodeSurfaces.neutralFill)
                            .then(if (hasText) Modifier else Modifier.openCodeHairline(OpenCodeShape.control))
                            .padding(horizontal = 14.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = buttonLabel,
                            style = OpenCodeTextStyles.subheadline.copy(fontWeight = FontWeight.SemiBold),
                            color = if (hasText) colors.sendButtonForeground else colors.text,
                            maxLines = 1,
                        )
                    }
                }
            }
        }
    }
}