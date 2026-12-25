package io.github.wenshiqi0.kite

import android.graphics.Bitmap
import android.graphics.Canvas
import android.content.Intent
import android.graphics.Paint
import android.text.Spanned
import android.text.style.URLSpan
import android.view.View
import android.widget.FrameLayout
import android.widget.ScrollView
import androidx.test.platform.app.InstrumentationRegistry
import io.github.wenshiqi0.kite.media.DesktopViewport
import io.github.wenshiqi0.kite.media.VideoSurface
import io.github.wenshiqi0.kite.media.RemoteInputConnection
import io.github.wenshiqi0.kite.media.RemoteTextBuffer
import android.view.MotionEvent
import android.view.inputmethod.EditorInfo
import android.os.SystemClock
import androidx.compose.ui.graphics.toArgb
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import io.github.wenshiqi0.kite.ui.MarkdownRenderer
import io.github.wenshiqi0.kite.ui.MarkdownTextView
import io.github.wenshiqi0.kite.ui.CompactCodeSpan
import io.github.wenshiqi0.kite.ui.MarkdownTableRow
import io.github.wenshiqi0.kite.ui.markdownLabel
import io.github.wenshiqi0.kite.ui.InlineAttachmentSpan
import io.github.wenshiqi0.kite.ui.inlineFileMarkdown
import io.github.wenshiqi0.kite.ui.prewarmMarkdown
import io.github.wenshiqi0.kite.core.AttachmentInfo
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import kotlinx.coroutines.runBlocking
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.font.FontFamily
import java.io.File
import org.junit.Assert.*
import org.junit.Test
import io.noties.markwon.core.spans.StrongEmphasisSpan
import io.noties.markwon.ext.tables.TableRowSpan

/** Exercises Android's real measure/layout and spans, which host JVM stubs cannot. */
class NativePresentationTest {
    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()
    private fun onMain(block: () -> Unit) {
        var failure: Throwable? = null
        instrumentation.runOnMainSync { try { block() } catch (error: Throwable) { failure = error } }
        failure?.let { throw it }
    }
    private fun exact(n: Int) = View.MeasureSpec.makeMeasureSpec(n, View.MeasureSpec.EXACTLY)
    private fun layout(view: View, width: Int, height: Int) {
        view.measure(exact(width), exact(height)); view.layout(0, 0, width, height)
    }

