package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.ui.theme.KiteColors

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import android.net.Uri
import android.text.Selection
import android.text.Spannable
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.TextPaint
import android.text.style.ClickableSpan
import android.text.style.MetricAffectingSpan
import android.text.style.StrikethroughSpan
import android.text.style.URLSpan
import android.util.TypedValue
import android.view.View
import android.widget.TextView
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.layout.Measurable
import androidx.compose.ui.layout.MeasureResult
import androidx.compose.ui.layout.MeasureScope
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.node.LayoutModifierNode
import androidx.compose.ui.node.ModifierNodeElement
import androidx.compose.ui.node.invalidateMeasurement
import androidx.compose.ui.platform.InspectorInfo
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import kotlin.math.roundToInt
import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.noties.markwon.AbstractMarkwonPlugin
import io.noties.markwon.LinkResolver
import io.noties.markwon.Markwon
import io.noties.markwon.MarkwonConfiguration
import io.noties.markwon.MarkwonSpansFactory
import io.noties.markwon.MarkwonVisitor
import io.noties.markwon.core.CoreProps
import io.noties.markwon.core.MarkwonTheme
import io.noties.markwon.core.spans.BlockQuoteSpan
import io.noties.markwon.core.spans.BulletListItemSpan
import io.noties.markwon.core.spans.CodeBlockSpan
import io.noties.markwon.core.spans.CodeSpan
import io.noties.markwon.core.spans.EmphasisSpan
import io.noties.markwon.core.spans.HeadingSpan
import io.noties.markwon.core.spans.LinkSpan
import io.noties.markwon.core.spans.OrderedListItemSpan
import io.noties.markwon.core.spans.StrongEmphasisSpan
import io.noties.markwon.core.spans.ThematicBreakSpan
import io.noties.markwon.ext.strikethrough.StrikethroughPlugin
import io.noties.markwon.ext.tables.TableAwareMovementMethod
import io.noties.markwon.ext.tables.TableRowSpan
import io.noties.markwon.ext.tables.TableSpan
import io.noties.markwon.ext.tables.TableTheme
import io.noties.markwon.ext.tasklist.TaskListDrawable
import io.noties.markwon.ext.tasklist.TaskListItem
import io.noties.markwon.ext.tasklist.TaskListPlugin
import io.noties.markwon.ext.tasklist.TaskListProps
import io.noties.markwon.ext.tasklist.TaskListSpan
import io.noties.markwon.movement.MovementMethodPlugin
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.commonmark.ext.gfm.strikethrough.Strikethrough
import org.commonmark.ext.gfm.tables.TableBlock
import org.commonmark.ext.gfm.tables.TableCell
import org.commonmark.ext.gfm.tables.TableHead
import org.commonmark.ext.gfm.tables.TablesExtension
import org.commonmark.node.BlockQuote
import org.commonmark.node.Code
import org.commonmark.node.FencedCodeBlock
import org.commonmark.node.Heading
import org.commonmark.node.HtmlBlock
import org.commonmark.node.HtmlInline
import org.commonmark.node.IndentedCodeBlock
import org.commonmark.node.Link
import org.commonmark.node.ListItem
import org.commonmark.node.Node
import org.commonmark.node.StrongEmphasis
import org.commonmark.node.ThematicBreak
import org.commonmark.parser.Parser

/** Provides the enclosing bubble's inner content width budget to MarkdownTextView (§5.7). */
internal val LocalMarkdownMaxContentWidth = compositionLocalOf { Dp.Unspecified }

/** Scopes streaming reveal pacer state per message item so session/row changes reset cleanly (§5.7). */
internal val LocalStreamingMessageKey = compositionLocalOf<Any?> { null }

/** Optional test override for reduced-motion streaming reveal behavior (§5.7). */
internal val LocalStreamingReduceMotionOverride = compositionLocalOf<Boolean?> { null }

/** Optional test hook invoked at the start of every [MarkdownTextView.onDraw] call (§5.7). */
internal val LocalMarkdownDrawObserver = compositionLocalOf<((MarkdownTextView) -> Unit)?> { null }

/** Internal scoped committed-draw `(blockIndex, cursorOffset)` and selection callbacks (§5.7 Blockers 7 & 9). */
internal val LocalStreamingCommittedDraw = compositionLocalOf<((Int, Int) -> Unit)?> { null }
internal val LocalStreamingVisibleCursor = compositionLocalOf { 0 }
private val LocalStreamingSelectionChanged = compositionLocalOf<((Boolean) -> Unit)?> { null }

private data class MarkdownLayoutSyncKey(
    val contentKey: Any?,
    val size: Float,
    val maxContentWidthPx: Int,
)

/**
 * Marks Compose's AndroidViewHolder LayoutNode dirty synchronously in the same frame whenever the
 * bound Markdown content/style/width budget changes (§5.7), eliminating 1-frame layout lag during
 * streaming line growth.
 */
private fun Modifier.syncAndroidViewLayoutKey(key: MarkdownLayoutSyncKey): Modifier =
    this.then(SyncAndroidViewLayoutElement(key))

private data class SyncAndroidViewLayoutElement(
    val key: MarkdownLayoutSyncKey,
) : ModifierNodeElement<SyncAndroidViewLayoutNode>() {
    override fun create(): SyncAndroidViewLayoutNode = SyncAndroidViewLayoutNode(key)

    override fun update(node: SyncAndroidViewLayoutNode) {
        if (node.key != key) {
            node.key = key
            node.invalidateMeasurement()
        }
    }

    override fun InspectorInfo.inspectableProperties() {
        name = "syncAndroidViewLayoutKey"
        properties["key"] = key
    }
}

private class SyncAndroidViewLayoutNode(
    var key: MarkdownLayoutSyncKey,
) : Modifier.Node(), LayoutModifierNode {
    override fun MeasureScope.measure(
        measurable: Measurable,
        constraints: Constraints,
    ): MeasureResult {
        val placeable = measurable.measure(constraints)
        return layout(placeable.width, placeable.height) {
            placeable.place(0, 0)
        }
    }
}

