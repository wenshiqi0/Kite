package io.github.wenshiqi0.kite.ui

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.text.Layout
import android.text.StaticLayout
import android.text.TextPaint
import androidx.compose.ui.graphics.toArgb
import androidx.core.graphics.withTranslation
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import io.noties.markwon.AbstractMarkwonPlugin
import io.noties.markwon.MarkwonVisitor
import io.noties.markwon.ext.tables.TableRowSpan
import io.noties.markwon.ext.tables.TableSpan
import io.noties.markwon.ext.tables.TableTheme
import org.commonmark.ext.gfm.tables.TableBlock
import org.commonmark.ext.gfm.tables.TableCell
import org.commonmark.ext.gfm.tables.TableHead
import org.commonmark.ext.gfm.tables.TablesExtension
import org.commonmark.node.Node
import org.commonmark.parser.Parser

/** Keep GFM parsing and Markwon inline spans, without the draw-time table resize callback. */
internal class MarkdownTablePlugin(context: Context) : AbstractMarkwonPlugin() {
    private val theme = TableTheme.emptyBuilder()
        .tableCellPadding((8 * context.resources.displayMetrics.density).toInt())
        .tableHeaderRowBackgroundColor(KiteColors.Hover.toArgb())
        .tableEvenRowBackgroundColor(KiteColors.Surface.toArgb())
        .tableOddRowBackgroundColor(KiteColors.Raised.toArgb())
        .build()

    override fun configureParser(builder: Parser.Builder) {
        builder.extensions(listOf(TablesExtension.create()))
    }

    override fun configureVisitor(builder: MarkwonVisitor.Builder) {
        builder.on(TableBlock::class.java) { visitor, table ->
            visitor.blockStart(table)
            val start = visitor.length()
            for (section in table.children()) {
                for ((index, row) in section.children().withIndex()) {
                    val cells = row.children().filterIsInstance<TableCell>().map { visitor.renderCell(it) }.toList()
                    if (cells.isEmpty()) continue
                    visitor.ensureNewLine()
                    val span = MarkdownTableRow(theme, cells, section is TableHead, index % 2 == 1)
                    visitor.builder().append("\u00a0", span)
                }
            }
            visitor.setSpans(start, TableSpan())
            visitor.blockEnd(table)
        }
    }

    private fun Node.children() = generateSequence(firstChild) { it.next }

    private fun MarkwonVisitor.renderCell(cell: TableCell): TableRowSpan.Cell {
        val offset = length()
        visitChildren(cell)
        val alignment = when (cell.alignment) {
            TableCell.Alignment.CENTER -> TableRowSpan.ALIGN_CENTER
            TableCell.Alignment.RIGHT -> TableRowSpan.ALIGN_RIGHT
            else -> TableRowSpan.ALIGN_LEFT
        }
        return TableRowSpan.Cell(alignment, builder().removeFromEnd(offset))
    }
}

/**
 * Markwon's default row learns its size in draw(), then posts a TextView.setText().
 * A lazy list can detach it before then, or never draw a zero-width table at all.
 * Measure all rows up front and expose the same layouts to TableAwareMovementMethod.
 */
internal class MarkdownTableRow(
    theme: TableTheme,
    private val cells: List<Cell>,
    private val header: Boolean,
    odd: Boolean,
) : TableRowSpan(theme, cells, header, odd) {
    private val padding = theme.tableCellPadding()
    private val background = Paint().also {
        when {
            header -> theme.applyTableHeaderRowStyle(it)
            odd -> theme.applyTableOddRowStyle(it)
            else -> theme.applyTableEvenRowStyle(it)
        }
    }
    private val cellPaint = TextPaint()
    private var layouts = emptyList<Layout>()
    private var width = 0
    private var height = 0

    fun measure(available: Int, paint: TextPaint) {
        if (available <= 0) return
        if (width == available && cellPaint.textSize == paint.textSize && cellPaint.typeface == paint.typeface) return
        width = available
        cellPaint.set(paint)
        cellPaint.isFakeBoldText = header
        val column = cellWidth()
        // Keep room for text even when many columns share a narrow viewport.
        val inset = intArrayOf(minOf(padding, column / 4))
        layouts = cells.map { cell ->
            val text = cell.text()
            val alignment = when (cell.alignment()) {
                ALIGN_CENTER -> Layout.Alignment.ALIGN_CENTER
                ALIGN_RIGHT -> Layout.Alignment.ALIGN_OPPOSITE
                else -> Layout.Alignment.ALIGN_NORMAL
            }
            StaticLayout.Builder.obtain(text, 0, text.length, cellPaint, column)
                .setIndents(inset, inset)
                .setAlignment(alignment)
                .setIncludePad(false)
                .build()
        }
        height = layouts.maxOf { it.height } + 2 * padding
    }

    override fun getSize(paint: Paint, text: CharSequence, start: Int, end: Int, fm: Paint.FontMetricsInt?): Int {
        if (fm != null && height > 0) {
            fm.ascent = -height
            fm.top = fm.ascent
            fm.descent = 0
            fm.bottom = 0
        }
        return width
    }

    override fun draw(canvas: Canvas, text: CharSequence, start: Int, end: Int, x: Float, top: Int, y: Int, bottom: Int, paint: Paint) {
        canvas.drawRect(x, top.toFloat(), x + width, bottom.toFloat(), background)
        cellPaint.color = paint.color
        val rowTop = top + padding + (bottom - top - height) / 2f
        layouts.forEachIndexed { index, layout ->
            canvas.withTranslation(x + index * cellWidth(), rowTop) { layout.draw(this) }
        }
    }

    override fun cellWidth() = (width / cells.size).coerceAtLeast(1)

    override fun findLayoutForHorizontalOffset(x: Int): Layout? =
        if (x in 0 until width) layouts.getOrNull(x / cellWidth()) else null
}