    @Test fun inlineFilesShareNativeLinesAndKeepListSpansAndClickTargets() = onMain {
        val plan = AttachmentInfo("plan", "plan.md", "text/markdown", 10uL, false)
        val config = AttachmentInfo("config", "skills.json", "application/json", 10uL, false)
        val files = listOf(plan, config)
        val source = inlineFileMarkdown(listOf(BlockInfo.Text("已更新 "), BlockInfo.Attachment(plan),
            BlockInfo.Text("，请确认：\n\n- **推荐**：把 "), BlockInfo.Attachment(config), BlockInfo.Text(" 切换为 `project/skills`。\n- 保留原目录。")))
        val view = MarkdownTextView(instrumentation.targetContext)
        FrameLayout(instrumentation.targetContext).addView(view, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.WRAP_CONTENT))
        val opened = mutableListOf<AttachmentInfo>()
        view.bind(source, true, files) { opened.add(it) }
        measureText(view, 900)
        val body = view.text as Spanned
        val plain = body.toString()
        val spans = body.getSpans(0, body.length, InlineAttachmentSpan::class.java).sortedBy { body.getSpanStart(it) }
        assertEquals(2, spans.size)
        assertEquals(listOf(plan.name, config.name), spans.map { plain.substring(body.getSpanStart(it), body.getSpanEnd(it)) })
        assertEquals(view.layout.getLineForOffset(0), view.layout.getLineForOffset(plain.indexOf("请确认")))
        assertEquals(view.layout.getLineForOffset(plain.indexOf("把")), view.layout.getLineForOffset(plain.indexOf(config.name)))
        assertTrue(body.getSpans(0, body.length, io.noties.markwon.core.spans.BulletListItemSpan::class.java).size == 2)
        assertFalse(plain.contains("kite-attachment:"))
        spans[1].onClick(view)
        assertEquals(listOf(config), opened)
        val retained = view.text
        val replaced = config.copy(id = "updated-config")
        view.bind(source, false, listOf(plan, replaced)) { opened.add(it) }
        assertSame("Finishing a streamed run retains native text", retained, view.text)
        spans[1].onClick(view)
        assertEquals(replaced, opened.last())
        view.bind(source)
        spans[0].onClick(view)
        assertEquals("A reference without a bound file cannot open another resource", 2, opened.size)
        for (width in listOf(420, 600, 900)) {
            measureText(view, width)
            assertTrue(view.measuredHeight > 0)
            assertEquals(plain, view.text.toString())
        }
        assertTrue(view.isTextSelectable)
    }

    @Test fun inlineFileLabelsKeepLiteralMarkdownPunctuation() = onMain {
        val file = AttachmentInfo("literal", "draft [v2](final)*_`\\.md", "text/markdown", 10uL, false)
        val view = MarkdownTextView(instrumentation.targetContext)
        view.bind(inlineFileMarkdown(listOf(BlockInfo.Text("文件 "), BlockInfo.Attachment(file), BlockInfo.Text(" 已保存。"))), files = listOf(file))
        assertEquals("文件 ${file.name} 已保存。", view.text.toString())
        val body = view.text as Spanned
        assertEquals(1, body.getSpans(0, body.length, InlineAttachmentSpan::class.java).size)
        assertTrue(body.getSpans(0, body.length, io.noties.markwon.core.spans.CodeSpan::class.java).isEmpty())
    }

    @Test fun firstSplitMeasuresVideoInTheSameLayoutPass() = onMain {
        val parent = VideoSurface(instrumentation.targetContext, { fail("Unattached view cannot create a renderer") }, {})
        val child = parent.getChildAt(0)
        layout(parent, 1080, 764)
        assertEquals(1080, child.width)
        assertEquals(608, child.height)
        assertEquals(0, parent.target.toInt())
        // Mode changes, divider movement and keyboard sizing need no second pass.
        for ((w, h) in listOf(1080 to 410, 1080 to 930, 2316 to 800, 1080 to 764)) {
            layout(parent, w, h)
            val expected = DesktopViewport().apply { resize(w.toFloat(), h.toFloat()) }
            for (zoom in listOf(1f, 2f, 4f)) {
                parent.zoom = zoom; expected.zoomAt(zoom)
                val src = expected.viewAt(1000f, 600f)
                val x = child.left + child.translationX + child.width * child.scaleX * 1000f / 1920
                val y = child.top + child.translationY + child.height * child.scaleY * 600f / 1080
                assertEquals(src.x, x, .01f); assertEquals(src.y, y, .01f)
            }
            parent.zoom = 1f
        }
        parent.zoom = 4f; parent.pip = true
        assertEquals(1080f, child.width * child.scaleX, .01f)
        assertEquals(607.5f, child.height * child.scaleY, .01f)
        parent.pip = false
        assertEquals(4320f, child.width * child.scaleX, .01f)
        parent.setSourceSize(1080, 1920)
        layout(parent, 1080, 764)
        assertEquals(764, child.height)
        assertEquals(430, child.width)
    }

    @Test fun expandedMouseDrawsAndMovesItsOwnHotspotOverTheVideoPlane() = onMain {
        val parent = VideoSurface(instrumentation.targetContext, { fail("Unattached view") }, {})
        layout(parent, 960, 540); parent.takeover = true
        val cursor = parent.getChildAt(1)
        assertEquals(View.INVISIBLE, cursor.visibility)
        parent.openVirtualMouse(200f, 150f)
        assertEquals(View.VISIBLE, cursor.visibility)
        assertEquals(400f, parent.virtualPointerSource!!.x, .001f)
        assertEquals(300f, parent.virtualPointerSource!!.y, .001f)
        parent.moveVirtualMouse(60f, 30f)
        assertEquals(520f, parent.virtualPointerSource!!.x, .001f)
        assertEquals(360f, parent.virtualPointerSource!!.y, .001f)
        val bitmap = Bitmap.createBitmap(960, 540, Bitmap.Config.ARGB_8888)
        cursor.draw(Canvas(bitmap))
        val density = cursor.resources.displayMetrics.density
        assertEquals(android.graphics.Color.WHITE, bitmap.getPixel((260 + 4 * density).toInt(), (180 + 9 * density).toInt()))
        assertEquals(0, bitmap.getPixel(200, 150))
        val ink = mutableListOf<Int>()
        for (x in 250..340) for (y in 170..290) if (android.graphics.Color.alpha(bitmap.getPixel(x, y)) > 100) ink.add(x)
        assertTrue("Arrow must stay compact at phone density", ink.max() - ink.min() <= 17 * density)
        bitmap.recycle()
        val anchored = parent.virtualPointerView
        parent.zoom = 2f
        assertEquals("Zoom must not move the widget's rendered hotspot", anchored, parent.virtualPointerView)
        assertNotEquals("Source pixels are recomputed under the fixed screen hotspot", 520f, parent.virtualPointerSource!!.x)
        assertNotNull(parent.virtualPointerSource)
        parent.pip = true; assertEquals(View.INVISIBLE, cursor.visibility)
        parent.pip = false; assertEquals(View.VISIBLE, cursor.visibility)
        parent.gesturesEnabled = false; assertEquals(View.INVISIBLE, cursor.visibility)
        parent.gesturesEnabled = true; assertEquals(View.VISIBLE, cursor.visibility)
        parent.closeVirtualMouse(); assertEquals(View.INVISIBLE, cursor.visibility)
    }

    @Test fun cjkSentenceStrongClosesBeforeAnAdjacentLatinWord() = onMain {
        val view=MarkdownTextView(instrumentation.targetContext)
        FrameLayout(instrumentation.targetContext).addView(view, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.WRAP_CONTENT))
        view.bind("**已经完成。**Kite 接下来继续。")
        measureText(view,900)
        val body=view.text as Spanned
        assertEquals("已经完成。 Kite 接下来继续。",body.toString())
        assertTrue(body.getSpans(0,body.length,io.noties.markwon.core.spans.StrongEmphasisSpan::class.java).isNotEmpty())
        view.bind("`**已经完成。**Kite`")
        val literal=view.text as Spanned
        // Markwon pads inline code with NBSP; the actual code stays literal.
        assertEquals("**已经完成。**Kite",literal.toString().trim('\u00a0'))
        assertEquals(1,literal.getSpans(0,literal.length,io.noties.markwon.core.spans.CodeSpan::class.java).size)
        assertTrue(literal.getSpans(0,literal.length,io.noties.markwon.core.spans.StrongEmphasisSpan::class.java).isEmpty())
    }

    @Test fun markdownCreatesRichSpansAndRemeasuresStreamingText() = onMain {
        val view = MarkdownTextView(instrumentation.targetContext)
        FrameLayout(instrumentation.targetContext).addView(view, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.WRAP_CONTENT))
        val short = "## 进度\n\n正在 **检查** `build`。"
        view.bind(short)
        measureText(view, 900)
        val height = view.measuredHeight
        val original = view.text
        view.bind(short)
        assertSame("Unchanged snapshots must not replace selectable text", original, view.text)
        val source = """
            # 部署结果

            已完成 **富文本回复**，支持 *重点* 和 ~~旧内容~~。

            ## 下一步

            1. 打开 `Kite`。
            2. 查看桌面与回复。

            - [x] 保留源分辨率
            - [ ] 验证手机横屏

            > 引用：操作和观看共用桌面坐标系。

            ```kotlin
            val desktop = "1920 × 1080"
            println(desktop)
            ```

            | 模式 | 输入 |
            | --- | --- |
            | 只看 | 缩放和平移 |
            | 操作 | 远端坐标映射 |

            [查看说明](https://example.com/docs)
        """.trimIndent()
        view.bind(source)
        measureText(view, 900)
        assertTrue("Streaming completion must expand the native view", view.measuredHeight > height)
        assertTrue(view.isTextSelectable)
        val text = view.text as Spanned
        assertFalse(text.toString().contains("**"))
        assertFalse(text.toString().contains("```"))
        assertFalse(text.toString().contains("https://example.com"))
        val spans = text.getSpans(0, text.length, Any::class.java).map { it.javaClass.simpleName }
        for (name in listOf("Heading", "StrongEmphasis", "Emphasis", "Code", "BlockQuote", "Table", "Link", "TaskList", "Strikethrough")) {
            assertTrue("Missing $name span: $spans", spans.any { it.contains(name) })
        }
        val file = File(instrumentation.targetContext.getExternalFilesDir(null), "markdown-validation.png")
        val bitmap = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap); canvas.drawColor(KiteColors.Background.toArgb()); view.draw(canvas)
        file.outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }; bitmap.recycle()
        measureText(view, 420)
        assertTrue(view.measuredHeight > height)
        assertEquals(420, view.width)
        view.bind("**完成**"); measureText(view, 420)
        assertTrue("Replacing a reply must shrink its old height", view.measuredHeight < height)
    }

    @Test fun inlineCodeBackgroundsStayCompactAcrossWrappedListsAndLargeFonts() = onMain {
        val view = MarkdownTextView(instrumentation.targetContext)
        val density = view.resources.displayMetrics.density
        val source = """
            是的，都已包含在远端最新 `main`。

            - `main` 最新提交：[ `fccdfa3` ](https://example.com/commit)
            - Alpha 38 源码提交：`7442493`，已完整合入 `main`
            - 长路径：`/home/example/workspace/kite/android/app/src/main/java/MarkdownMessage.kt`
            - 混排：مرحبا `main` 中文测试
        """.trimIndent()
        for (scale in listOf(1f, 1.3f, 2f)) for (width in listOf(240, 320, 400)) {
            view.setTextSize(android.util.TypedValue.COMPLEX_UNIT_SP, 16 * scale)
            view.bind(source)
            measureText(view, (width * density).toInt())
            val boxes = view.inlineCodeBackgrounds()
            assertTrue("Wrapped code must retain a background on each line", boxes.size >= 7)
            for (box in boxes) {
                assertTrue("Background is too tall: $box", box.height() <= view.paint.fontSpacing * 1.06f)
                assertTrue("Background outside text layout: $box", box.top >= 0 && box.bottom <= view.height)
            }
            for (a in boxes) for (b in boxes) {
                if (a.top < b.top && a.left < b.right && b.left < a.right) {
                    assertTrue("Adjacent line backgrounds overlap: $a / $b", a.bottom <= b.top)
                }
            }
            val spans = view.text as Spanned
            assertEquals(1, spans.getSpans(0, spans.length, URLSpan::class.java).size)
            val pathSpan = spans.getSpans(0, spans.length, io.noties.markwon.core.spans.CodeSpan::class.java).first {
                spans.subSequence(spans.getSpanStart(it), spans.getSpanEnd(it)).contains("/home/")
            }
            val start = spans.getSpanStart(pathSpan)
            val end = spans.getSpanEnd(pathSpan)
            for (line in view.layout.getLineForOffset(start)..view.layout.getLineForOffset(end - 1)) {
                val baseline = view.layout.getLineBaseline(line)
                val box = boxes.single { it.top <= baseline && it.bottom > baseline }
                val from = maxOf(start, view.layout.getLineStart(line))
                assertEquals("Wrapped highlight must not cover a bullet, label or leading margin", view.layout.getPrimaryHorizontal(from), box.left, .5f)
                assertTrue("Wrapped highlight must not fill unused trailing space", box.right <= view.layout.getLineRight(line) + .5f)
            }
            assertTrue("Long code still wraps within the text column", view.layout.lineCount > 6)
            val bitmap = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888)
            val canvas = Canvas(bitmap); canvas.drawColor(KiteColors.AssistantBubble.toArgb()); view.draw(canvas)
            val pixels = IntArray(bitmap.width * bitmap.height)
            bitmap.getPixels(pixels, 0, bitmap.width, 0, 0, bitmap.width, bitmap.height)
            assertTrue("Inline code foreground", pixels.contains(KiteColors.Code.toArgb()))
            assertTrue("Inline code background", pixels.contains(KiteColors.CodeSurface.toArgb()))
            if (scale == 1f && width == 320 || scale == 2f && width == 240) {
                File(instrumentation.targetContext.getExternalFilesDir(null), "inline-code-${width}-${scale}.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
            }
            bitmap.recycle()
        }
    }

    @Test fun onlyExplicitExternalLinkSchemesOpen() = onMain {
        for (link in listOf("https://example.com/a?q=1", "HTTP://example.com", "mailto:test@example.com")) assertTrue(link, MarkdownRenderer.isExternalLink(link))
        for (link in listOf("/home/me/file", "file:///sdcard/a", "content://a", "intent://a", "javascript:alert(1)", "https:", "#section")) assertFalse(link, MarkdownRenderer.isExternalLink(link))
        val text = MarkdownRenderer.get(instrumentation.targetContext).toMarkdown("[local](/home/me/file) [blocked](intent://launch) [web](https://example.com)")
        val links = text.getSpans(0, text.length, URLSpan::class.java)
        assertEquals(1, links.size)
        assertEquals("https://example.com", links.single().url)
        val paint = android.text.TextPaint()
        links.single().updateDrawState(paint)
        assertTrue(paint.isUnderlineText)
        assertEquals(KiteColors.Link.toArgb(), paint.color)
        assertEquals("local blocked web", text.toString())
    }

    @Test fun tablesHaveTheirFullSizeBeforeDrawingAndAfterReuse() = onMain {
        val view = MarkdownTextView(instrumentation.targetContext)
        FrameLayout(view.context).addView(view, FrameLayout.LayoutParams(-2, -2))
        val density = view.resources.displayMetrics.density
        val table = """
            | 模式 | 输入方式 | 画面 |
            | --- | :---: | ---: |
            | 只看 | 双指缩放和平移 | 保留源分辨率 |
            | 操作 | 将触摸映射到远端坐标 | 放大后仍可操作 |
        """.trimIndent()
        fun measure(widthDp: Int): Int {
            val width = (widthDp * density).toInt()
            view.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.AT_MOST),
                View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED))
            view.layout(0, 0, view.measuredWidth, view.measuredHeight)
            assertEquals("A table-only bubble must use its available width", width, view.width)
            val text = view.text as Spanned
            val rows = text.getSpans(0, text.length, TableRowSpan::class.java)
            assertEquals(3, rows.size)
            for (row in rows) {
                val line = view.layout.getLineForOffset(text.getSpanStart(row))
                val height = view.layout.getLineBottom(line) - view.layout.getLineTop(line)
                val cell = requireNotNull(row.findLayoutForHorizontalOffset(row.cellWidth()))
                assertTrue("The native line must fit the wrapped cell before any draw", height >= cell.height)
            }
            return view.height
        }
        view.bind(table, true)
        val wide = measure(310)
        val buffer = view.text
        view.resetForReuse()
        view.bind(table)
        assertSame(buffer, view.text)
        assertTrue("Narrower columns require more lines", measure(190) > wide)
        assertEquals(wide, measure(310))
        view.textSize = 22f
        assertTrue("Changing font size must reflow the cells", measure(310) > wide)
        view.textSize = 16f
        view.bind("短句")
        measureText(view, (310 * density).toInt())
        assertTrue(view.height < wide)
        view.bind(table)
        assertEquals(wide, measure(310))
    }

    @Test fun streamingTableMeasuresOffscreenRowsAndRetainsInlineActions() = onMain {
        val view = MarkdownTextView(instrumentation.targetContext)
        FrameLayout(view.context).addView(view, FrameLayout.LayoutParams(-1, -2))
        val width = (300 * view.resources.displayMetrics.density).toInt()
        val table = "明细\n\n| 步骤 | 结果 |\n| --- | ---: |\n" +
            (1..30).joinToString("\n") { "| $it | 已检查并保留原始记录 |" }
        view.bind(table, true)
        measureText(view, width)
        val initial = view.height
        val file = AttachmentInfo("plan", "plan.md", "text/markdown", 1uL, false)
        var opened: AttachmentInfo? = null
        view.bind("$table\n| `done` | [文件](kite-attachment:0) |", false, listOf(file)) { opened = it }
        measureText(view, width)
        assertTrue("Appending a row increases the height before drawing", view.height > initial)
        val body = view.text as android.text.Spannable
        val rows = body.getSpans(0, body.length, TableRowSpan::class.java)
        assertEquals(32, rows.size)
        val row = rows.maxBy { body.getSpanStart(it) }
        val code = requireNotNull(row.findLayoutForHorizontalOffset(0)).text as Spanned
        assertEquals(1, code.getSpans(0, code.length, io.noties.markwon.core.spans.CodeSpan::class.java).size)
        val link = requireNotNull(row.findLayoutForHorizontalOffset(row.cellWidth()))
        assertEquals("文件", link.text.toString())
        val line = view.layout.getLineForOffset(body.getSpanStart(row))
        val x = row.cellWidth() + link.getPrimaryHorizontal(1)
        val y = (view.layout.getLineTop(line) + view.layout.getLineBottom(line)) / 2f
        val event = MotionEvent.obtain(0, 0, MotionEvent.ACTION_UP, x, y, 0)
        try { view.movementMethod.onTouchEvent(view, body, event) } finally { event.recycle() }
        assertEquals(file, opened)
    }

    @Test fun tablesSettleOnScreenWithoutResizeOrTouch() {
        val activity = instrumentation.startActivitySync(Intent(instrumentation.targetContext, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        lateinit var overlay: ScrollView
        lateinit var view: MarkdownTextView
        var added = false
        val root = activity.findViewById<FrameLayout>(android.R.id.content)
        try {
            onMain {
                overlay = ScrollView(activity).apply { setBackgroundColor(KiteColors.Background.toArgb()) }
                view = MarkdownTextView(activity)
                val pad = (20 * activity.resources.displayMetrics.density).toInt()
                view.setPadding(pad, pad, pad, pad)
                view.bind("# 富文本回复\n\n**粗体**、*强调* 和 `行内代码`。\n\n> 引用内容\n\n1. 支持列表\n2. 保留文字选择\n\n```kotlin\nval size = \"1920 × 1080\"\n```\n\n| 模式 | 输入方式 | 画面 |\n| --- | --- | --- |\n| 只看 | 双指缩放和平移 | 保留源分辨率 |\n| 操作 | 将触摸映射到远端坐标 | 放大后仍可操作 |\n\n[查看说明](https://example.com/docs)")
                overlay.addView(view, FrameLayout.LayoutParams((320 * activity.resources.displayMetrics.density).toInt(), FrameLayout.LayoutParams.WRAP_CONTENT))
                root.addView(overlay, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
                added = true
            }
            // The attached view must display the table without a gesture or resize.
            instrumentation.uiAutomation.waitForIdle(200, 4000)
            instrumentation.waitForIdleSync()
            onMain {
                val text = view.text as Spanned
                val rows = text.getSpans(0, text.length, TableRowSpan::class.java)
                assertEquals(3, rows.size)
                for (row in rows) {
                    val fm = Paint.FontMetricsInt()
                    row.getSize(view.paint, text, text.getSpanStart(row), text.getSpanEnd(row), fm)
                    assertTrue("Table row must include its measured cell content", fm.descent - fm.ascent > view.paint.fontSpacing)
                }
            }
            val bitmap = instrumentation.uiAutomation.takeScreenshot()
            File(instrumentation.targetContext.getExternalFilesDir(null), "markdown-onscreen.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
            bitmap.recycle()
        } finally {
            onMain { if (added) root.removeView(overlay); activity.finish() }
        }
    }

    private fun measureText(view: View, width: Int) {
        view.measure(exact(width), View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED))
        view.layout(0, 0, view.measuredWidth, view.measuredHeight)
    }

    @Test fun choiceLabelsRenderEmphasisAndPreserveLiteralCode() = onMain {
        val raw = "**推荐** · *快速* · `a*b` · [文档](https://example.com)"
        val label = markdownLabel(instrumentation.targetContext, raw)
        assertEquals("推荐 · 快速 · a*b · 文档", label.text.replace("\u00a0",""))
        assertTrue(label.spanStyles.any { it.item.fontWeight == FontWeight.Bold && label.text.substring(it.start,it.end)=="推荐" })
        assertTrue(label.spanStyles.any { it.item.fontFamily == FontFamily.Monospace && label.text.substring(it.start,it.end).trim()=="a*b" })
        assertEquals("**原样**", markdownLabel(instrumentation.targetContext, "\\*\\*原样\\*\\*").text)
    }
    @Test fun streamingStrongTextDoesNotExposeItsLeadingMarkerOrAlterCode() = onMain {
        val view=MarkdownTextView(instrumentation.targetContext)
        FrameLayout(instrumentation.targetContext).addView(view,FrameLayout.LayoutParams(-1,-2))
        view.bind("**正在输出",true)
        assertEquals("正在输出",view.text.toString())
        assertTrue((view.text as Spanned).getSpans(0,view.text.length,Any::class.java).any {it.javaClass.simpleName.contains("StrongEmphasis")})
        view.bind("**正在输出**",false);assertEquals("正在输出",view.text.toString())
        view.bind("```\n**原样",true);assertTrue(view.text.toString().contains("**原样"))
        view.bind("\\*\\*原样",true);assertEquals("**原样",view.text.toString())
    }
    @Test fun responsePhaseChangesKeepTheSameSelectableMarkdown() = onMain {
        val view = MarkdownTextView(instrumentation.targetContext)
        for (source in listOf("正在检查 `Kite`，已经 **读取配置**。", "**已经完成**")) {
            view.bind(source, true)
            val rendered = view.text
            view.bind(source, false)
            assertSame("A phase change must not replace identical selectable text", rendered, view.text)
            view.bind(source, true)
            assertSame("Resuming the same reply must retain its spans", rendered, view.text)
        }
        view.bind("**正在输出", true)
        val partial = view.text
        view.bind("**正在输出**", false)
        assertSame("Closing an already displayed strong span must not redraw it", partial, view.text)
        view.bind("**未闭合", true)
        view.bind("**未闭合", false)
        assertEquals("A final literal marker still follows CommonMark", "**未闭合", view.text.toString())
    }
    @Test fun recycledMarkdownClearsSelectionAndRebindsAttachmentActions() = onMain {
        val view = MarkdownTextView(instrumentation.targetContext)
        val file = AttachmentInfo("ab".repeat(16), "owned.md", "text/markdown", 1uL, false)
        val source = "Owned [document](kite-attachment:0)"
        var oldClicks = 0
        var nextClicks = 0
        view.bind(source, files = listOf(file), onFileClick = { oldClicks++ })
        val rendered = view.text
        android.text.Selection.setSelection(rendered as android.text.Spannable, 0, 5)
        view.scrollTo(9, 13)
        view.openAttachment(0)
        assertEquals(1, oldClicks)
        view.resetForReuse()
        assertSame("Reuse retains the rendered text until the next binding", rendered, view.text)
        assertEquals(-1, android.text.Selection.getSelectionStart(view.text))
        assertEquals(-1, android.text.Selection.getSelectionEnd(view.text))
        assertEquals(0, view.scrollX)
        assertEquals(0, view.scrollY)
        view.openAttachment(0)
        assertEquals("A pooled view cannot invoke its previous row's attachment", 1, oldClicks)
        val next = file.copy(name = "next.md")
        view.bind(source, files = listOf(next), onFileClick = { assertEquals(next, it); nextClicks++ })
        assertSame("Identical Markdown still retains its spans", rendered, view.text)
        view.openAttachment(0)
        assertEquals(1, nextClicks)
        assertEquals(1, oldClicks)
    }

    @Test fun streamingPromotionAndMutableSpanIsolationAcrossViews() = onMain {
        MarkdownRenderer.resetCacheForTesting()
        val tableAndCode = """
            ## 汇总

            使用 `compact` 代码与 [链接](https://example.com/spec)。

            | 列 A | 列 B |
            | --- | ---: |
            | `alpha` | 较长的单元格内容用于验证跨宽度换行 |
            | beta | 2 |
        """.trimIndent()

        val wideView = MarkdownTextView(instrumentation.targetContext)
        val narrowView = MarkdownTextView(instrumentation.targetContext)
        FrameLayout(instrumentation.targetContext).addView(wideView, FrameLayout.LayoutParams(-2, -2))
        FrameLayout(instrumentation.targetContext).addView(narrowView, FrameLayout.LayoutParams(-2, -2))

        wideView.bind(tableAndCode, inProgress = true)
        val wideTextBeforeFinalize = wideView.text
        val statsBeforeFinalize = MarkdownRenderer.cacheStats()
        wideView.bind(tableAndCode, inProgress = false)
        assertSame("Equivalent finalization must retain selectable text", wideTextBeforeFinalize, wideView.text)
        val statsAfterFinalize = MarkdownRenderer.cacheStats()
        assertEquals(statsBeforeFinalize.blocksParsed, statsAfterFinalize.blocksParsed)
        assertEquals(statsBeforeFinalize.fullDocumentParses, statsAfterFinalize.fullDocumentParses)
        assertTrue("Finalization must promote streaming entry", statsAfterFinalize.promotions > statsBeforeFinalize.promotions)

        // Clearing streaming cache must keep finalized cache hit with zero new parses on a second view.
        MarkdownRenderer.clearStreamingCacheForTesting()
        val statsBeforeSecondView = MarkdownRenderer.cacheStats()
        narrowView.bind(tableAndCode, inProgress = false)
        val statsAfterSecondView = MarkdownRenderer.cacheStats()
        assertEquals(statsBeforeSecondView.blocksParsed, statsAfterSecondView.blocksParsed)
        assertEquals(statsBeforeSecondView.fullDocumentParses, statsAfterSecondView.fullDocumentParses)

        // Verify mutable spans (MarkdownTableRow and CompactCodeSpan) are NEVER shared across views.
        val wideBody = wideView.text as Spanned
        val narrowBody = narrowView.text as Spanned
        val wideRows = wideBody.getSpans(0, wideBody.length, MarkdownTableRow::class.java)
        val narrowRows = narrowBody.getSpans(0, narrowBody.length, MarkdownTableRow::class.java)
        assertEquals(3, wideRows.size)
        assertEquals(3, narrowRows.size)
        for (i in wideRows.indices) {
            assertNotSame("Views must own distinct MarkdownTableRow instances", wideRows[i], narrowRows[i])
        }
        val wideCodes = wideBody.getSpans(0, wideBody.length, CompactCodeSpan::class.java)
        val narrowCodes = narrowBody.getSpans(0, narrowBody.length, CompactCodeSpan::class.java)
        assertTrue(wideCodes.isNotEmpty())
        assertEquals(wideCodes.size, narrowCodes.size)
        for (i in wideCodes.indices) {
            assertNotSame("Views must own distinct CompactCodeSpan instances", wideCodes[i], narrowCodes[i])
        }

        val density = wideView.resources.displayMetrics.density
        measureText(wideView, (320 * density).toInt())
        val wideCellBefore = wideRows[1].cellWidth()
        measureText(narrowView, (170 * density).toInt())
        assertEquals("Measuring narrowView must not mutate wideView table rows", wideCellBefore, wideRows[1].cellWidth())
        assertTrue(narrowRows[1].cellWidth() < wideCellBefore)
    }

    @Test fun m2ReferenceFallbackM3EdgeCasesAttachmentIsolationAndPrewarm() {
        val context = instrumentation.targetContext
        onMain {
            MarkdownRenderer.resetCacheForTesting()
            val view = MarkdownTextView(context)
            FrameLayout(context).addView(view, FrameLayout.LayoutParams(-1, -2))

            // M2 Counterexample 1: fake ref & CJK inside nested list fence stays literal code.
            val fake = "- ~~~md\n  [fake]: /code\n  **完成。**Kite\n  ~~~"
            view.bind(fake, inProgress = false)
            assertTrue(view.text.toString().contains("**完成。**Kite"))
            assertTrue((view.text as Spanned).getSpans(0, view.text.length, URLSpan::class.java).isEmpty())

            // M2 Counterexample 2: real ref after closed/exited list fence resolves URLSpan.
            val real = "[看][r]\n\n- ~~~\n  code\n\n[r]: https://example.com/real"
            view.bind(real, inProgress = true)
            val links = (view.text as Spanned).getSpans(0, view.text.length, URLSpan::class.java)
            assertEquals(1, links.size)
            assertEquals("https://example.com/real", links.single().url)

            // M3: heading boundary and trailing space must not receive synthetic '**'.
            view.bind("**前段\n# 标题\n尾段", inProgress = true)
            assertTrue(view.text.toString().endsWith("尾段"))
            assertFalse(view.text.toString().endsWith("尾段**"))
            view.bind("**正在输出 ", inProgress = true)
            assertEquals("**正在输出", view.text.toString())
            assertTrue((view.text as Spanned).getSpans(0, view.text.length, StrongEmphasisSpan::class.java).isEmpty())

            // allowAttachments isolation: without files, kite-attachment: links are NOT clickable spans.
            val file = AttachmentInfo("doc1", "spec.md", "text/markdown", 1uL, false)
            val attachmentText = "参考 [spec.md](kite-attachment:0)"
            view.bind(attachmentText, inProgress = false, files = emptyList())
            assertTrue((view.text as Spanned).getSpans(0, view.text.length, InlineAttachmentSpan::class.java).isEmpty())
            view.bind(attachmentText, inProgress = false, files = listOf(file))
            assertEquals(1, (view.text as Spanned).getSpans(0, view.text.length, InlineAttachmentSpan::class.java).size)
        }

        // Prewarm off main thread populates finalized cache for subsequent bind with zero parses.
        MarkdownRenderer.resetCacheForTesting()
        val prewarmedItem = ItemInfo(
            id = "prewarm-1",
            role = ItemRole.ASSISTANT,
            blocks = listOf(BlockInfo.Text("## 预热标题\n\n已预热的正文段落。")),
            intermediate = false,
            origin = null,
        )
        runBlocking { prewarmMarkdown(context, listOf(prewarmedItem)) }
        onMain {
            val statsBefore = MarkdownRenderer.cacheStats()
            val view = MarkdownTextView(context)
            view.bind("## 预热标题\n\n已预热的正文段落。", inProgress = false)
            val statsAfter = MarkdownRenderer.cacheStats()
            assertEquals(statsBefore.blocksParsed, statsAfter.blocksParsed)
            assertTrue(statsAfter.finalizedHits > statsBefore.finalizedHits)
        }

        // B-7: Oversized 200,000-char run is skipped before parsing, while normal companion still prewarms.
        MarkdownRenderer.resetCacheForTesting()
        val oversizedItem = ItemInfo(
            id = "prewarm-oversized",
            role = ItemRole.ASSISTANT,
            blocks = listOf(BlockInfo.Text("x".repeat(200_000))),
            intermediate = false,
            origin = null,
        )
        runBlocking { prewarmMarkdown(context, listOf(oversizedItem)) }
        val statsAfterOversized = MarkdownRenderer.cacheStats()
        assertEquals("Oversized 200k run must not parse any block", 0, statsAfterOversized.blocksParsed)
        assertEquals("Oversized 200k run must not full-document parse", 0, statsAfterOversized.fullDocumentParses)
        assertEquals("Oversized 200k run must not populate finalized cache", 0, statsAfterOversized.finalizedEntries)

        // All-hit burst over 100 already-warmed items stays bounded with 0 extra parses.
        val warmBatch = (0 until 100).map { idx ->
            ItemInfo(
                id = "prewarm-batch-$idx",
                role = ItemRole.ASSISTANT,
                blocks = listOf(BlockInfo.Text("预热条目 #$idx 内容")),
                intermediate = false,
                origin = null,
            )
        }
        runBlocking { prewarmMarkdown(context, warmBatch) }
        val statsAfterWarm = MarkdownRenderer.cacheStats()
        assertTrue("First pass should warm up to MAX_PREWARM_RUNS", statsAfterWarm.finalizedEntries in 1..32)
        runBlocking { prewarmMarkdown(context, warmBatch.take(statsAfterWarm.finalizedEntries)) }
        val statsAfterAllHits = MarkdownRenderer.cacheStats()
        assertEquals("All-hit prewarm must perform 0 new block parses", statsAfterWarm.blocksParsed, statsAfterAllHits.blocksParsed)
        assertEquals("All-hit prewarm must perform 0 new full parses", statsAfterWarm.fullDocumentParses, statsAfterAllHits.fullDocumentParses)
    }
    @Test fun zoomed_one_finger_drag_pans_the_viewport_without_a_second_finger()=onMain{
        val parent=VideoSurface(instrumentation.targetContext,{fail("No renderer expected")},{})
        layout(parent,1080,764);parent.takeover=true;parent.trackpad=false;parent.zoom=3f
        val child=parent.getChildAt(0);val before=child.translationX;val t=SystemClock.uptimeMillis()
        fun touch(action:Int,x:Float){val event=MotionEvent.obtain(t,SystemClock.uptimeMillis(),action,x,350f,0);try{parent.onTouchEvent(event)}finally{event.recycle()}}
        touch(MotionEvent.ACTION_DOWN,400f);touch(MotionEvent.ACTION_MOVE,600f);touch(MotionEvent.ACTION_UP,600f)
        assertEquals(before+200f,child.translationX,.5f)
    }
    @Test fun remote_ime_holds_composition_and_flushes_committed_text_before_enter()=onMain{
        val events=mutableListOf<String>();val tasks=mutableListOf<()->Unit>()
        val buffer=RemoteTextBuffer({events.add("text:"+it);true},{tasks.add(it)},{fail("send failed")})
        val connection=RemoteInputConnection(View(instrumentation.targetContext),buffer,{events.add("key:"+it);true},{true})
        connection.setComposingText("n",1);connection.setComposingText("ni",1)
        assertTrue(events.isEmpty());assertTrue(tasks.isEmpty())
        connection.commitText("你",1);connection.commitText("a",1)
        connection.deleteSurroundingText(1,0)
        assertTrue(events.isEmpty());assertEquals(1,tasks.size)
        connection.performEditorAction(EditorInfo.IME_ACTION_DONE)
        assertEquals(listOf("text:你","key:13"),events)
        connection.deleteSurroundingText(1,0)
        assertEquals("key:8",events.last())
        connection.commitText("x",1);connection.setComposingText("pin",1);connection.closeConnection()
        assertEquals("text:x",events.last());assertFalse(events.any{it.contains("pin")})
        tasks.forEach{it()};assertEquals(4,events.size)
    }
}