/** Presentation only: original Markdown remains in the shared message history. */
@Composable
fun MarkdownMessage(
    text: String,
    modifier: Modifier = Modifier,
    color: Color = LocalContentColor.current,
    size: Float = 16f,
    streaming: Boolean = false,
    attachments: List<AttachmentInfo> = emptyList(),
    onInspect: () -> Unit = {},
    onAttachmentClick: (AttachmentInfo) -> Unit = {},
    maxContentWidth: Dp = Dp.Unspecified,
    streamingKey: Any? = null,
    reduceMotionOverride: Boolean? = null,
) {
    val context = LocalContext.current
    val density = LocalDensity.current
    val screenWidthDp = LocalConfiguration.current.screenWidthDp
    val allowAttachments = attachments.isNotEmpty()
    val effectiveKey = streamingKey ?: LocalStreamingMessageKey.current
    val effectiveReduceMotion = reduceMotionOverride ?: LocalStreamingReduceMotionOverride.current
    val parentCoordinator = LocalStreamingRevealCoordinator.current
    val blockIndex = LocalStreamingBlockIndex.current
    val isTrailingBlock = LocalStreamingIsTrailingBlock.current
    val parentVisible = LocalStreamingRowVisible.current
    val localCoordinator = remember(effectiveKey, parentCoordinator) {
        parentCoordinator ?: StreamingMessageRevealCoordinator(effectiveKey)
    }
    var selfVisible by remember(effectiveKey, blockIndex) { mutableStateOf(true) }
    val effectiveVisible = parentVisible && selfVisible
    val onSelectionActiveChanged = remember(localCoordinator, blockIndex) {
        { active: Boolean ->
            localCoordinator.setBlockSelectionActive(blockIndex, active)
        }
    }
    val onCommittedDraw = remember(localCoordinator) {
        { drawnBlockIndex: Int, drawnCursorOffset: Int ->
            localCoordinator.notifyCommittedDraw(drawnBlockIndex, drawnCursorOffset)
        }
    }
    // Pace ALL active streaming runs including inline-attachment text runs (`atomicAttachmentLinks = allowAttachments`)
    // so `[name](kite-attachment:N)` reveals atomically while surrounding prose advances +1 grapheme/frame (§5.7 Blocker 9d).
    // Selection and expanded-table modal inspection flush message-wide via `localCoordinator.messageFlushedByUser` (Blocker 9).
    val visibleText = rememberStreamingVisibleText(
        text = text,
        streaming = streaming,
        flushedByUser = false,
        itemKey = effectiveKey,
        reduceMotionOverride = effectiveReduceMotion,
        atomicAttachmentLinks = allowAttachments,
        coordinator = localCoordinator,
        blockIndex = blockIndex,
        isTrailingBlock = isTrailingBlock,
        isVisible = effectiveVisible,
    )
    val resolvedMaxContentWidth = when {
        maxContentWidth != Dp.Unspecified -> maxContentWidth
        LocalMarkdownMaxContentWidth.current != Dp.Unspecified -> LocalMarkdownMaxContentWidth.current
        else -> (screenWidthDp - 54).coerceAtLeast(160).dp
    }
    val maxContentWidthPx = with(density) { resolvedMaxContentWidth.toPx().roundToInt().coerceAtLeast(1) }

    // Per-message frozen-prefix cache prevents global LRU thrashing on >2,048 frozen blocks (§5.7 Blocker 10).
    val prefixMemo = remember(effectiveKey, blockIndex) {
        MarkdownDocumentCache.MessagePrefixMemo<RenderedBlockPlan>()
    }
    // Resolve one unified immutable block plan before any rendering short-circuit so
    // streaming -> finalized promotion runs with zero re-parsing and tables never double-parse.
    // Open streaming lines keep tentative block/ref-def syntax as plain text until newline/finalized (§5.7 B-1).
    val plan = remember(context, visibleText, streaming, allowAttachments, prefixMemo) {
        MarkdownRenderer.resolveDocument(
            context = context,
            value = visibleText,
            streaming = streaming,
            allowAttachments = allowAttachments,
            prefixMemo = prefixMemo,
            protectUnconfirmedRefDef = streaming,
        )
    }
    val tableBody = remember(context, plan.key.effective, plan.key.allowAttachments, plan.hasTable) {
        if (plan.hasTable) MarkdownRenderer.materialize(context, plan) else null
    }
    val hostView = LocalView.current
    val viewportBounds = LocalStreamingViewportBounds.current
    val visibilityModifier = modifier.onGloballyPositioned { coords ->
        val bounds = coords.boundsInWindow()
        val visibleNow = if (!coords.isAttached) {
            false
        } else if (viewportBounds != null && !viewportBounds.isEmpty) {
            // Check intersection against the LazyColumn viewport bounds (A-P1) so blocks
            // clipped below the list behind the composer bar are not treated as visible.
            bounds.bottom >= viewportBounds.top - 1f && bounds.top <= viewportBounds.bottom + 1f
        } else if (coords.size.width > 0 && coords.size.height > 0) {
            !bounds.isEmpty
        } else {
            val winH = hostView.height.toFloat()
            winH <= 0f || (bounds.top >= -1f && bounds.top <= winH + 1f)
        }
        if (selfVisible != visibleNow) selfVisible = visibleNow
    }
    CompositionLocalProvider(
        LocalStreamingRevealCoordinator provides localCoordinator,
        LocalStreamingCommittedDraw provides onCommittedDraw,
        LocalStreamingVisibleCursor provides visibleText.length,
        LocalStreamingSelectionChanged provides onSelectionActiveChanged,
    ) {
        if (tableBody != null) {
            MarkdownWithTables(tableBody, visibilityModifier, color, size, attachments, onInspect, onAttachmentClick)
        } else {
            MarkdownPlanBody(plan, visibilityModifier, color, size, attachments, maxContentWidthPx, onInspect, onAttachmentClick)
        }
    }
}

@Composable
private fun MarkdownPlanBody(
    plan: MarkdownDocumentPlan,
    modifier: Modifier,
    color: Color,
    size: Float,
    attachments: List<AttachmentInfo>,
    maxContentWidthPx: Int,
    onInspect: () -> Unit,
    onAttachmentClick: (AttachmentInfo) -> Unit,
) {
    val drawObserver = LocalMarkdownDrawObserver.current
    val committedDraw = LocalStreamingCommittedDraw.current
    val blockIndex = LocalStreamingBlockIndex.current
    val visibleCursor = LocalStreamingVisibleCursor.current
    val selectionChanged = LocalStreamingSelectionChanged.current
    val layoutSyncKey = MarkdownLayoutSyncKey(plan.key, size, maxContentWidthPx)
    AndroidView(
        factory = { MarkdownTextView(it).apply { clipToOutline = true } },
        onReset = { it.resetForReuse() },
        update = {
            if (it.currentTextColor != color.toArgb()) it.setTextColor(color.toArgb())
            it.setTextSize(TypedValue.COMPLEX_UNIT_SP, size)
            it.updateMaxContentWidthPx(maxContentWidthPx)
            it.onInspect = onInspect
            it.onSelectionActiveChanged = selectionChanged
            it.onCommittedDraw = committedDraw
            it.onDrawObserver = drawObserver
            it.updateStreamingDrawScope(blockIndex, visibleCursor)
            it.bindPlan(plan, attachments, onAttachmentClick)
        },
        modifier = modifier.syncAndroidViewLayoutKey(layoutSyncKey).clipToBounds(),
    )
}

