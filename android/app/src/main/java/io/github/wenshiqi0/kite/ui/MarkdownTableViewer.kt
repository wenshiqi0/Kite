package io.github.wenshiqi0.kite.ui

import android.graphics.Typeface
import android.text.Spanned
import android.text.SpannedString
import android.text.TextPaint
import android.util.TypedValue
import android.view.Gravity
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import io.noties.markwon.ext.tables.TableRowSpan
import io.noties.markwon.ext.tables.TableSpan

internal fun hasMarkdownTable(body: Spanned) =
    body.getSpans(0, body.length, TableSpan::class.java).isNotEmpty()

private sealed interface Part {
    class Prose(val body: Spanned) : Part
    class Table(val rows: List<MarkdownTableRow>, val columns: Int) : Part
}

// Reuse Markwon's actual cells and spans, including alignment, escaped pipes,
// inline code and attachment actions. Avoid measuring every large row in chat.
private fun tableParts(body: Spanned, availableEm: Float): List<Part> = buildList {
    var cursor = 0
    fun prose(until: Int) {
        var end = until
        while (cursor < end && body[cursor] == '\n') cursor++
        while (end > cursor && body[end - 1] == '\n') end--
        if (cursor < end) add(Part.Prose(SpannedString(body.subSequence(cursor, end))))
    }
    for (block in body.getSpans(0, body.length, TableSpan::class.java).sortedBy(body::getSpanStart)) {
        val start = body.getSpanStart(block)
        val end = body.getSpanEnd(block)
        val rows = body.getSpans(start, end, MarkdownTableRow::class.java).sortedBy(body::getSpanStart)
        val columns = rows.maxOfOrNull { it.cells.size } ?: continue
        val large = columns >= 4 || rows.size > 11 || availableEm < columns * 4.5f ||
            rows.any { row -> row.cells.any { it.text().length > 64 } }
        if (!large) continue
        prose(start)
        add(Part.Table(rows, columns))
        cursor = end
    }
    if (cursor == 0) add(Part.Prose(body)) else prose(body.length)
}

@Composable
internal fun MarkdownWithTables(
    body: Spanned,
    modifier: Modifier,
    color: Color,
    size: Float,
    attachments: List<AttachmentInfo>,
    onInspect: () -> Unit,
    onAttachmentClick: (AttachmentInfo) -> Unit,
) {
    val revealCoordinator = LocalStreamingRevealCoordinator.current
    val committedDraw = LocalStreamingCommittedDraw.current
    val blockIndex = LocalStreamingBlockIndex.current
    val visibleCursor = LocalStreamingVisibleCursor.current
    BoxWithConstraints(modifier) {
        val availableEm = constraints.maxWidth / with(LocalDensity.current) { size.sp.toPx() }
        val parts = remember(body, availableEm) { tableParts(body, availableEm) }
        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            for (part in parts) {
                when (part) {
                    is Part.Prose -> MarkdownBody("", part.body, Modifier, color, size, false, attachments, onInspect, onAttachmentClick)
                    is Part.Table -> {
                        var open by rememberSaveable { mutableStateOf(false) }
                        // Flush message-wide while expanded table modal is open; register unconditional
                        // onDispose inside the `open == true` branch so dismissal never reads mutated
                        // `open == false` and leaks the modal counter (§5.7 Item 6).
                        DisposableEffect(open, revealCoordinator) {
                            if (open && revealCoordinator != null) {
                                revealCoordinator.setModalInspectActive(true)
                                onDispose { revealCoordinator.setModalInspectActive(false) }
                            } else {
                                onDispose {}
                            }
                        }
                        val drawnTableBodyRef = remember { arrayOfNulls<Spanned>(1) }
                        SideEffect {
                            if (drawnTableBodyRef[0] === body) {
                                committedDraw?.invoke(blockIndex, visibleCursor)
                            }
                        }
                        TablePreview(
                            table = part,
                            modifier = Modifier.drawWithContent {
                                drawContent()
                                drawnTableBodyRef[0] = body
                                committedDraw?.invoke(blockIndex, visibleCursor)
                            },
                        ) { onInspect(); open = true }
                        if (open) TableViewer(part, attachments, onAttachmentClick) { open = false }
                    }
                }
            }
        }
    }
}

