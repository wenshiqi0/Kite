package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.ui.theme.KiteColors

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.graphics.Typeface
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.text.Spanned
import android.text.Spannable
import android.text.Selection
import android.text.TextPaint
import android.text.style.MetricAffectingSpan
import android.net.Uri
import android.util.TypedValue
import android.widget.TextView
import android.text.style.StrikethroughSpan
import android.text.style.URLSpan
import android.text.style.ClickableSpan
import android.view.View
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.sp
import androidx.compose.ui.unit.em
import androidx.compose.ui.viewinterop.AndroidView
import io.noties.markwon.AbstractMarkwonPlugin
import io.noties.markwon.Markwon
import io.noties.markwon.MarkwonConfiguration
import io.noties.markwon.MarkwonSpansFactory
import io.noties.markwon.core.CoreProps
import io.noties.markwon.core.MarkwonTheme
import io.noties.markwon.core.spans.LinkSpan
import io.noties.markwon.core.spans.StrongEmphasisSpan
import io.noties.markwon.core.spans.EmphasisSpan
import io.noties.markwon.core.spans.CodeSpan
import io.noties.markwon.ext.strikethrough.StrikethroughPlugin
import io.noties.markwon.ext.tables.TableAwareMovementMethod
import io.noties.markwon.ext.tasklist.TaskListPlugin
import io.noties.markwon.movement.MovementMethodPlugin
import io.github.wenshiqi0.kite.core.AttachmentInfo
import java.util.Locale
import org.commonmark.node.Code
import org.commonmark.node.Link
import org.commonmark.node.Paragraph

/** Presentation only: original Markdown remains in the shared message history. */
@Composable
fun MarkdownMessage(text: String, modifier: Modifier = Modifier, color: Color = LocalContentColor.current, size: Float = 16f, streaming: Boolean = false, attachments: List<AttachmentInfo> = emptyList(), onInspect: () -> Unit = {}, onAttachmentClick: (AttachmentInfo) -> Unit = {}) {
    val context = LocalContext.current
    // Split only parsed GFM tables. Literal pipes, code fences and links stay in
    // the normal Markwon rendering and never become separate chat messages.
    val rendered = if ('|' in text && '\n' in text) {
        remember(context, text, streaming) { displayMarkdown(MarkdownRenderer.get(context), text, streaming) }
    } else null
    val parsed = remember(context, rendered) { rendered?.let { MarkdownRenderer.get(context).toMarkdown(it) } }
    if (parsed != null && hasMarkdownTable(parsed)) {
        MarkdownWithTables(parsed, modifier, color, size, attachments, onInspect, onAttachmentClick)
    } else {
        MarkdownBody(text, parsed, modifier, color, size, streaming, attachments, onInspect, onAttachmentClick)
    }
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
    AndroidView(
        factory = { MarkdownTextView(it) },
        onReset = { it.resetForReuse() },
        update = {
            if (it.currentTextColor != color.toArgb()) it.setTextColor(color.toArgb())
            it.setTextSize(TypedValue.COMPLEX_UNIT_SP, size)
            it.onInspect = onInspect
            if (parsed != null) it.bindParsed(parsed, attachments, onAttachmentClick)
            else it.bind(text, streaming, attachments, onAttachmentClick)
        },
        modifier = modifier,
    )
}