@Composable
internal fun MarkdownBody(
    text: String,
    parsed: Spanned?,
    modifier: Modifier,
    color: Color,
    size: Float,
    streaming: Boolean,
    attachments: List<AttachmentInfo>,
    onInspect: () -> Unit,
    onAttachmentClick: (AttachmentInfo) -> Unit,
) {
    val density = LocalDensity.current
    val screenWidthDp = LocalConfiguration.current.screenWidthDp
    val localMaxWidth = LocalMarkdownMaxContentWidth.current
    val resolvedMaxContentWidth = if (localMaxWidth != Dp.Unspecified) localMaxWidth else (screenWidthDp - 54).coerceAtLeast(160).dp
    val maxContentWidthPx = with(density) { resolvedMaxContentWidth.toPx().roundToInt().coerceAtLeast(1) }
    val drawObserver = LocalMarkdownDrawObserver.current
    val committedDraw = LocalStreamingCommittedDraw.current
    val blockIndex = LocalStreamingBlockIndex.current
    val visibleCursor = LocalStreamingVisibleCursor.current
    val selectionChanged = LocalStreamingSelectionChanged.current
    val layoutSyncKey = MarkdownLayoutSyncKey(
        contentKey = if (parsed != null) System.identityHashCode(parsed) else (text to streaming),
        size = size,
        maxContentWidthPx = maxContentWidthPx,
    )
    AndroidView(
        factory = { MarkdownTextView(it).apply { clipToOutline = true } },
        onReset = { it.resetForReuse() },
        update = {
            if (it.currentTextColor != color.toArgb()) it.setTextColor(color.toArgb())
            it.setTextSize(TypedValue.COMPLEX_UNIT_SP, size)
            it.updateMaxContentWidthPx(maxContentWidthPx)
            it.onInspect = onInspect
            it.onSelectionActiveChanged = selectionChanged
            it.onCommittedDraw = committedDraw
            it.onDrawObserver = drawObserver
            it.updateStreamingDrawScope(blockIndex, visibleCursor)
            if (parsed != null) it.bindParsed(parsed, attachments, onAttachmentClick)
            else it.bind(text, streaming, attachments, onAttachmentClick)
        },
        modifier = modifier.syncAndroidViewLayoutKey(layoutSyncKey).clipToBounds(),
    )
}

/**
 * Background prewarm entry point for nearby non-streaming transcript items.
 * Reconstructs the exact rendering input via [itemContentRuns] and [inlineFileMarkdown],
 * deduplicates by [MarkdownKey], bounds total work per call, and honors coroutine cancellation.
 */
suspend fun prewarmMarkdown(context: Context, items: List<ItemInfo>) {
    if (items.isEmpty()) return
    val appContext = context.applicationContext
    withContext(MarkdownRenderer.prewarmDispatcher) {
        runBoundedPrewarm(
            items = items,
            onCheckActive = { currentCoroutineContext().ensureActive() },
            buildKey = { markdown, allowAttachments ->
                MarkdownRenderer.buildKey(markdown, streaming = false, allowAttachments = allowAttachments)
            },
            prewarmKey = { key -> MarkdownRenderer.prewarmKey(appContext, key) },
        )
    }
}

/** Styled control labels keep their parent's selection action and original wire value. */
@Composable
fun MarkdownLabel(text: String, modifier: Modifier = Modifier, color: Color = KiteColors.Text, size: Float = 13f) {
    val context = LocalContext.current
    val label = remember(text, context) { markdownLabel(context, text) }
    Text(label, modifier = modifier, color = color, fontSize = size.sp)
}

fun markdownLabel(context: Context, source: String): AnnotatedString {
    val text = MarkdownRenderer.get(context).toMarkdown(normalizeCjkStrong(source))
    return buildAnnotatedString {
        append(text.toString())
        for (span in text.getSpans(0, text.length, Any::class.java)) {
            val style = when (span) {
                is StrongEmphasisSpan -> SpanStyle(fontWeight = FontWeight.Bold)
                is EmphasisSpan -> SpanStyle(fontStyle = FontStyle.Italic)
                is CodeSpan -> SpanStyle(fontFamily = FontFamily.Monospace, fontSize = .9.em, color = KiteColors.Code, background = KiteColors.CodeSurface)
                is StrikethroughSpan -> SpanStyle(textDecoration = TextDecoration.LineThrough)
                is URLSpan -> SpanStyle(color = KiteColors.Link, textDecoration = TextDecoration.Underline)
                else -> continue
            }
            addStyle(style, text.getSpanStart(span), text.getSpanEnd(span))
        }
    }
}

class MarkdownTextView(context: Context) : TextView(context) {
    private val markdown = MarkdownRenderer.get(context)
    private var tableRows = emptyArray<MarkdownTableRow>()
    private var widthLimit = 0
    private var maxContentWidthPx = 0
    private var boundEffective: String? = null
    private var boundAllowAttachments = false
    private var boundSpans: Spanned? = null
    private var attachments = emptyList<AttachmentInfo>()
    private var onAttachmentClick: (AttachmentInfo) -> Unit = {}
    internal var onInspect: (() -> Unit)? = null
    internal var onSelectionActiveChanged: ((Boolean) -> Unit)? = null
    internal var onCommittedDraw: ((Int, Int) -> Unit)? = null
    internal var onDrawObserver: ((MarkdownTextView) -> Unit)? = null
    private var boundBlockIndex: Int = -1
    private var boundCursorOffset: Int = -1
    private var drawnCurrentContent: Boolean = false
    private var selectionCurrentlyActive: Boolean = false

    init {
        setPadding(0, 0, 0, 0)
        includeFontPadding = false
        setLineSpacing(0f, 1.3f)
        setHorizontallyScrolling(false)
        isHorizontalScrollBarEnabled = false
        isVerticalScrollBarEnabled = false
        setTextIsSelectable(true)
        setHorizontallyScrolling(false)
        setTextColor(KiteColors.Text.toArgb())
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
    }

    internal fun updateMaxContentWidthPx(maxPx: Int) {
        val sanitized = maxPx.coerceAtLeast(0)
        if (maxContentWidthPx == sanitized) return
        maxContentWidthPx = sanitized
        if (sanitized > 0) {
            maxWidth = sanitized
        }
        forceLayout()
        (parent as? View)?.forceLayout()
        requestLayout()
    }