@Composable
private fun TablePreview(table: Part.Table, modifier: Modifier = Modifier, onOpen: () -> Unit) {
    Surface(
        onClick = onOpen,
        shape = RoundedCornerShape(12.dp),
        color = KiteColors.Raised,
        border = BorderStroke(1.dp, KiteColors.Line),
        modifier = modifier.fillMaxWidth(),
    ) {
        Column {
            Row(
                Modifier.fillMaxWidth().padding(12.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                ProductIcon(Mark.Expand, KiteColors.Accent, Modifier.size(16.dp))
                Text(stringResource(R.string.table_expand), Modifier.weight(1f), color = KiteColors.Accent, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                Text(stringResource(R.string.table_size, table.rows.size - 1, table.columns), color = KiteColors.Muted, fontSize = 11.sp)
            }
            table.rows.take(3).forEachIndexed { index, row ->
                HorizontalDivider(thickness = .5.dp, color = KiteColors.Line)
                Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    repeat(minOf(3, table.columns)) { col ->
                        Text(
                            row.cells.getOrNull(col)?.text()?.toString().orEmpty(),
                            Modifier.weight(1f), fontSize = 12.sp,
                            color = if (index == 0) KiteColors.Text else KiteColors.Muted,
                            fontWeight = if (index == 0) FontWeight.SemiBold else FontWeight.Normal,
                            maxLines = 1, overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun TableViewer(
    table: Part.Table,
    attachments: List<AttachmentInfo>,
    onAttachmentClick: (AttachmentInfo) -> Unit,
    dismiss: () -> Unit,
) {
    Dialog(onDismissRequest = dismiss, properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        Surface(Modifier.fillMaxSize(), color = KiteColors.Surface) {
            BoxWithConstraints(Modifier.fillMaxSize().safeDrawingPadding()) {
                val density = LocalDensity.current
                val headerHeight = maxHeight * .32f
                val widths = remember(table, maxWidth, density) {
                    val paint = TextPaint().apply { textSize = with(density) { 15.sp.toPx() } }
                    // Sample a bounded number of rows. A long value wraps within
                    // its column rather than pushing the remaining columns away.
                    val sample = table.rows.take(40)
                    val natural = List(table.columns) { column ->
                        val widest = sample.maxOf { row ->
                            val text = row.cells.getOrNull(column)?.text() ?: ""
                            paint.measureText(text, 0, minOf(64, text.length))
                        }
                        (with(density) { widest.toDp() } + 32.dp).coerceIn(96.dp, 280.dp)
                    }
                    val extra = (maxWidth - natural.fold(0.dp, Dp::plus)).coerceAtLeast(0.dp) / table.columns
                    natural.map { it + extra }
                }
                val scroll = rememberScrollState()
                // Keep the row label visible if a useful amount of space remains.
                val pinFirst = widths.first() <= maxWidth * .38f && widths.fold(0.dp, Dp::plus) > maxWidth
                Column(Modifier.fillMaxSize()) {
                    val close = stringResource(R.string.dismiss)
                    Row(Modifier.fillMaxWidth().padding(end = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                        IconButton(onClick = dismiss, modifier = Modifier.semantics { contentDescription = close }) {
                            ProductIcon(Mark.Close)
                        }
                        Text(stringResource(R.string.table_size, table.rows.size - 1, table.columns), fontWeight = FontWeight.Medium)
                        Spacer(Modifier.weight(1f))
                        if (scroll.maxValue > 0) Text(stringResource(R.string.table_scroll_hint), color = KiteColors.Muted, fontSize = 11.sp)
                    }
                    // Rows share the same column widths and horizontal position.
                    Box(Modifier.heightIn(max = headerHeight).verticalScroll(rememberScrollState())) {
                        TableRow(table.rows.first(), widths, 0, scroll, pinFirst, attachments, onAttachmentClick)
                    }
                    LazyColumn(Modifier.weight(1f)) {
                        items(table.rows.size - 1) { index ->
                            TableRow(table.rows[index + 1], widths, index + 1, scroll, pinFirst, attachments, onAttachmentClick)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun TableRow(
    row: MarkdownTableRow,
    widths: List<Dp>,
    index: Int,
    scroll: ScrollState,
    pinFirst: Boolean,
    attachments: List<AttachmentInfo>,
    onAttachmentClick: (AttachmentInfo) -> Unit,
) {
    val header = index == 0
    val background = when {
        header -> KiteColors.Hover
        index % 2 == 0 -> KiteColors.Raised
        else -> KiteColors.Surface
    }
    @Composable fun cellAt(column: Int) {
        val width = widths[column]
        val cell = row.cells.getOrNull(column)
        if (cell == null) Spacer(Modifier.width(width)) else {
            val parsed = remember(cell) { SpannedString.valueOf(cell.text()) }
            AndroidView(
                modifier = Modifier.width(width).padding(horizontal = 12.dp, vertical = 10.dp),
                factory = { context ->
                    MarkdownTextView(context).apply {
                        setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                        if (header) setTypeface(typeface, Typeface.BOLD)
                    }
                },
                onReset = { it.resetForReuse() },
                update = {
                    it.gravity = when (cell.alignment()) {
                        TableRowSpan.ALIGN_CENTER -> Gravity.CENTER_HORIZONTAL
                        TableRowSpan.ALIGN_RIGHT -> Gravity.END
                        else -> Gravity.START
                    }
                    it.bindParsed(parsed, attachments, onAttachmentClick)
                },
            )
        }
    }
    Row(Modifier.fillMaxWidth().background(background).drawBehind {
        if (pinFirst) {
            val x = widths.first().toPx()
            drawLine(KiteColors.Line, Offset(x, 0f), Offset(x, size.height))
        }
    }) {
        if (pinFirst) cellAt(0)
        Row(Modifier.weight(1f).horizontalScroll(scroll)) {
            for (column in (if (pinFirst) 1 else 0) until widths.size) cellAt(column)
        }
    }
}