private fun displayMarkdown(markdown: Markwon, value: String, streaming: Boolean): String {
    val display = normalizeCjkStrong(value)
    val tail = display.substringAfterLast("\n\n")
    // Stabilize a leading strong span during delivery without altering code blocks.
    val partialStrong = streaming && tail.startsWith("**") && tail.length > 2 &&
        !tail[2].isWhitespace() && tail.indexOf("**", 2) < 0 && markdown.parse(display).lastChild is Paragraph
    return if (partialStrong) display + "**" else display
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
    private var source: String? = null
    private var renderedSource: String? = null
    private var boundSpans: Spanned? = null
    private var streaming = false
    private var attachments = emptyList<AttachmentInfo>()
    private var onAttachmentClick: (AttachmentInfo) -> Unit = {}
    internal var onInspect: (() -> Unit)? = null
    init {
        setPadding(0, 0, 0, 0)
        includeFontPadding = false
        setLineSpacing(0f, 1.3f)
        setTextIsSelectable(true)
        setTextColor(KiteColors.Text.toArgb())
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
    }
    override fun onSelectionChanged(selStart: Int, selEnd: Int) {
        super.onSelectionChanged(selStart, selEnd)
        if (selStart >= 0 && selEnd > selStart) onInspect?.invoke()
    }
    /** Keep the measured view reusable without carrying selection or actions to another row. */
    internal fun resetForReuse() {
        onInspect = null
        clearFocus()
        (text as? Spannable)?.let { Selection.removeSelection(it) }
        scrollTo(0, 0)
        attachments = emptyList()
        onAttachmentClick = {}
    }
    fun bind(value: String, inProgress: Boolean = false, files: List<AttachmentInfo> = emptyList(), onFileClick: (AttachmentInfo) -> Unit = {}) {
        attachments = files
        onAttachmentClick = onFileClick
        if (source == value && streaming == inProgress) return
        source = value
        streaming = inProgress
        val rendered = displayMarkdown(markdown, value, inProgress)
        // The response phase can change while the visible Markdown stays identical.
        // Retain the selectable text and its layout across those updates.
        if (renderedSource == rendered) return
        boundSpans = null
        applyMarkdown(markdown.toMarkdown(rendered))
        renderedSource = rendered
    }

    internal fun bindParsed(parsed: Spanned, files: List<AttachmentInfo>, onFileClick: (AttachmentInfo) -> Unit) {
        attachments = files
        onAttachmentClick = onFileClick
        if (boundSpans === parsed) return
        source = null
        renderedSource = null
        boundSpans = parsed
        applyMarkdown(parsed)
    }

    private fun applyMarkdown(parsed: Spanned) {
        tableRows = parsed.getSpans(0, parsed.length, MarkdownTableRow::class.java)
        // setText can immediately lay out the new spans. Use the previous constraint,
        // since the last message in this recycled view may have been a single word.
        if (tableRows.isNotEmpty() && widthLimit > 0) measureTables()
        markdown.setParsedMarkdown(this, parsed)
        (text as? Spanned)?.let { body ->
            body.getSpans(0, body.length, CompactCodeSpan::class.java).forEach { it.drawCompactBackground = true }
        }
    }

    private fun measureTables() {
        val available = widthLimit - compoundPaddingLeft - compoundPaddingRight
        for (row in tableRows) row.measure(available, paint)
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        widthLimit = if (MeasureSpec.getMode(widthMeasureSpec) == MeasureSpec.UNSPECIFIED) {
            resources.displayMetrics.widthPixels
        } else MeasureSpec.getSize(widthMeasureSpec)
        if (tableRows.isEmpty()) {
            super.onMeasure(widthMeasureSpec, heightMeasureSpec)
            return
        }
        // A table needs the bubble's width even if its only other content is a short title.
        measureTables()
        super.onMeasure(MeasureSpec.makeMeasureSpec(widthLimit, MeasureSpec.EXACTLY), heightMeasureSpec)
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
                // An end offset at a soft wrap also selects a zero-width contour on
                // the next line. Intersect before taking bounds so that contour
                // cannot extend this line's background across the list prefix.
                val band = Path().apply {
                    addRect(maxOf(0f, lines.getLineLeft(line)), top, minOf(lines.width.toFloat(), lines.getLineRight(line)), bottom, Path.Direction.CW)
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
        val background = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = KiteColors.CodeSurface.toArgb() }
        val saved = canvas.save()
        canvas.translate(totalPaddingLeft.toFloat(), totalPaddingTop.toFloat())
        val radius = 3 * resources.displayMetrics.density
        inlineCodeBackgrounds().forEach { canvas.drawRoundRect(it, radius, radius, background) }
        canvas.restoreToCount(saved)
        super.onDraw(canvas)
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

private class CompactCodeSpan(theme: MarkwonTheme) : CodeSpan(theme) {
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

object MarkdownRenderer {
    @Volatile private var instance: Markwon? = null
    fun get(context: Context): Markwon = instance ?: synchronized(this) {
        instance ?: create(context.applicationContext).also { instance = it }
    }

    fun isExternalLink(link: String): Boolean = when (Uri.parse(link).scheme?.lowercase(Locale.ROOT)) {
        "http", "https" -> !Uri.parse(link).host.isNullOrBlank()
        "mailto" -> !Uri.parse(link).schemeSpecificPart.isNullOrBlank()
        else -> false
    }

    private fun create(context: Context): Markwon = Markwon.builder(context)
        .usePlugin(StrikethroughPlugin.create())
        .usePlugin(TaskListPlugin.create(KiteColors.Link.toArgb(), KiteColors.Muted.toArgb(), KiteColors.OnAccent.toArgb()))
        .usePlugin(MarkdownTablePlugin(context))
        .usePlugin(MovementMethodPlugin.create(TableAwareMovementMethod.create()))
        .usePlugin(object : AbstractMarkwonPlugin() {
            override fun configureSpansFactory(builder: MarkwonSpansFactory.Builder) {
                builder.setFactory(Code::class.java) { configuration, _ -> CompactCodeSpan(configuration.theme()) }
                builder.setFactory(Link::class.java) { configuration, props ->
                    val link = CoreProps.LINK_DESTINATION.require(props)
                    val fileIndex = link.takeIf { it.startsWith("kite-attachment:") }?.removePrefix("kite-attachment:")?.toIntOrNull()?.takeIf { it >= 0 }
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
                    if (isExternalLink(link)) try {
                        view.context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(link)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    } catch (_: ActivityNotFoundException) { /* No compatible app installed. */ }
                }
            }
        })
        .build()
}