    override fun onSelectionChanged(selStart: Int, selEnd: Int) {
        super.onSelectionChanged(selStart, selEnd)
        val active = selStart >= 0 && selEnd > selStart
        if (active != selectionCurrentlyActive) {
            selectionCurrentlyActive = active
            onSelectionActiveChanged?.invoke(active)
        }
        if (active) onInspect?.invoke()
    }

    override fun onDetachedFromWindow() {
        if (selectionCurrentlyActive) {
            selectionCurrentlyActive = false
            onSelectionActiveChanged?.invoke(false)
        }
        super.onDetachedFromWindow()
    }

    /** Keep the measured view reusable without carrying selection, stale cap, or actions to another row. */
    internal fun resetForReuse() {
        if (selectionCurrentlyActive) {
            selectionCurrentlyActive = false
            onSelectionActiveChanged?.invoke(false)
        }
        onInspect = null
        onSelectionActiveChanged = null
        onCommittedDraw = null
        onDrawObserver = null
        boundBlockIndex = -1
        boundCursorOffset = -1
        drawnCurrentContent = false
        clearFocus()
        (text as? Spannable)?.let { Selection.removeSelection(it) }
        scrollTo(0, 0)
        maxContentWidthPx = 0
        maxWidth = Int.MAX_VALUE
        attachments = emptyList()
        onAttachmentClick = {}
    }

    internal fun updateStreamingDrawScope(blockIndex: Int, cursorOffset: Int) {
        boundBlockIndex = blockIndex
        boundCursorOffset = cursorOffset
    }

    fun bind(
        value: String,
        inProgress: Boolean = false,
        files: List<AttachmentInfo> = emptyList(),
        onFileClick: (AttachmentInfo) -> Unit = {},
    ) {
        val allowAttachments = files.isNotEmpty()
        // Resolve (and promote on streaming -> finalized) BEFORE any identical-text early return.
        val plan = MarkdownRenderer.resolveDocument(context, value, inProgress, allowAttachments)
        bindPlan(plan, files, onFileClick)
    }

    internal fun bindPlan(
        plan: MarkdownDocumentPlan,
        files: List<AttachmentInfo>,
        onFileClick: (AttachmentInfo) -> Unit,
    ) {
        attachments = files
        onAttachmentClick = onFileClick
        // The response phase can change while the visible Markdown stays identical.
        // Retain the selectable text and its layout across those updates.
        if (boundSpans == null &&
            boundEffective == plan.key.effective &&
            boundAllowAttachments == plan.key.allowAttachments
        ) {
            // Release without waiting for onDraw when this exact effective Markdown has ALREADY
            // painted on screen or contains only whitespace/empty text (§5.7 liveness / A-P1).
            if ((drawnCurrentContent || plan.key.effective.isBlank()) &&
                boundBlockIndex >= 0 && boundCursorOffset >= 0
            ) {
                onCommittedDraw?.invoke(boundBlockIndex, boundCursorOffset)
            }
            return
        }
        boundSpans = null
        boundEffective = plan.key.effective
        boundAllowAttachments = plan.key.allowAttachments
        // Materialize fresh per-view spans (MarkdownTableRow, CompactCodeSpan, OrderedListItemSpan, etc.).
        applyMarkdown(MarkdownRenderer.materialize(context, plan))
    }

    internal fun bindParsed(
        parsed: Spanned,
        files: List<AttachmentInfo>,
        onFileClick: (AttachmentInfo) -> Unit,
    ) {
        attachments = files
        onAttachmentClick = onFileClick
        if (boundSpans === parsed) {
            if ((drawnCurrentContent || parsed.isEmpty()) &&
                boundBlockIndex >= 0 && boundCursorOffset >= 0
            ) {
                onCommittedDraw?.invoke(boundBlockIndex, boundCursorOffset)
            }
            return
        }
        boundEffective = null
        boundAllowAttachments = false
        boundSpans = parsed
        applyMarkdown(parsed)
    }

    private fun effectiveTableWidthLimit(): Int = when {
        widthLimit > 0 && maxContentWidthPx > 0 -> minOf(widthLimit, maxContentWidthPx)
        widthLimit > 0 -> widthLimit
        maxContentWidthPx > 0 -> maxContentWidthPx
        else -> 0
    }

    private fun applyMarkdown(parsed: Spanned) {
        drawnCurrentContent = false
        tableRows = parsed.getSpans(0, parsed.length, MarkdownTableRow::class.java)
        setHorizontallyScrolling(false)
        val tableWidth = effectiveTableWidthLimit()
        if (tableRows.isNotEmpty() && tableWidth > 0) measureTables(tableWidth)
        markdown.setParsedMarkdown(this, parsed)
        setHorizontallyScrolling(false)
        if (!hasSelection() && (scrollX != 0 || scrollY != 0)) scrollTo(0, 0)
        (text as? Spanned)?.let { body ->
            body.getSpans(0, body.length, CompactCodeSpan::class.java).forEach { it.drawCompactBackground = true }
        }
        // Compose AndroidViewHolder assigns LayoutParams(MATCH_PARENT, MATCH_PARENT), which causes
        // AOSP TextView.checkForRelayout() to skip requestLayout() when text widens without changing
        // line count. Force both this view and its AndroidViewHolder parent to re-measure in the
        // same frame alongside SyncAndroidViewLayoutElement (§5.7).
        forceLayout()
        (parent as? View)?.forceLayout()
        requestLayout()
        invalidate()
    }

    private fun measureTables(limit: Int = widthLimit) {
        val available = (limit - compoundPaddingLeft - compoundPaddingRight).coerceAtLeast(1)
        for (row in tableRows) row.measure(available, paint)
    }

    private fun defaultBoundedWidthPx(): Int {
        val density = resources.displayMetrics.density
        val maxAssistantPx = (ASSISTANT_BUBBLE_MAX_WIDTH_DP * density).roundToInt()
        val chromePaddingPx = (54f * density).roundToInt()
        val screenBoundedPx = (resources.displayMetrics.widthPixels - chromePaddingPx)
            .coerceAtLeast((160f * density).roundToInt())
        return minOf(maxAssistantPx, screenBoundedPx)
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val specMode = MeasureSpec.getMode(widthMeasureSpec)
        val specSize = MeasureSpec.getSize(widthMeasureSpec)
        val fallbackMax = if (maxContentWidthPx > 0) maxContentWidthPx else defaultBoundedWidthPx()
        val boundedMax = when {
            specMode == MeasureSpec.UNSPECIFIED -> fallbackMax
            maxContentWidthPx > 0 -> minOf(specSize, maxContentWidthPx)
            else -> specSize
        }.coerceAtLeast(1)
        widthLimit = boundedMax
        if (maxWidth != boundedMax) {
            maxWidth = boundedMax
        }
        if (tableRows.isEmpty()) {
            val constrainedMode = if (specMode == MeasureSpec.EXACTLY) MeasureSpec.EXACTLY else MeasureSpec.AT_MOST
            super.onMeasure(MeasureSpec.makeMeasureSpec(boundedMax, constrainedMode), heightMeasureSpec)
            val streamingNonZero = boundBlockIndex >= 0
            val clampedWidth = measuredWidth
                .coerceAtMost(boundedMax)
                .let { if (streamingNonZero) it.coerceAtLeast(1) else it }
            val clampedHeight = if (streamingNonZero) measuredHeight.coerceAtLeast(1) else measuredHeight
            if (clampedWidth != measuredWidth || clampedHeight != measuredHeight) {
                setMeasuredDimension(clampedWidth, clampedHeight)
            }
            return
        }
        // A table needs the bubble's width even if its only other content is a short title.
        measureTables(boundedMax)
        super.onMeasure(MeasureSpec.makeMeasureSpec(boundedMax, MeasureSpec.EXACTLY), heightMeasureSpec)
    }

    internal fun openAttachment(index: Int) {
        attachments.getOrNull(index)?.let(onAttachmentClick)
    }

    // Paint.bgColor fills the entire TextView line, including its extra leading.
    // Draw only the code font's own band, leaving line breaking/selection native.
    fun inlineCodeBackgrounds(): List<RectF> {
        val body = text as? Spanned ?: return emptyList()
        val lines = layout ?: return emptyList()
        val padding = resources.displayMetrics.density
        val maxContentW = (width - totalPaddingLeft - totalPaddingRight).coerceAtLeast(0).toFloat()
        val maxContentH = (height - totalPaddingTop - totalPaddingBottom).coerceAtLeast(0).toFloat()
        val result = ArrayList<RectF>()
        for (span in body.getSpans(0, body.length, CompactCodeSpan::class.java)) {
            val start = body.getSpanStart(span)
            val end = body.getSpanEnd(span)
            if (start >= end) continue
            val codePaint = TextPaint(paint)
            body.getSpans(start, start + 1, MetricAffectingSpan::class.java).forEach { it.updateMeasureState(codePaint) }
            val metrics = codePaint.fontMetrics
            for (line in lines.getLineForOffset(start)..lines.getLineForOffset(end - 1)) {
                val from = maxOf(start, lines.getLineStart(line))
                var to = minOf(end, lines.getLineEnd(line))
                while (to > from && body[to - 1] == '\n') to--
                if (from >= to) continue
                // Selection geometry also handles leading margins, wrapping and bidi runs.
                val path = Path()
                lines.getSelectionPath(from, to, path)
                val baseline = lines.getLineBaseline(line)
                val top = maxOf(lines.getLineTop(line).toFloat(), baseline + metrics.ascent - padding)
                val bottom = minOf(lines.getLineBottom(line).toFloat(), baseline + metrics.descent + padding)
                val lineRight = if (maxContentW > 0f) minOf(lines.width.toFloat(), lines.getLineRight(line), maxContentW) else minOf(lines.width.toFloat(), lines.getLineRight(line))
                val clampedBottom = if (maxContentH > 0f) minOf(bottom, maxContentH) else bottom
                // An end offset at a soft wrap also selects a zero-width contour on
                // the next line. Intersect before taking bounds so that contour
                // cannot extend this line's background across the list prefix.
                val band = Path().apply {
                    addRect(
                        maxOf(0f, lines.getLineLeft(line)),
                        maxOf(0f, top),
                        maxOf(0f, lineRight),
                        maxOf(0f, clampedBottom),
                        Path.Direction.CW,
                    )
                }
                path.op(band, Path.Op.INTERSECT)
                if (!path.isEmpty) {
                    val bounds = RectF()
                    path.computeBounds(bounds, true)
                    result.add(bounds)
                }
            }
        }
        return result
    }

    override fun onDraw(canvas: Canvas) {
        onDrawObserver?.invoke(this)
        // Hard clip inside measured bounds so streaming layout updates or Markwon CodeBlockSpan
        // backgrounds can never paint past the enclosing bubble (§5.7).
        val clipSaved = canvas.save()
        canvas.clipRect(0, 0, width, height)
        val background = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = KiteColors.CodeSurface.toArgb() }
        val saved = canvas.save()
        canvas.translate(totalPaddingLeft.toFloat(), totalPaddingTop.toFloat())
        val radius = 3 * resources.displayMetrics.density
        inlineCodeBackgrounds().forEach { canvas.drawRoundRect(it, radius, radius, background) }
        canvas.restoreToCount(saved)
        super.onDraw(canvas)
        canvas.restoreToCount(clipSaved)
        drawnCurrentContent = true
        if (boundBlockIndex >= 0 && boundCursorOffset >= 0) {
            onCommittedDraw?.invoke(boundBlockIndex, boundCursorOffset)
        }
    }
}

/** Native text spans wrap with the sentence and retain selection and list margins. */
internal class InlineAttachmentSpan(private val index: Int) : ClickableSpan() {
    override fun onClick(widget: View) {
        (widget as? MarkdownTextView)?.openAttachment(index)
    }

    override fun updateDrawState(paint: TextPaint) {
        paint.color = KiteColors.Link.toArgb()
        paint.isUnderlineText = true
    }
}

internal class CompactCodeSpan(theme: MarkwonTheme) : CodeSpan(theme) {
    var drawCompactBackground = false

    override fun updateMeasureState(paint: TextPaint) {
        super.updateMeasureState(paint)
        paint.textSize *= .9f
    }

    override fun updateDrawState(paint: TextPaint) {
        super.updateDrawState(paint)
        paint.textSize *= .9f
        // Other renderers (notably table cells) retain their standard background.
        if (drawCompactBackground) paint.bgColor = android.graphics.Color.TRANSPARENT
    }
}

// --- Immutable Cached Rendering Blueprints ----------------------------------

internal sealed interface MarkdownSpanKind {
    data object Strong : MarkdownSpanKind
    data object Emphasis : MarkdownSpanKind
    data object Strikethrough : MarkdownSpanKind
    data object InlineCode : MarkdownSpanKind
    data object CodeBlock : MarkdownSpanKind
    data object BlockQuote : MarkdownSpanKind
    data class Heading(val level: Int) : MarkdownSpanKind
    data class BulletListItem(val level: Int) : MarkdownSpanKind
    data class OrderedListItem(val number: String) : MarkdownSpanKind
    data object ThematicBreak : MarkdownSpanKind
    data class TaskList(val done: Boolean) : MarkdownSpanKind
    data class ExternalLink(val url: String) : MarkdownSpanKind
    data class AttachmentLink(val index: Int) : MarkdownSpanKind
    data object TableBlock : MarkdownSpanKind
    data class TableRow(
        val header: Boolean,
        val odd: Boolean,
        val cells: List<ImmutableTableCell>,
    ) : MarkdownSpanKind
}

internal data class ImmutableTableCell(
    val alignment: Int,
    val text: String,
    val spans: List<MarkdownSpanRecord>,
)

internal data class MarkdownSpanRecord(
    val kind: MarkdownSpanKind,
    val start: Int,
    val end: Int,
    val flags: Int,
)

internal data class RenderedBlockPlan(
    val text: String,
    val spans: List<MarkdownSpanRecord>,
    val hasTable: Boolean,
)

internal data class MarkdownDocumentPlan(
    val key: MarkdownKey,
    val blocks: List<RenderedBlockPlan>,
    val hasTable: Boolean,
)

/** Unique-identity marker attached temporarily during Markwon.render() before extraction. */
private class BlueprintSpanMarker(val kind: MarkdownSpanKind)

object MarkdownRenderer {
    @Volatile private var instance: Markwon? = null
    @Volatile private var blueprintNoAttachments: Markwon? = null
    @Volatile private var blueprintWithAttachments: Markwon? = null
    @Volatile private var prewarmNoAttachments: Markwon? = null
    @Volatile private var prewarmWithAttachments: Markwon? = null
    @Volatile private var cachedTableThemeDensity: Float = -1f
    @Volatile private var cachedTableTheme: TableTheme? = null

    internal val prewarmDispatcher = Dispatchers.Default.limitedParallelism(2)
    private val inFlightPrewarm = ConcurrentHashMap.newKeySet<MarkdownKey>()
    private val documentCache = MarkdownDocumentCache<RenderedBlockPlan>(
        maxEntries = 256,
        maxBytes = 8L * 1024L * 1024L,
    )

    fun get(context: Context): Markwon = instance ?: synchronized(this) {
        instance ?: create(context.applicationContext).also { instance = it }
    }

    fun isExternalLink(link: String): Boolean = when (Uri.parse(link).scheme?.lowercase(Locale.ROOT)) {
        "http", "https" -> !Uri.parse(link).host.isNullOrBlank()
        "mailto" -> !Uri.parse(link).schemeSpecificPart.isNullOrBlank()
        else -> false
    }

    internal fun buildKey(
        value: String,
        streaming: Boolean,
        allowAttachments: Boolean,
        protectUnconfirmedRefDef: Boolean = false,
    ): MarkdownKey {
        val raw = normalizeCjkStrong(value)
        val effective = stabilizeStreamingTail(raw, streaming, protectUnconfirmedRefDef)
        return MarkdownKey(raw = raw, effective = effective, allowAttachments = allowAttachments)
    }

    internal fun resolveDocument(
        context: Context,
        value: String,
        streaming: Boolean,
        allowAttachments: Boolean,
        prefixMemo: MarkdownDocumentCache.MessagePrefixMemo<RenderedBlockPlan>? = null,
        protectUnconfirmedRefDef: Boolean = false,
    ): MarkdownDocumentPlan {
        val key = buildKey(value, streaming, allowAttachments, protectUnconfirmedRefDef)
        val parser = blueprintParser(context.applicationContext, allowAttachments, forPrewarm = false)
        val blocks = documentCache.document(key, streaming, prefixMemo) { slice ->
            parseBlockPlan(parser, slice)
        }
        return MarkdownDocumentPlan(
            key = key,
            blocks = blocks,
            hasTable = blocks.any { it.hasTable },
        )
    }

    internal fun prewarmKey(context: Context, key: MarkdownKey): Boolean {
        if (key.raw.isEmpty() && key.effective.isEmpty()) return false
        if (key.effective.length > MAX_PREWARM_CHARS) return false
        if (documentCache.containsFinalized(key)) return false
        if (!inFlightPrewarm.add(key)) return false
        return try {
            val parser = blueprintParser(context.applicationContext, key.allowAttachments, forPrewarm = true)
            documentCache.prewarm(key) { slice ->
                parseBlockPlan(parser, slice)
            }
            true
        } finally {
            inFlightPrewarm.remove(key)
        }
    }

    /**
     * Materializes an immutable [MarkdownDocumentPlan] into a fresh [Spanned] with per-view
     * span instances so mutable spans (`MarkdownTableRow`, `CompactCodeSpan`, `OrderedListItemSpan`,
     * `TaskListSpan`) are never shared across views.
     */
    internal fun materialize(context: Context, plan: MarkdownDocumentPlan): Spanned {
        val markwon = get(context)
        val config = markwon.configuration()
        val theme = config.theme()
        val linkResolver = config.linkResolver()
        val tableTheme = tableThemeFor(context)

        val builder = SpannableStringBuilder()
        for (block in plan.blocks) {
            if (block.text.isEmpty()) continue
            if (builder.isNotEmpty()) {
                if (builder[builder.length - 1] != '\n') builder.append('\n')
                builder.append('\n')
            }
            val baseOffset = builder.length
            builder.append(block.text)
            applyRecords(builder, block.spans, baseOffset, theme, linkResolver, tableTheme)
        }
        if (builder.isEmpty() && plan.key.effective.isNotEmpty()) {
            builder.append(plan.key.effective)
        }
        return builder
    }

    internal fun cacheStats(): MarkdownCacheStats = documentCache.statsSnapshot()

    internal fun clearStreamingCacheForTesting() {
        documentCache.clearStreaming()
    }

    internal fun resetCacheForTesting() {
        documentCache.clearAll()
    }

    private fun applyRecords(
        target: SpannableStringBuilder,
        records: List<MarkdownSpanRecord>,
        baseOffset: Int,
        theme: MarkwonTheme,
        linkResolver: LinkResolver,
        tableTheme: TableTheme,
    ) {
        val length = target.length
        for (record in records) {
            val start = baseOffset + record.start
            val end = baseOffset + record.end
            if (start < 0 || end <= start || end > length) continue
            val span = instantiateSpan(record.kind, theme, linkResolver, tableTheme)
            target.setSpan(span, start, end, record.flags)
        }
    }

    private fun instantiateSpan(
        kind: MarkdownSpanKind,
        theme: MarkwonTheme,
        linkResolver: LinkResolver,
        tableTheme: TableTheme,
    ): Any = when (kind) {
        MarkdownSpanKind.Strong -> StrongEmphasisSpan()
        MarkdownSpanKind.Emphasis -> EmphasisSpan()
        MarkdownSpanKind.Strikethrough -> StrikethroughSpan()
        MarkdownSpanKind.InlineCode -> CompactCodeSpan(theme)
        MarkdownSpanKind.CodeBlock -> CodeBlockSpan(theme)
        MarkdownSpanKind.BlockQuote -> BlockQuoteSpan(theme)
        is MarkdownSpanKind.Heading -> HeadingSpan(theme, kind.level)
        is MarkdownSpanKind.BulletListItem -> BulletListItemSpan(theme, kind.level)
        is MarkdownSpanKind.OrderedListItem -> OrderedListItemSpan(theme, kind.number)
        MarkdownSpanKind.ThematicBreak -> ThematicBreakSpan(theme)
        is MarkdownSpanKind.TaskList -> TaskListSpan(
            theme,
            TaskListDrawable(KiteColors.Link.toArgb(), KiteColors.Muted.toArgb(), KiteColors.OnAccent.toArgb()),
            kind.done,
        )
        is MarkdownSpanKind.ExternalLink -> LinkSpan(theme, kind.url, linkResolver)
        is MarkdownSpanKind.AttachmentLink -> InlineAttachmentSpan(kind.index)
        MarkdownSpanKind.TableBlock -> TableSpan()
        is MarkdownSpanKind.TableRow -> {
            val cells = kind.cells.map { cell ->
                val cellBuilder = SpannableStringBuilder(cell.text)
                applyRecords(cellBuilder, cell.spans, 0, theme, linkResolver, tableTheme)
                TableRowSpan.Cell(cell.alignment, cellBuilder)
            }
            MarkdownTableRow(tableTheme, cells, kind.header, kind.odd)
        }
    }

    private fun parseBlockPlan(parser: Markwon, slice: String): RenderedBlockPlan {
        val node = parser.parse(slice)
        val rendered = parser.render(node)
        val records = extractSpanRecords(rendered)
        val hasTable = records.any { it.kind === MarkdownSpanKind.TableBlock || it.kind is MarkdownSpanKind.TableRow }
        return RenderedBlockPlan(
            text = rendered.toString(),
            spans = records,
            hasTable = hasTable,
        )
    }

    private fun extractSpanRecords(rendered: CharSequence): List<MarkdownSpanRecord> {
        val spanned = rendered as? Spanned ?: return emptyList()
        val markers = spanned.getSpans(0, spanned.length, BlueprintSpanMarker::class.java)
        if (markers.isEmpty()) return emptyList()
        val records = ArrayList<MarkdownSpanRecord>(markers.size)
        for (marker in markers) {
            val start = spanned.getSpanStart(marker)
            val end = spanned.getSpanEnd(marker)
            if (start < 0 || end <= start) continue
            records.add(
                MarkdownSpanRecord(
                    kind = marker.kind,
                    start = start,
                    end = end,
                    flags = spanned.getSpanFlags(marker),
                ),
            )
        }
        return records
    }

    private fun blueprintParser(context: Context, allowAttachments: Boolean, forPrewarm: Boolean): Markwon {
        return if (forPrewarm) {
            if (allowAttachments) {
                prewarmWithAttachments ?: synchronized(this) {
                    prewarmWithAttachments ?: createBlueprintMarkwon(context, allowAttachments = true)
                        .also { prewarmWithAttachments = it }
                }
            } else {
                prewarmNoAttachments ?: synchronized(this) {
                    prewarmNoAttachments ?: createBlueprintMarkwon(context, allowAttachments = false)
                        .also { prewarmNoAttachments = it }
                }
            }
        } else {
            if (allowAttachments) {
                blueprintWithAttachments ?: synchronized(this) {
                    blueprintWithAttachments ?: createBlueprintMarkwon(context, allowAttachments = true)
                        .also { blueprintWithAttachments = it }
                }
            } else {
                blueprintNoAttachments ?: synchronized(this) {
                    blueprintNoAttachments ?: createBlueprintMarkwon(context, allowAttachments = false)
                        .also { blueprintNoAttachments = it }
                }
            }
        }
    }

    private fun tableThemeFor(context: Context): TableTheme {
        val density = context.resources.displayMetrics.density
        val existing = cachedTableTheme
        if (existing != null && cachedTableThemeDensity == density) return existing
        return synchronized(this) {
            val current = cachedTableTheme
            if (current != null && cachedTableThemeDensity == density) return@synchronized current
            TableTheme.emptyBuilder()
                .tableCellPadding((8 * density).toInt())
                .tableHeaderRowBackgroundColor(KiteColors.Hover.toArgb())
                .tableEvenRowBackgroundColor(KiteColors.Surface.toArgb())
                .tableOddRowBackgroundColor(KiteColors.Raised.toArgb())
                .build()
                .also {
                    cachedTableTheme = it
                    cachedTableThemeDensity = density
                }
        }
    }

    private fun createBlueprintMarkwon(context: Context, allowAttachments: Boolean): Markwon = Markwon.builder(context)
        .usePlugin(StrikethroughPlugin.create())
        .usePlugin(TaskListPlugin.create(KiteColors.Link.toArgb(), KiteColors.Muted.toArgb(), KiteColors.OnAccent.toArgb()))
        .usePlugin(object : AbstractMarkwonPlugin() {
            override fun configureParser(builder: Parser.Builder) {
                builder.extensions(listOf(TablesExtension.create()))
            }

            override fun configureVisitor(builder: MarkwonVisitor.Builder) {
                builder.on(HtmlBlock::class.java) { visitor, html ->
                    val literal = html.literal?.trimEnd('\n')
                    if (!literal.isNullOrEmpty()) {
                        visitor.blockStart(html)
                        visitor.builder().append(literal)
                        visitor.blockEnd(html)
                    }
                }
                builder.on(HtmlInline::class.java) { visitor, html ->
                    val literal = html.literal
                    if (!literal.isNullOrEmpty()) {
                        visitor.builder().append(literal)
                    }
                }
                builder.on(TableBlock::class.java) { visitor, table ->
                    visitor.blockStart(table)
                    val start = visitor.length()
                    for (section in table.children()) {
                        for ((index, row) in section.children().withIndex()) {
                            val cells = row.children().filterIsInstance<TableCell>().map { cell ->
                                val offset = visitor.length()
                                visitor.visitChildren(cell)
                                val alignment = when (cell.alignment) {
                                    TableCell.Alignment.CENTER -> TableRowSpan.ALIGN_CENTER
                                    TableCell.Alignment.RIGHT -> TableRowSpan.ALIGN_RIGHT
                                    else -> TableRowSpan.ALIGN_LEFT
                                }
                                val removed = visitor.builder().removeFromEnd(offset)
                                ImmutableTableCell(
                                    alignment = alignment,
                                    text = removed.toString(),
                                    spans = extractSpanRecords(removed),
                                )
                            }.toList()
                            if (cells.isEmpty()) continue
                            visitor.ensureNewLine()
                            val marker = BlueprintSpanMarker(
                                MarkdownSpanKind.TableRow(
                                    header = section is TableHead,
                                    odd = index % 2 == 1,
                                    cells = cells,
                                ),
                            )
                            visitor.builder().append("\u00a0", marker)
                        }
                    }
                    visitor.setSpans(start, BlueprintSpanMarker(MarkdownSpanKind.TableBlock))
                    visitor.blockEnd(table)
                }
            }

            override fun configureSpansFactory(builder: MarkwonSpansFactory.Builder) {
                builder.setFactory(StrongEmphasis::class.java) { _, _ -> BlueprintSpanMarker(MarkdownSpanKind.Strong) }
                builder.setFactory(org.commonmark.node.Emphasis::class.java) { _, _ -> BlueprintSpanMarker(MarkdownSpanKind.Emphasis) }
                builder.setFactory(Strikethrough::class.java) { _, _ -> BlueprintSpanMarker(MarkdownSpanKind.Strikethrough) }
                builder.setFactory(Code::class.java) { _, _ -> BlueprintSpanMarker(MarkdownSpanKind.InlineCode) }
                builder.setFactory(FencedCodeBlock::class.java) { _, _ -> BlueprintSpanMarker(MarkdownSpanKind.CodeBlock) }
                builder.setFactory(IndentedCodeBlock::class.java) { _, _ -> BlueprintSpanMarker(MarkdownSpanKind.CodeBlock) }
                builder.setFactory(BlockQuote::class.java) { _, _ -> BlueprintSpanMarker(MarkdownSpanKind.BlockQuote) }
                builder.setFactory(ThematicBreak::class.java) { _, _ -> BlueprintSpanMarker(MarkdownSpanKind.ThematicBreak) }
                builder.setFactory(Heading::class.java) { _, props ->
                    BlueprintSpanMarker(MarkdownSpanKind.Heading(CoreProps.HEADING_LEVEL.require(props)))
                }
                builder.setFactory(ListItem::class.java) { _, props ->
                    if (CoreProps.LIST_ITEM_TYPE.require(props) == CoreProps.ListItemType.BULLET) {
                        BlueprintSpanMarker(
                            MarkdownSpanKind.BulletListItem(CoreProps.BULLET_LIST_ITEM_LEVEL.require(props)),
                        )
                    } else {
                        BlueprintSpanMarker(
                            MarkdownSpanKind.OrderedListItem("${CoreProps.ORDERED_LIST_ITEM_NUMBER.require(props)}.\u00a0"),
                        )
                    }
                }
                builder.setFactory(TaskListItem::class.java) { _, props ->
                    BlueprintSpanMarker(MarkdownSpanKind.TaskList(TaskListProps.DONE.require(props)))
                }
                builder.setFactory(Link::class.java) { _, props ->
                    val link = CoreProps.LINK_DESTINATION.require(props)
                    val fileIndex = if (allowAttachments) {
                        link.takeIf { it.startsWith("kite-attachment:") }
                            ?.removePrefix("kite-attachment:")
                            ?.toIntOrNull()
                            ?.takeIf { it >= 0 }
                    } else {
                        null
                    }
                    when {
                        fileIndex != null -> BlueprintSpanMarker(MarkdownSpanKind.AttachmentLink(fileIndex))
                        isExternalLink(link) -> BlueprintSpanMarker(MarkdownSpanKind.ExternalLink(link))
                        else -> null
                    }
                }
            }
        })
        .build()

    private fun Node.children() = generateSequence(firstChild) { it.next }

    private fun create(context: Context): Markwon = Markwon.builder(context)
        .usePlugin(StrikethroughPlugin.create())
        .usePlugin(TaskListPlugin.create(KiteColors.Link.toArgb(), KiteColors.Muted.toArgb(), KiteColors.OnAccent.toArgb()))
        .usePlugin(MarkdownTablePlugin(context))
        .usePlugin(MovementMethodPlugin.create(TableAwareMovementMethod.create()))
        .usePlugin(object : AbstractMarkwonPlugin() {
            override fun configureVisitor(builder: MarkwonVisitor.Builder) {
                builder.on(HtmlBlock::class.java) { visitor, html ->
                    val literal = html.literal?.trimEnd('\n')
                    if (!literal.isNullOrEmpty()) {
                        visitor.blockStart(html)
                        visitor.builder().append(literal)
                        visitor.blockEnd(html)
                    }
                }
                builder.on(HtmlInline::class.java) { visitor, html ->
                    val literal = html.literal
                    if (!literal.isNullOrEmpty()) {
                        visitor.builder().append(literal)
                    }
                }
            }

            override fun configureSpansFactory(builder: MarkwonSpansFactory.Builder) {
                builder.setFactory(Code::class.java) { configuration, _ -> CompactCodeSpan(configuration.theme()) }
                builder.setFactory(Link::class.java) { configuration, props ->
                    val link = CoreProps.LINK_DESTINATION.require(props)
                    val fileIndex = link.takeIf { it.startsWith("kite-attachment:") }
                        ?.removePrefix("kite-attachment:")
                        ?.toIntOrNull()
                        ?.takeIf { it >= 0 }
                    when {
                        fileIndex != null -> InlineAttachmentSpan(fileIndex)
                        isExternalLink(link) -> LinkSpan(configuration.theme(), link, configuration.linkResolver())
                        else -> null
                    }
                }
            }

            override fun configureTheme(builder: MarkwonTheme.Builder) {
                builder.linkColor(KiteColors.Link.toArgb())
                    .isLinkUnderlined(true)
                    .codeTypeface(Typeface.MONOSPACE)
                    .codeTextColor(KiteColors.Code.toArgb())
                    .codeBackgroundColor(KiteColors.CodeSurface.toArgb())
                    .codeBlockTextColor(KiteColors.Text.toArgb())
                    .codeBlockBackgroundColor(KiteColors.ToolSurface.toArgb())
                    .headingBreakHeight(0)
                    .headingTextSizeMultipliers(floatArrayOf(1.5f, 1.3f, 1.15f, 1.05f, 1f, 1f))
            }

            override fun configureConfiguration(builder: MarkwonConfiguration.Builder) {
                builder.linkResolver { view, link ->
                    if (isExternalLink(link)) {
                        try {
                            view.context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(link)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        } catch (_: ActivityNotFoundException) {
                            /* No compatible app installed. */
                        }
                    }
                }
            }
        })
        .build()
}
