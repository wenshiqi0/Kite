package io.github.wenshiqi0.kite

import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.InputDevice
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.FrameLayout
import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionOnScreen
import androidx.compose.ui.platform.ComposeView
import androidx.lifecycle.ViewModelProvider
import androidx.test.platform.app.InstrumentationRegistry
import io.github.wenshiqi0.kite.core.*
import io.github.wenshiqi0.kite.data.MessageAttachmentCache
import io.github.wenshiqi0.kite.ui.*
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import io.github.wenshiqi0.kite.ui.theme.KiteTheme
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File

/** Synthetic display data only; no user conversation is submitted or persisted. */
class WorkspaceRefinementPresentationTest {
    @Test fun documentReferencesStayInsideProseAndOpenTheOriginalText() {
        val context = test.targetContext
        val conversation = "owned-inline-file-preview"
        fun sha(bytes: ByteArray) = java.security.MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        val directory = File(context.filesDir, "message-attachments/${sha(conversation.toByteArray())}").apply { mkdirs() }
        val bytes = "# Owned document\n\nInline preview keeps the original file bytes.\n".toByteArray()
        val file = AttachmentInfo("a1".repeat(16), "implementation_plan.md", "text/markdown", bytes.size.toULong(), false)
        File(directory, file.id).writeBytes(bytes)
        File(directory, "${file.id}.sha256").writeText(sha(bytes))
        val item = ItemInfo("owned-inline-documents", ItemRole.ASSISTANT, listOf(
            BlockInfo.Text("已更新 "), BlockInfo.Attachment(file), BlockInfo.Text("，请确认以下安排：\n\n- **推荐方案**：阅读 "),
            BlockInfo.Attachment(file.copy(name = "project_notes.md")), BlockInfo.Text(" 后继续，正文和列表保持连续。\n- 备选方案：保留当前目录。"),
        ), false, null)
        lateinit var nativeRoot: View
        try {
            overlay({
                val activity = LocalActivity.current as MainActivity
                val vm = androidx.compose.runtime.remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
                nativeRoot = activity.window.decorView
                Column(Modifier.fillMaxWidth().safeDrawingPadding().padding(12.dp)) {
                    ChatEntryContent(ChatEntry.Message(item)) { files, markdown ->
                        MessageAttachments(vm, files, {}, {}, conversation, inlineMarkdown = markdown)
                    }
                }
            }) {
                waitFor("The full sentence and inline filenames are visible") { find(text = "implementation_plan.md，请确认") != null }
                assertNull(find(text = context.getString(R.string.attachment_open_preview)))
                screenshot("inline-document-references.png")
                main {
                    fun visit(view: View): MarkdownTextView? {
                        if (view is MarkdownTextView && view.text.contains(file.name)) return view
                        if (view is android.view.ViewGroup) for (index in 0 until view.childCount) visit(view.getChildAt(index))?.let { return it }
                        return null
                    }
                    val view = requireNotNull(visit(nativeRoot))
                    val body = view.text as android.text.Spanned
                    val spans = body.getSpans(0, body.length, InlineAttachmentSpan::class.java)
                    assertEquals(2, spans.size)
                    val span = spans.first { body.subSequence(body.getSpanStart(it), body.getSpanEnd(it)).toString() == file.name }
                    val offset = body.getSpanStart(span) + 2
                    val line = view.layout.getLineForOffset(offset)
                    val x = view.totalPaddingLeft + view.layout.getPrimaryHorizontal(offset)
                    val y = view.totalPaddingTop + (view.layout.getLineTop(line) + view.layout.getLineBottom(line)) / 2f
                    val time = SystemClock.uptimeMillis()
                    for (action in listOf(MotionEvent.ACTION_DOWN, MotionEvent.ACTION_UP)) {
                        val event = MotionEvent.obtain(time, time + action * 20, action, x, y, 0)
                        view.dispatchTouchEvent(event)
                        event.recycle()
                    }
                }
                waitFor("Inline tap opens the existing document preview") { find(text = "Inline preview keeps the original file bytes.") != null }
                assertNotNull(find(text = context.getString(R.string.attachment_save)))
                screenshot("inline-document-preview.png")
            }
        } finally { directory.deleteRecursively() }
    }

    @Test fun imageAndVideoCoversWorkBeforeTheOriginalIsAvailable() {
        val context = test.targetContext
        val conversation = "owned-attachment-covers"
        val cache = MessageAttachmentCache(context.filesDir, context.cacheDir)
        val image = AttachmentInfo("a".repeat(32), "screen.png", "image/png", 0uL, false)
        val video = AttachmentInfo("b".repeat(32), "video.mp4", "video/mp4", 0uL, false)
        val missing = image.copy(id = "c".repeat(32), name = "no-cover.png")
        val bitmap = Bitmap.createBitmap(128, 72, Bitmap.Config.ARGB_8888).apply { eraseColor(android.graphics.Color.BLUE) }
        val webp = java.io.ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.WEBP, 72, it) }.toByteArray()
        bitmap.eraseColor(android.graphics.Color.RED)
        val original = java.io.ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
        bitmap.recycle()
        val covers = runBlocking { listOf(image, video).map { cache.cover(conversation, it) { webp } } }
        var originals: File? = null
        try {
            overlay({
                val activity = LocalActivity.current as MainActivity
                val vm = androidx.compose.runtime.remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
                Column(Modifier.fillMaxWidth().safeDrawingPadding().padding(12.dp)) {
                    MessageAttachments(vm, listOf(image, video, missing), {}, {}, conversation)
                }
            }) {
                waitFor("Covers and a clickable placeholder appear offline") {
                    find(description = image.name) != null && find(description = context.getString(R.string.attachment_video_poster)) != null &&
                        find(text = missing.name) != null
                }
                screenshot("image-and-video-covers.png")
                for (attachment in listOf(image, missing)) {
                    originals = runBlocking { cache.original(conversation, attachment.id, 0uL, false) { original } }.parentFile
                    val node = if (attachment == image) find(description = image.name) else find(text = missing.name)
                    assertTrue(actionNode(requireNotNull(node), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
                    waitFor("Open uses the original") {
                        if (find(text = context.getString(R.string.attachment_save))?.isEnabled != true) return@waitFor false
                        val screen = test.uiAutomation.takeScreenshot()
                        try { screen.getPixel(screen.width / 2, screen.height / 2) == android.graphics.Color.RED }
                        finally { screen.recycle() }
                    }
                    val dismiss = requireNotNull(find(text = context.getString(R.string.dismiss)))
                    assertTrue(actionNode(dismiss, AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
                    waitFor("Return to the list") { find(text = context.getString(R.string.attachment_save)) == null }
                }
            }
        } finally {
            covers.first().file.parentFile?.deleteRecursively()
            originals?.deleteRecursively()
        }
    }

    @Test fun toolMediaUsesFullWidthAndImagesFormCompactAlbums() {
        val context = test.targetContext
        val conversation = "owned-chat-album-layout"
        fun sha(bytes: ByteArray) = java.security.MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        val directory = File(context.filesDir, "message-attachments/${sha(conversation.toByteArray())}").apply { mkdirs() }
        val orange = android.graphics.Color.rgb(220, 130, 40)
        fun image(id: String, name: String, width: Int, height: Int, color: Int): AttachmentInfo {
            val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888).apply { eraseColor(color) }
            if (height > width * 2) android.graphics.Canvas(bitmap).drawRect(0f, height * .8f, width.toFloat(), height.toFloat(), android.graphics.Paint().apply { this.color = orange })
            val bytes = java.io.ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
            bitmap.recycle()
            File(directory, id).writeBytes(bytes)
            File(directory, "$id.sha256").writeText(sha(bytes))
            return AttachmentInfo(id, name, "image/png", bytes.size.toULong(), false)
        }
        val long = image("d".repeat(32), "owned-long.png", 360, 1200, android.graphics.Color.rgb(45, 110, 190))
        val photos = listOf(
            image("e".repeat(32), "owned-red.png", 400, 400, android.graphics.Color.rgb(180, 70, 70)),
            image("f".repeat(32), "owned-green.png", 400, 400, android.graphics.Color.rgb(50, 150, 100)),
            image("9".repeat(32), "owned-blue.png", 400, 400, android.graphics.Color.rgb(50, 100, 180)),
        )
        fun tool(id: String) = ItemInfo(id, ItemRole.TOOL, listOf(BlockInfo.Tool(ToolInfo(ActivityKind.RUN, "Owned tool result", null, null, 0u, null, ToolPhase.COMPLETED, null, null, 0u, false, "exec_command", "{}", "ok", true, false, false))), false, null)
        val pure = tool("owned-pure")
        val mixed = tool("owned-mixed").let { it.copy(blocks = it.blocks + BlockInfo.Attachment(long)) }
        val album = ItemInfo("owned-album", ItemRole.ASSISTANT,
            listOf(BlockInfo.Attachment(photos[0]), BlockInfo.Text("\n\n"), BlockInfo.Attachment(photos[1]), BlockInfo.Text("\n"), BlockInfo.Attachment(photos[2])), false, null)
        try {
            overlay({
                val activity = LocalActivity.current as MainActivity
                val vm = androidx.compose.runtime.remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
                Column(Modifier.fillMaxWidth().safeDrawingPadding().padding(12.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    ChatEntryContent(ChatEntry.Work(listOf(pure))) { _, _ -> }
                    ChatEntryContent(ChatEntry.Message(mixed)) { files, markdown -> MessageAttachments(vm, files, {}, {}, conversation, inlineMarkdown = markdown) }
                    ChatEntryContent(ChatEntry.Message(album)) { files, markdown -> MessageAttachments(vm, files, {}, {}, conversation, inlineMarkdown = markdown) }
                }
            }) {
                waitFor("Long thumbnail and album load") { (listOf(long) + photos).all { find(description = it.name) != null } }
                val longBounds = bounds(long.name)
                val cards = mutableListOf<Rect>()
                val label = context.getString(R.string.expand_tool_group, 1)
                fun collect(node: AccessibilityNodeInfo?) {
                    node ?: return
                    if (node.contentDescription?.toString() == label) cards.add(Rect().also { node.getBoundsInScreen(it) })
                    for (index in 0 until node.childCount) collect(node.getChild(index))
                }
                collect(test.uiAutomation.rootInActiveWindow)
                assertEquals(2, cards.size)
                assertEquals(cards[0].left, cards[1].left)
                assertEquals(cards[0].width(), cards[1].width())
                assertEquals(cards[1].left, longBounds.left)
                assertEquals(cards[1].width(), longBounds.width())
                assertTrue(longBounds.height() <= 241 * context.resources.displayMetrics.density)
                val tiles = photos.map { bounds(it.name) }
                assertEquals(tiles[0].top, tiles[1].top)
                assertEquals(tiles[0].top, tiles[2].top)
                assertTrue(kotlin.math.abs(tiles[0].width() - tiles[1].width()) <= 1)
                assertTrue(kotlin.math.abs(tiles[0].width() - tiles[0].height()) <= 1)
                (listOf(long) + photos).forEach { assertNull(find(text = it.name)) }
                screenshot("compact-tool-image-and-album.png")
                assertTrue(actionNode(requireNotNull(find(description = long.name)), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
                waitFor("Full image preview opens") { find(text = context.getString(R.string.attachment_save)) != null }
                waitFor("The original image bottom is visible in full preview") {
                    test.uiAutomation.takeScreenshot().let { capture ->
                        val pixels = IntArray(capture.width * capture.height)
                        capture.getPixels(pixels, 0, capture.width, 0, 0, capture.width, capture.height)
                        val visible = pixels.count { it == orange } > 1000
                        capture.recycle()
                        visible
                    }
                }
                screenshot("long-image-full-preview.png")
            }
        } finally { directory.deleteRecursively() }
    }
    @Test fun svgRendersInChatAndOpensTheImagePreview() {
        val context = test.targetContext
        val conversation = "owned-svg-preview"
        fun sha(bytes: ByteArray) = java.security.MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        val directory = File(context.filesDir, "message-attachments/${sha(conversation.toByteArray())}").apply { mkdirs() }
        val bytes = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 80 40">
            <style>.diagram { fill: #d73162 }</style>
            <path class="diagram" d="M0 0h80v40H0z"/>
            <text x="8" y="24" fill="white">Kite SVG</text>
        </svg>""".toByteArray()
        val file = AttachmentInfo("5".repeat(32), "owned-diagram.SVG", "application/octet-stream", bytes.size.toULong(), false)
        File(directory, file.id).writeBytes(bytes)
        File(directory, "${file.id}.sha256").writeText(sha(bytes))
        fun coloredPixels(): Int {
            val capture = test.uiAutomation.takeScreenshot()
            try {
                val pixels = IntArray(capture.width * capture.height)
                capture.getPixels(pixels, 0, capture.width, 0, 0, capture.width, capture.height)
                return pixels.count { it == android.graphics.Color.rgb(215, 49, 98) }
            } finally { capture.recycle() }
        }
        try {
            overlay({
                val activity = LocalActivity.current as MainActivity
                val vm = androidx.compose.runtime.remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
                Column(Modifier.fillMaxWidth().safeDrawingPadding().padding(12.dp)) {
                    MessageAttachments(vm, listOf(file), {}, {}, conversation)
                }
            }) {
                waitFor("SVG renders in the chat image grid") { find(description = file.name) != null && coloredPixels() > 1000 }
                val thumbnailPixels = coloredPixels()
                val thumbnail = requireNotNull(find(description = file.name))
                assertTrue(actionNode(thumbnail, AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
                waitFor("SVG renders at full preview size") {
                    find(text = context.getString(R.string.attachment_save))?.isEnabled == true && coloredPixels() > thumbnailPixels
                }
                screenshot("svg-attachment-preview.png")
                assertArrayEquals(bytes, File(directory, file.id).readBytes())
                val close = requireNotNull(find(text = context.getString(R.string.dismiss)))
                assertTrue(actionNode(close, AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
                waitFor("SVG preview closes") { find(text = context.getString(R.string.attachment_save)) == null }
            }
        } finally { directory.deleteRecursively() }
    }

    @Test fun nativeAudioVideoAndTextAttachmentsOpenWithoutAutoplay() {
        // MediaController is a separate native window above the Compose dialog.
        val service = test.uiAutomation.serviceInfo
        val originalFlags = service.flags
        service.flags = service.flags or android.accessibilityservice.AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS
        test.uiAutomation.serviceInfo = service
        val context = test.targetContext
        val conversation = "owned-multimodal-items/playback"
        fun sha(bytes: ByteArray) = java.security.MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        val directory = File(context.filesDir, "message-attachments/${sha(conversation.toByteArray())}").apply { mkdirs() }
        val wave = java.nio.ByteBuffer.allocate(44 + 32000).order(java.nio.ByteOrder.LITTLE_ENDIAN).apply {
            put("RIFF".toByteArray()); putInt(32036); put("WAVEfmt ".toByteArray()); putInt(16); putShort(1); putShort(1)
            putInt(8000); putInt(16000); putShort(2); putShort(16); put("data".toByteArray()); putInt(32000)
            for (index in 0 until 16000) putShort((kotlin.math.sin(index * 2.0 * Math.PI * 220.0 / 8000) * 1500).toInt().toShort())
        }.array()
        val video = test.context.assets.open("multimodal-owned.mp4").use { it.readBytes() }
        val sources = listOf(Triple("owned-audio.wav", "audio/wav", wave), Triple("owned-video.mp4", "video/mp4", video), Triple("owned-notes.md", "text/markdown", "# Owned Markdown attachment\n\n**中文内容**\n\n- First item\n- 第二行".toByteArray()))
        val files = sources.mapIndexed { index, (name, mime, bytes) ->
            val id = (index + 1).toString().repeat(32)
            File(directory, id).writeBytes(bytes); File(directory, "$id.sha256").writeText(sha(bytes))
            AttachmentInfo(id, name, mime, bytes.size.toULong(), false)
        }
        try {
            overlay({
                val activity = LocalActivity.current as MainActivity
                val vm = androidx.compose.runtime.remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
                Column(Modifier.fillMaxWidth().safeDrawingPadding().padding(16.dp)) { MessageAttachments(vm, files, {}, {}, conversation) }
            }) {
                fun click(label: String) {
                    waitFor("Control appears: $label") { find(text = label) != null }
                    assertTrue(actionNode(requireNotNull(find(text = label)), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
                }
                click("owned-audio.wav")
                waitFor("Audio prepares") { find(text = "0:00 / 0:02") != null && find(text = context.getString(R.string.attachment_audio_play)) != null }
                click(context.getString(R.string.attachment_audio_play))
                waitFor("Audio plays after a tap") { find(text = context.getString(R.string.attachment_audio_pause)) != null }
                click(context.getString(R.string.attachment_audio_pause))
                screenshot("unified-native-audio.png")
                click(context.getString(R.string.dismiss))
                waitFor("Audio closes") { find(text = context.getString(R.string.attachment_save)) == null }
                click("owned-video.mp4")
                waitFor("Video has visible controls") {
                    val button = find(text = context.getString(R.string.attachment_video_play))
                    button != null && runCatching { actionNode(button, AccessibilityNodeInfo.ACTION_CLICK).isEnabled }.getOrDefault(false) && find(text = "0:00 / 0:04") != null
                }
                assertNull(find(text = context.getString(R.string.attachment_video_pause)))
                click(context.getString(R.string.attachment_video_play))
                waitFor("Video plays through the visible button") { find(text = context.getString(R.string.attachment_video_pause)) != null }
                waitFor("Video playback advances") { find(text = "0:01 / 0:04") != null || find(text = "0:02 / 0:04") != null }
                screenshot("unified-native-video.png")
                click(context.getString(R.string.attachment_video_pause))
                click(context.getString(R.string.dismiss))
                waitFor("Video closes") { find(text = context.getString(R.string.attachment_save)) == null }
                click("owned-notes.md")
                waitFor("Text preview opens") { find(text = "Owned Markdown attachment") != null }
                screenshot("unified-native-file.png")
            }
        } finally {
            directory.deleteRecursively()
            service.flags = originalFlags
            test.uiAutomation.serviceInfo = service
        }
    }
    @Test fun humanAndAgentShareContentRendererInsideDistinctBubbles() {
        val context = test.targetContext
        val conversation = "owned-multimodal-items/native"
        fun sha(bytes: ByteArray) = java.security.MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        val bitmap = Bitmap.createBitmap(480, 96, Bitmap.Config.ARGB_8888).apply { eraseColor(android.graphics.Color.rgb(45, 110, 190)) }
        val bytes = java.io.ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
        bitmap.recycle()
        val namespace = sha(conversation.toByteArray())
        val uploadedId = "1234567890abcdef1234567890abcdef"
        val generatedId = sha(bytes)
        val uploads = File(context.filesDir, "message-attachments/$namespace").apply { mkdirs() }
        val generated = File(context.filesDir, "generated-images/$namespace").apply { mkdirs() }
        File(uploads, uploadedId).writeBytes(bytes)
        File(uploads, "$uploadedId.sha256").writeText(generatedId)
        File(generated, generatedId).writeBytes(bytes)
        val files = listOf(AttachmentInfo(uploadedId, "human-photo.png", "image/png", bytes.size.toULong(), false),
            AttachmentInfo(generatedId, "agent-photo.png", "image/png", bytes.size.toULong(), true))
        lateinit var nativeRoot: View
        try {
            overlay({
                val activity = LocalActivity.current as MainActivity
                val vm = androidx.compose.runtime.remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
                nativeRoot = activity.window.decorView
                Column(Modifier.fillMaxWidth().safeDrawingPadding().padding(12.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    files.forEachIndexed { index, file ->
                        val message = ItemInfo("owned-$index", if (index == 0) ItemRole.USER else ItemRole.ASSISTANT,
                            listOf(BlockInfo.Text("**统一排版** · `相同内容块`"), BlockInfo.Attachment(file)), false, null)
                        ChatEntryContent(ChatEntry.Message(message)) { attachments, markdown -> MessageAttachments(vm, attachments, {}, {}, conversation, inlineMarkdown = markdown) }
                    }
                }
            }) {
                waitFor("Both native images load") { find(description = "human-photo.png") != null && find(description = "agent-photo.png") != null }
                val human = bounds("human-photo.png"); val agent = bounds("agent-photo.png")
                assertTrue("User bubble stays right of the agent bubble", human.left > agent.left)
                assertTrue("Assistant bubble allows wider measure than user bubble", agent.width() > human.width())
                test.uiAutomation.takeScreenshot().let { capture ->
                    assertEquals(KiteColors.UserBubble.toArgb(), capture.getPixel(human.left - 8, human.centerY()))
                    assertEquals(KiteColors.AssistantBubble.toArgb(), capture.getPixel(agent.left - 8, agent.centerY()))
                    capture.recycle()
                }
                main {
                    val views = mutableListOf<MarkdownTextView>()
                    fun walk(view: View) {
                        if (view is MarkdownTextView && view.isShown) views.add(view)
                        if (view is android.view.ViewGroup) for (index in 0 until view.childCount) walk(view.getChildAt(index))
                    }
                    walk(nativeRoot)
                    assertEquals(2, views.size)
                    assertEquals(views[0].text.toString(), views[1].text.toString())
                    assertEquals(KiteColors.OnUserBubble.toArgb(), views[0].currentTextColor)
                    assertEquals(KiteColors.Text.toArgb(), views[1].currentTextColor)
                    assertEquals(views[0].textSize, views[1].textSize)
                    assertFalse(views[0].text.contains("**"))
                }
                screenshot("shared-renderer-distinct-bubbles.png")
                files.forEach { file ->
                    val node = requireNotNull(find(description = file.name))
                    assertTrue(actionNode(node, AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
                    waitFor("Shared preview controls") { find(text = context.getString(R.string.attachment_save)) != null && find(text = context.getString(R.string.dismiss)) != null }
                    screenshot("unified-preview-${file.name}.png")
                    assertTrue(actionNode(requireNotNull(find(text = context.getString(R.string.dismiss))), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
                    waitFor("Preview closes") { find(text = context.getString(R.string.attachment_save)) == null }
                }
            }
        } finally { uploads.deleteRecursively(); generated.deleteRecursively() }
    }
    @Test fun questionsCanCloseMidFormKeepDraftsAndLeaveTheWorkspaceComposerEnabled() {
        assumeTrue(InstrumentationRegistry.getArguments().getString("qa_native_history") == "true")
        val activity = test.startActivitySync(Intent(test.targetContext, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) as MainActivity
        lateinit var vm: HostCheckViewModel
        main { vm = ViewModelProvider(activity)[HostCheckViewModel::class.java] }
        waitFor("Core initialized") { vm.engine.state.value?.initialized == true }
        val saved = requireNotNull(vm.engine.state.value)
        assumeTrue("Only an empty isolated app may use this fixture", saved.hosts.isEmpty())
        @Suppress("UNCHECKED_CAST")
        val display = vm.engine.javaClass.getDeclaredField("current").apply { isAccessible = true }.get(vm.engine) as kotlinx.coroutines.flow.MutableStateFlow<CoreSnapshot?>
        val agent = AgentInfo("owned-question-agent", null, "codex", "Owned questions", "blocked", "%owned", null, false, false, true)
        val base = saved.copy(connection = ConnectionStatus.CONNECTED, selectedHost = "owned-question-host",
            selectedSession = "owned-question-session", selectedAgent = agent.id, agents = listOf(agent),
            providers = listOf(ProviderInfo("codex", true, false, false, false, false, false, false, false)),
            agentPause = AgentPauseStatus.RUNNING, responsePhase = ResponsePhase.WAITING,
            composer = saved.composer.copy(ready = true, loading = false, details = ""),
            sessions = listOf(SessionInfo("owned-question-session", "codex", "Owned questions", "", null, false, 0, agent.id, "question", true, emptyList(), false)))
        fun clickText(text: String) {
            // The option can already be selected while Compose is still publishing the enabled Next button.
            var target: AccessibilityNodeInfo? = null
            waitFor("Question action enabled: $text") {
                target = findActionNode(find(text = text), AccessibilityNodeInfo.ACTION_CLICK)
                target?.isEnabled == true
            }
            assertTrue(requireNotNull(target).performAction(AccessibilityNodeInfo.ACTION_CLICK))
        }
        try {
            for (blocking in listOf(false, true)) {
                val question = QuestionInfo("owned-question-$blocking", blocking, listOf(
                    QuestionFieldInfo("colour", "颜色", "Owned colour question", true, false, listOf(QuestionOptionInfo("蓝色", ""))),
                    QuestionFieldInfo("note", "说明", "Owned note question", true, false, emptyList()),
                ))
                main { vm.settingsVisible = false; vm.draft = "继续，先按默认方案处理"; display.value = base.copy(question = question) }
                waitFor("The real workspace displays the question") { find(text = "Owned colour question") != null }
                clickText("蓝色"); clickText("下一个")
                waitFor("Second question opens") { find(text = "Owned note question") != null }
                val answer = actionNode(requireNotNull(find(description = "回答：说明")), AccessibilityNodeInfo.ACTION_SET_TEXT)
                assertTrue(answer.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
                    putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, "保留未提交草稿")
                }))
                clickText("稍后回答")
                waitFor("Closing hides the unfinished form") { find(text = "Owned note question") == null }
                assertEquals("蓝色", vm.questionValues(question.id)["colour"])
                assertEquals("保留未提交草稿", vm.questionValues(question.id)["note"])
                val send = actionNode(requireNotNull(find(description = "发送消息")), AccessibilityNodeInfo.ACTION_CLICK)
                assertTrue("A pending question must allow a normal follow-up", send.isEnabled)
                screenshot("question-closed-$blocking.png")
                clickText("回答问题")
                waitFor("Reopening restores the same page and draft") { find(text = "Owned note question") != null && find(text = "保留未提交草稿") != null }
                assertNotNull(find(text = "2 / 2"))
                // The closed form did not submit any answer or mutate the provider snapshot.
                assertEquals(question.id, display.value?.question?.id)
                screenshot("question-reopened-$blocking.png")
                clickText("回答问题")
                waitFor("The answer sheet opens independently") { find(text = "Owned colour question") != null }
                screenshot("question-sheet-$blocking.png")
                clickText("稍后回答")
                waitFor("Closing the sheet returns to the composer") { find(text = "Owned note question") != null && find(description = "发送消息") != null }
                assertEquals("保留未提交草稿", vm.questionValues(question.id)["note"])
                main { display.value = base.copy(question = null) }
                waitFor("Resolved question leaves the workspace") { find(text = "Owned note question") == null }
            }
        } finally { main { display.value = saved; activity.finish() } }
    }

    @Test fun subagentHistorySharesGlobalInstructionsSkillCardsAndMessageBubblesWithMainChat() {
        val global = "# AGENTS.md instructions\n\n<INSTRUCTIONS>\nGlobal instruction fixture body\n</INSTRUCTIONS>"
        val messages = listOf(
            ItemInfo("global", ItemRole.USER, listOf(BlockInfo.Text(global)), false, null),
            ItemInfo("skill", ItemRole.USER, listOf(BlockInfo.SkillContext("report", "/skills/report/SKILL.md", "使用同一套消息渲染。")), false, null),
            ItemInfo("user", ItemRole.USER, listOf(BlockInfo.Text("保留用户的补充要求。")), false, null),
            ItemInfo("reply", ItemRole.ASSISTANT, listOf(BlockInfo.Text("Inspection result is ready")), false, null),
        )
        val child = SubagentInfo("child", "parent", "Worker", "research", "done", 0)
        val inspecting = androidx.compose.runtime.mutableStateOf(false)
        fun checkSharedMessages() {
            waitFor("global instruction notice") { find(text = "已加载全局指令") != null }
            assertNull(find(text = "# AGENTS.md instructions"))
            assertNull(find(text = "Global instruction fixture body"))
            assertNotNull(find(text = "Skill 指令"))
            assertNotNull(find(text = "保留用户的补充要求。"))
            assertNotNull(find(text = "Inspection result is ready"))
            assertNull(find(text = "使用同一套消息渲染。"))
        }
        overlay({
            Column(Modifier.fillMaxWidth().padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                messages.forEach { ChatEntryContent(ChatEntry.Message(it)) { _, _ -> } }
                androidx.compose.material3.TextButton(onClick = { inspecting.value = true }) {
                    androidx.compose.material3.Text("Inspect shared history fixture")
                }
            }
            if (inspecting.value) AssociatedTaskInspector(child, true, load = {
                SubagentInspectionInfo(messages, false)
            }, dismiss = { inspecting.value = false })
        }) {
            checkSharedMessages()
            screenshot("main-shared-message-rendering.png")
            actionNode(requireNotNull(find(text = "Inspect shared history fixture")), AccessibilityNodeInfo.ACTION_CLICK)
                .performAction(AccessibilityNodeInfo.ACTION_CLICK)
            waitFor("child history opens") { find(text = "只读记录") != null }
            checkSharedMessages()
            actionNode(requireNotNull(find(description = "展开 report 的 Skill 指令")), AccessibilityNodeInfo.ACTION_CLICK)
                .performAction(AccessibilityNodeInfo.ACTION_CLICK)
            waitFor("child Skill expands") { find(text = "使用同一套消息渲染。") != null }
            assertNotNull(find(text = "来源：/skills/report/SKILL.md"))
            assertNull(find(text = "Global instruction fixture body"))
            screenshot("subagent-shared-message-rendering.png")
        }
    }

    @Test fun completedSubagentOpensReadonlyRecordsAndRefreshDoesNotChangeItsParent() {
        val child = SubagentInfo("child", "parent", "Worker", "research", "done", 0)
        val selected = androidx.compose.runtime.mutableStateOf<SubagentInfo?>(null)
        val reads = java.util.concurrent.atomic.AtomicInteger()
        overlay({
            Column(Modifier.fillMaxWidth().padding(20.dp)) {
                androidx.compose.material3.Text("Parent remains selected")
                AssociatedTaskPanel(AssociatedTaskList(listOf(child), false, true), "codex", false, onClose = {}, inspect = { selected.value = it })
                selected.value?.let { target ->
                    AssociatedTaskInspector(target, true, load = {
                        reads.incrementAndGet()
                        SubagentInspectionInfo(listOf(ItemInfo("reply", ItemRole.ASSISTANT,
                            listOf(BlockInfo.Text("Inspection result is ready")), false, null)), true)
                    }, dismiss = { selected.value = null })
                }
            }
        }) {
            waitFor("Task panel states completion") { find(text = "1 个已完成") != null }
            waitFor("worker row is visible") { find(text = "Worker") != null }
            actionNode(requireNotNull(find(text = "Worker")), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK)
            waitFor("the leaf opens its readonly history") { find(text = "Inspection result is ready") != null }
            assertEquals(1, reads.get())
            assertNotNull(find(text = "只读 · 最近记录"))
            screenshot("subagent-readonly-inspection.png")
            actionNode(requireNotNull(find(text = "刷新记录")), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK)
            waitFor("refresh reads the same history") { reads.get() == 2 }
            assertEquals("child", selected.value?.id)
            actionNode(requireNotNull(find(description = "关闭")), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK)
            waitFor("closing returns to the parent") { selected.value == null && find(text = "Parent remains selected") != null }
        }
    }

    @Test fun sidebarInterleavesHostsAndKeepsDelegatedTasksWithTheirParent() {
        val first = HostRecord("first", "first.example", 22u, "tester", null, null, 47989u)
        val second = first.copy(id = "second", host = "second.example")
        val task = SubagentInfo("delegated/first/worker", "shared", "Disk telemetry", "Inspect storage",
            "done", 4, first.id, "worker", first.host, "antigravity", true)
        val newest = SessionInfo("shared", "codex", "Workspace audit", "", null, false, 3, null, "saved", true, emptyList(), false)
        val parent = newest.copy(provider = "antigravity", title = "Release plan", updatedMs = 2, subagents = listOf(task))
        val oldest = newest.copy(id = "notes", provider = "claude", title = "Reference notes", updatedMs = 1)
        val worker = newest.copy(id = "worker", provider = "antigravity", title = "Worker session title", delegatedChild = true)
        val ordering = SessionSortOrder.NEWEST
        val opened = java.util.concurrent.atomic.AtomicReference<Pair<String, String>>()
        val managed = java.util.concurrent.atomic.AtomicBoolean()
        val usageOpened = java.util.concurrent.atomic.AtomicBoolean()
        fun clickText(label: String) {
            val node = actionNode(requireNotNull(find(text = label)), AccessibilityNodeInfo.ACTION_CLICK)
            assertTrue(node.performAction(AccessibilityNodeInfo.ACTION_CLICK))
        }
        fun top(label: String): Int = Rect().also { requireNotNull(find(text = label)).getBoundsInScreen(it) }.top

        overlay({
            val activity = LocalActivity.current as MainActivity
            val vm = androidx.compose.runtime.remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
            val state = vm.engine.state.collectAsState().value
            val snapshot = state?.copy(
                hosts = listOf(first, second),
                hostConnections = listOf(
                    HostConnectionInfo(first.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(worker, newest, oldest), null, emptyList(), ordering),
                    HostConnectionInfo(second.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE, null, listOf(parent), null, emptyList(), ordering),
                ),
                workspaceSessionSort = ordering,
                workspaceSessionOrder = listOf(
                    WorkspaceSessionKey(first.id, worker.id), WorkspaceSessionKey(first.id, newest.id),
                    WorkspaceSessionKey(second.id, parent.id), WorkspaceSessionKey(first.id, oldest.id),
                ),
            )
            Box(Modifier.safeDrawingPadding()) {
                SessionDrawer(vm, snapshot, close = {}, open = { host, session -> opened.set(host to session) },
                    create = {}, manageHosts = { managed.set(true) }, openUsage = { usageOpened.set(true) })
            }
        }) {
            waitFor("Sessions from both hosts are visible") { find(text = oldest.title) != null }
            assertTrue(top(newest.title) < top(parent.title) && top(parent.title) < top(oldest.title))
            for (provider in listOf("Codex", "Antigravity", "Claude")) {
                assertNotNull(find(description = provider))
                assertNull(find(text = "$provider · "))
            }
            assertNull("Host name must not render visibly on session rows", find(text = second.host))
            assertNull(find(text = worker.title))
            clickText(parent.title)
            waitFor("The other host receives the exact session identity") { opened.get() == (second.id to parent.id) }
            assertNull(find(text = "关联任务 · 1"))
            assertNull(find(text = task.name))
            screenshot("cross-host-sidebar.png")
            val search = actionNode(requireNotNull(find(description = test.targetContext.getString(R.string.search_sessions))), AccessibilityNodeInfo.ACTION_SET_TEXT)
            assertTrue(search.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, task.name)
            }))
            waitFor("Search finds the parent through its child task") {
                find(text = parent.title) != null && find(text = newest.title) == null && find(text = task.task) == null
            }
            clickText(test.targetContext.getString(R.string.hosts_title))
            waitFor("The host entry opens resources") { managed.get() }
            clickText(test.targetContext.getString(R.string.control_room_title))
            waitFor("The control room entry opens from the sidebar") { usageOpened.get() }
        }
    }

    private val test get()=InstrumentationRegistry.getInstrumentation()
    private fun main(block:()->Unit){var error:Throwable?=null;test.runOnMainSync{try{block()}catch(e:Throwable){error=e}};error?.let{throw it}}
    private fun waitFor(label:String,condition:()->Boolean){val end=SystemClock.uptimeMillis()+15000;while(!condition()&&SystemClock.uptimeMillis()<end)SystemClock.sleep(80);assertTrue(label,condition())}
    private fun find(
        description: String? = null,
        text: String? = null,
        matches: (AccessibilityNodeInfo) -> Boolean = { true },
    ): AccessibilityNodeInfo? {
        fun walk(node:AccessibilityNodeInfo?):AccessibilityNodeInfo?{
            node?:return null
            val descriptionMatches = description != null && node.contentDescription?.toString() == description
            val textMatches = text != null && node.text?.toString()?.contains(text) == true
            if (node.isVisibleToUser && (descriptionMatches || textMatches) && matches(node)) return node
            for(i in 0 until node.childCount)walk(node.getChild(i))?.let{return it}
            return null
        }
        if(Build.VERSION.SDK_INT>=33)test.uiAutomation.clearCache()
        return walk(test.uiAutomation.rootInActiveWindow) ?: test.uiAutomation.windows.firstNotNullOfOrNull { walk(it.root) }
    }
    private fun bounds(description:String)=Rect().also{requireNotNull(find(description=description)).getBoundsInScreen(it)}
    private fun findActionNode(node: AccessibilityNodeInfo?, action: Int): AccessibilityNodeInfo? =
        generateSequence(node) { it.parent }.firstOrNull { current -> current.actionList.any { it.id == action } }

    private fun actionNode(node: AccessibilityNodeInfo, action: Int): AccessibilityNodeInfo =
        findActionNode(node, action) ?: error("No actionable ancestor for ${node.contentDescription}: $action")

    private fun gesture(rect: Rect, dy: Float, fling: Boolean = false) {
        val down = SystemClock.uptimeMillis()
        val start = rect.exactCenterY() - dy / 2
        fun send(action: Int, y: Float) {
            val event = MotionEvent.obtain(down, SystemClock.uptimeMillis(), action, rect.exactCenterX(), y, 0)
            event.source = InputDevice.SOURCE_TOUCHSCREEN
            try {
                assertTrue(test.uiAutomation.injectInputEvent(event, !fling || action == MotionEvent.ACTION_DOWN))
            } finally {
                event.recycle()
            }
        }
        send(MotionEvent.ACTION_DOWN, start)
        val steps = if (fling) 6 else 10
        for (step in 1..steps) {
            SystemClock.sleep(if (fling) 4 else 24)
            send(MotionEvent.ACTION_MOVE, start + dy * step / steps)
        }
        // Lift immediately for a fling, or pause to check only the drag distance.
        if (!fling) SystemClock.sleep(160)
        send(MotionEvent.ACTION_UP, start + dy)
        if (!fling) {
            test.waitForIdleSync()
            SystemClock.sleep(180)
        }
    }
    private fun screenshot(name:String,crop:Rect?=null){
        val full=test.uiAutomation.takeScreenshot();val image=if(crop==null)full else Bitmap.createBitmap(full,crop.left,crop.top,crop.width(),crop.height())
        File(test.targetContext.getExternalFilesDir(null),name).outputStream().use{image.compress(Bitmap.CompressFormat.PNG,100,it)}
        if(image!==full)image.recycle();full.recycle()
    }
    private fun overlay(content: @Composable () -> Unit,awaitIdle:Boolean=true,check:()->Unit){
        val activity=test.startActivitySync(Intent(test.targetContext,MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        val root=activity.findViewById<FrameLayout>(android.R.id.content);val original=mutableListOf<View>();lateinit var panel:ComposeView
        try{
            main{for(i in 0 until root.childCount){root.getChildAt(i).let{original.add(it);it.visibility=View.INVISIBLE}};panel=ComposeView(activity).apply{setContent{KiteTheme{Box(Modifier.fillMaxSize().background(KiteColors.Background)){content()}}}};root.addView(panel,FrameLayout.LayoutParams(-1,-1))}
            if(awaitIdle)test.waitForIdleSync()
            SystemClock.sleep(300);check()
        }catch(error:Throwable){
            runCatching { screenshot("workspace-refinement-failure.png") }
            throw error
        }finally{main{panel.disposeComposition();root.removeView(panel);original.forEach{it.visibility=View.VISIBLE};activity.finish()}}
    }
    private fun usage(status:UsageStatus=UsageStatus.READY)=AccountUsageInfo(status,if(status==UsageStatus.UNAVAILABLE)UsageUnavailable.NO_DATA else UsageUnavailable.NONE,false,false,"pro",
        if(status==UsageStatus.UNAVAILABLE)emptyList()else listOf(UsageBucketInfo("codex",null,UsageWindowInfo(73u,300uL,System.currentTimeMillis()/1000+7200),UsageWindowInfo(52u,10080uL,System.currentTimeMillis()/1000+259200),null,false,false)),true,null,System.currentTimeMillis())

    @Test fun streamingRepliesRetainTheirViewAndFollowOnlyWhileReadingTheTail() {
        val body = androidx.compose.runtime.mutableStateOf("STREAM 检查进度\n\n" + (1..32).joinToString("\n") { "第 $it 行：已读取配置，继续检查。" })
        val streaming = androidx.compose.runtime.mutableStateOf(true)
        val following = androidx.compose.runtime.mutableStateOf(true)
        val feedback = androidx.compose.runtime.mutableStateOf(true)
        lateinit var list: LazyListState
        lateinit var scope: CoroutineScope
        lateinit var nativeRoot: View
        fun atTail(): Boolean {
            var result = false
            main {
                val layout = list.layoutInfo
                val last = layout.visibleItemsInfo.lastOrNull()
                result = last?.key == "conversation-tail" && !list.canScrollForward &&
                    last.offset + last.size + layout.afterContentPadding <= layout.viewportEndOffset
            }
            return result
        }
        fun nativeReply(): MarkdownTextView? {
            fun visit(view: View): MarkdownTextView? {
                if (view is MarkdownTextView && view.text.startsWith("STREAM")) return view
                if (view is android.view.ViewGroup) for (i in 0 until view.childCount) visit(view.getChildAt(i))?.let { return it }
                return null
            }
            var result: MarkdownTextView? = null
            main { result = visit(nativeRoot) }
            return result
        }
        overlay({
            nativeRoot = androidx.compose.ui.platform.LocalView.current
            list = rememberLazyListState()
            scope = rememberCoroutineScope()
            ChatTailFollow(list, "owned-streaming-fixture") { following.value }
            Column(Modifier.fillMaxSize().padding(horizontal = 12.dp, vertical = 32.dp)) {
                LazyColumn(Modifier.fillMaxWidth().height(420.dp), state = list,
                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 10.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    items(40, key = { "history:$it" }) { androidx.compose.material3.Text("历史消息 $it\n保留阅读位置。") }
                    item(key = "streaming-reply") {
                        androidx.compose.material3.Surface(color = KiteColors.Surface, modifier = Modifier.widthIn(max = 340.dp)) {
                            MarkdownMessage(body.value, streaming = streaming.value, modifier = Modifier.padding(horizontal = 15.dp, vertical = 11.dp))
                        }
                    }
                    if (feedback.value) item(key = "response-feedback") { ResponseFeedback(ResponsePhase.RESPONDING, false) }
                    item(key = "conversation-tail") { Spacer(Modifier.height(8.dp)) }
                }
            }
        }, awaitIdle = false) {
            waitFor("Initial long reply reaches the measured tail", ::atTail)
            val original = requireNotNull(nativeReply())
            val rendered = original.text
            repeat(6) { step ->
                main { streaming.value = step % 2 != 0 }
                SystemClock.sleep(60)
                main { assertSame("Phase changes retain selectable text", rendered, original.text) }
                assertSame(original, nativeReply())
            }
            main { assertTrue("The selectable reply can receive focus", original.requestFocus()) }
            waitFor("A focused reply reaches the measured tail", ::atTail)
            val draws = java.util.concurrent.atomic.AtomicInteger()
            val missing = java.util.concurrent.atomic.AtomicInteger()
            val overshot = java.util.concurrent.atomic.AtomicInteger()
            val maximumOverflow = java.util.concurrent.atomic.AtomicInteger()
            val drawnText = java.util.concurrent.atomic.AtomicReference("")
            val observer = android.view.ViewTreeObserver.OnDrawListener {
                draws.incrementAndGet()
                drawnText.set(original.text.toString())
                if (!original.isShown || original.height == 0) missing.incrementAndGet()
                val layout = list.layoutInfo
                val last = layout.visibleItemsInfo.lastOrNull()
                val overflow = last?.let { it.offset + it.size + layout.afterContentPadding - layout.viewportEndOffset } ?: 0
                // Under §5.8 64ms smooth auto-follow, intermediate frames smoothly chase positive overflow
                // with zero overshoot (overflow >= -1) and converge cleanly to atTail() after each update.
                if (last?.key == "conversation-tail" && overflow < -2) overshot.incrementAndGet()
                maximumOverflow.updateAndGet { maxOf(it, overflow) }
            }
            main { nativeRoot.viewTreeObserver.addOnDrawListener(observer) }
            try {
                repeat(24) { step ->
                    val marker = "新增第 $step 行：回复持续生成，保持底部稳定。"
                    // Under §5.7 B-2 1-cluster trailing lookahead while streaming=true, the final non-LF
                    // punctuation ('。') stays held back until the next newline or finalization.
                    val expectedVisible = marker.dropLast(1)
                    val next = body.value + "\n" + marker
                    main { body.value = next }
                    waitFor("Growing reply smoothly converges at its measured tail") {
                        var measured = false
                        main { measured = original.text.contains(expectedVisible) && original.layout?.let { it.height <= original.height } == true }
                        measured && atTail() && drawnText.get().contains(expectedVisible)
                    }
                    assertSame("Streaming must not recreate the native reply", original, nativeReply())
                }
                assertTrue("Each streaming update reaches an Android draw", draws.get() >= 24)
                assertEquals("A streaming draw must retain the visible reply", 0, missing.get())
                assertEquals("Smooth follow must never overshoot past tail; maximum overflow=${maximumOverflow.get()}px", 0, overshot.get())
                SystemClock.sleep(160)
                screenshot("streaming-chat-stable-tail.png")
            } finally {
                main { nativeRoot.viewTreeObserver.removeOnDrawListener(observer) }
            }
            main { following.value = false; scope.launch { list.scrollToItem(9, 11) } }
            waitFor("Reader can inspect earlier messages") { list.firstVisibleItemIndex == 9 && list.firstVisibleItemScrollOffset == 11 }
            main { body.value += "\n后台继续生成。" }
            SystemClock.sleep(160)
            assertEquals(9, list.firstVisibleItemIndex)
            assertEquals(11, list.firstVisibleItemScrollOffset)
            main { following.value = true }
            waitFor("Explicit return to latest resumes following", ::atTail)
            main { body.value = "STREAM **完成**"; streaming.value = false; feedback.value = false }
            waitFor("Completion and reply shrink settle at the tail") { atTail() && nativeReply()?.text?.toString() == "STREAM 完成" }
            assertEquals("STREAM 完成", nativeReply()?.text?.toString())
        }
    }

    @Test fun composerStopsActiveWorkAndKeepsTheNormalSendActionWhenIdle() {
        val working = androidx.compose.runtime.mutableStateOf(false)
        val hasInput = androidx.compose.runtime.mutableStateOf(false)
        val ready = androidx.compose.runtime.mutableStateOf(false)
        val interrupting = androidx.compose.runtime.mutableStateOf(false)
        val sends = java.util.concurrent.atomic.AtomicInteger()
        val stops = java.util.concurrent.atomic.AtomicInteger()
        val send = test.targetContext.getString(R.string.send_prompt)
        val stop = test.targetContext.getString(R.string.interrupt_agent)
        fun button(description: String) = actionNode(requireNotNull(find(description=description)), AccessibilityNodeInfo.ACTION_CLICK)
        fun actionFill(description: String): Int {
            val area = bounds(description)
            val bitmap = test.uiAutomation.takeScreenshot()
            return try {
                // Inside the 36 dp disc but outside the 22 dp icon.
                bitmap.getPixel(area.centerX(), area.centerY() - (14 * test.targetContext.resources.displayMetrics.density).toInt())
            } finally { bitmap.recycle() }
        }
        fun unavailable(description: String): Boolean {
            var node=find(description=description) ?: return false
            while(true) {
                if(!node.isEnabled)return true
                node=node.parent ?: return false
            }
        }
        overlay({
            Box(Modifier.fillMaxSize(),contentAlignment=androidx.compose.ui.Alignment.BottomCenter) {
                Row(Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal=16.dp,vertical=32.dp),verticalAlignment=androidx.compose.ui.Alignment.CenterVertically) {
                    ChatDraftField(if(hasInput.value)"追加指令" else "",{},Modifier.weight(1f),enabled=ready.value)
                    ComposerActionButton(working.value,hasInput.value,ready.value,ready.value,false,interrupting.value,{sends.incrementAndGet()},{stops.incrementAndGet()})
                }
            }
        }) {
            waitFor("Initialization shows a normal disabled send action"){find(description=send)!=null}
            assertTrue(unavailable(send))
            assertNull(find(description=stop))
            screenshot("composer-initializing-send.png")
            main { ready.value=true }
            waitFor("Idle empty input retains send"){find(description=send)!=null}
            assertTrue(unavailable(send))
            assertNotEquals(KiteColors.Action.toArgb(), actionFill(send))
            screenshot("composer-idle-send.png")
            main { working.value=true }
            waitFor("Active empty input offers interruption"){find(description=stop)!=null}
            assertTrue(button(stop).isEnabled)
            assertNotEquals(KiteColors.Action.toArgb(), actionFill(stop))
            assertTrue(button(stop).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Stop invokes only the interrupt callback"){stops.get()==1}
            assertEquals(0,sends.get())
            screenshot("composer-working-stop.png")
            main { interrupting.value=true }
            waitFor("In-flight interruption is disabled"){unavailable(stop)}
            gesture(bounds(stop),0f)
            assertEquals("A real duplicate tap cannot resubmit interruption",1,stops.get())
            main { interrupting.value=false; hasInput.value=true }
            waitFor("Drafts can still send follow-up instructions during work"){find(description=send)!=null}
            waitFor("The enabled send frame uses the action color") { actionFill(send) == KiteColors.Action.toArgb() }
            assertTrue(button(send).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Follow-up submits once"){sends.get()==1}
            assertEquals(1,stops.get())
            main { working.value=false; hasInput.value=false }
            waitFor("Completion restores the disabled empty send action"){unavailable(send)}
            assertNull(find(description=stop))
        }
    }

    @Test fun deletionNamesTheSessionAndRequiresAnExplicitChoice() {
        val deletes=java.util.concurrent.atomic.AtomicInteger()
        val dismisses=java.util.concurrent.atomic.AtomicInteger()
        overlay({
            DeleteSessionDialog(
                title = "待删除的会话",
                hostName = "deletion-host.example",
                enabled = true,
                deleting = false,
                failure = null,
                onDelete = { deletes.incrementAndGet() },
                onDismiss = { dismisses.incrementAndGet() },
            )
        }) {
            waitFor("Deletion identifies the session"){find(text="待删除的会话")!=null}
            assertNotNull(find(text = "deletion-host.example"))
            assertNotNull(find(text="立即停止"))
            assertNotNull(find(text="释放资源"))
            assertEquals(0,deletes.get())
            assertTrue(actionNode(requireNotNull(find(text=test.targetContext.getString(R.string.cancel))),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Cancel only dismisses"){dismisses.get()==1}
            assertEquals(0,deletes.get())
        }
    }

    @Test fun deletionKeepsItsDialogWhileWorkingAndOffersRetryOnFailure() {
        val context = test.targetContext
        val title = "指定会话"
        val host = "deletion-host.example"
        val failure = "Remote session catalog update failed"
        val cancel = context.getString(R.string.cancel)
        val confirm = context.getString(R.string.delete_session)
        val progress = context.getString(R.string.delete_session_in_progress)
        val retry = context.getString(R.string.retry)
        val deleting = androidx.compose.runtime.mutableStateOf(false)
        val error = androidx.compose.runtime.mutableStateOf<String?>(null)
        val deletes = java.util.concurrent.atomic.AtomicInteger()
        val dismisses = java.util.concurrent.atomic.AtomicInteger()
        val click = AccessibilityNodeInfo.ACTION_CLICK

        fun availableButton(label: String): AccessibilityNodeInfo {
            val labelNode = requireNotNull(find(text = label) { node ->
                generateSequence(node) { it.parent }.any { candidate ->
                    candidate.isEnabled && candidate.actionList.any { it.id == click }
                }
            }) { "No enabled dialog action with text $label" }
            return actionNode(labelNode, click)
        }

        fun disabledButtonLabel(label: String): AccessibilityNodeInfo {
            val labelNode = requireNotNull(find(text = label)) { "No dialog action with text $label" }
            assertTrue("Expected $label to be disabled", generateSequence(labelNode) { it.parent }.any { !it.isEnabled })
            return labelNode
        }

        overlay({
            DeleteSessionDialog(
                title = title,
                hostName = host,
                enabled = true,
                deleting = deleting.value,
                failure = error.value,
                onDelete = {
                    deletes.incrementAndGet()
                    error.value = null
                    deleting.value = true
                },
                onDismiss = { dismisses.incrementAndGet() },
            )
        }) {
            waitFor("The confirmation names the session and host") { find(text = title) != null && find(text = host) != null }
            assertTrue(availableButton(confirm).performAction(click))
            waitFor("The same dialog shows deletion progress") { find(text = progress) != null }
            assertNotNull(find(text = title))
            assertNotNull(find(text = host))
            val progressLabel = disabledButtonLabel(progress)
            disabledButtonLabel(cancel)

            // The progress indicator keeps scheduling frames, so wait only for input dispatch.
            val progressBounds = Rect().also(progressLabel::getBoundsInScreen)
            val tapTime = SystemClock.uptimeMillis()
            for (action in listOf(MotionEvent.ACTION_DOWN, MotionEvent.ACTION_UP)) {
                val event = MotionEvent.obtain(
                    tapTime, SystemClock.uptimeMillis(), action, progressBounds.exactCenterX(), progressBounds.exactCenterY(), 0,
                ).apply { source = InputDevice.SOURCE_TOUCHSCREEN }
                try {
                    assertTrue(test.uiAutomation.injectInputEvent(event, true))
                } finally {
                    event.recycle()
                }
            }
            val backTime = SystemClock.uptimeMillis()
            for (action in listOf(KeyEvent.ACTION_DOWN, KeyEvent.ACTION_UP)) {
                val event = KeyEvent(
                    backTime, SystemClock.uptimeMillis(), action, KeyEvent.KEYCODE_BACK, 0, 0,
                    KeyCharacterMap.VIRTUAL_KEYBOARD, 0, KeyEvent.FLAG_FROM_SYSTEM, InputDevice.SOURCE_KEYBOARD,
                )
                assertTrue(test.uiAutomation.injectInputEvent(event, true))
            }
            assertNotNull(find(text = progress))
            assertEquals(1, deletes.get())
            assertEquals(0, dismisses.get())

            main { deleting.value = false; error.value = failure }
            waitFor("The failed request shows its reason in the confirmation") { find(text = failure) != null }
            assertNotNull(find(text = title))
            assertNotNull(find(text = host))
            assertTrue(availableButton(cancel).isEnabled)
            assertTrue(availableButton(retry).performAction(click))
            waitFor("Retry starts one more request and clears the previous failure") {
                find(text = progress) != null && find(text = failure) == null
            }
            assertEquals(2, deletes.get())
            assertEquals(0, dismisses.get())
        }
    }

    @Test fun archivedReleaseUsesOneActionAndShowsProgressAndResult() {
        val calls = java.util.concurrent.atomic.AtomicInteger()
        overlay({ArchivedReleaseControls(true,false,null){calls.incrementAndGet()}}) {
            waitFor("Archive release action appears"){find(text="释放后台进程")!=null}
            assertTrue(actionNode(requireNotNull(find(text="释放后台进程")),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Release action submitted once"){calls.get()==1}
            screenshot("archived-release-action.png")
        }
        overlay({ArchivedReleaseControls(true,true,null){calls.incrementAndGet()}}) {
            waitFor("Release progress appears"){find(text="正在释放")!=null}
            screenshot("archived-release-progress.png")
        }
        val result=test.targetContext.getString(R.string.archived_release_result,3,1,0)
        overlay({ArchivedReleaseControls(false,false,result){calls.incrementAndGet()}}) {
            waitFor("Release result preserves session history"){find(text="已释放 3 个会话后台")!=null}
            assertNotNull(find(text="会话记录已保留"))
            screenshot("archived-release-result.png")
        }
    }

    @Test fun verifiedDshIsSelectableAndUnavailableProvidersAreAbsent() {
        val selected=java.util.concurrent.atomic.AtomicReference("")
        val dsh=ProviderInfo("dsh",true,true,true,false,false,false,false,true)
        val ply=dsh.copy(id="ply")
        overlay({HarnessChoices(listOf(dsh,ply),"dsh",selected::set)}) {
            waitFor("Verified DSH and Ply appear as radio list"){find(text="DSH")!=null && find(text="Ply")!=null}
            assertNull(find(text="Codex"));assertNull(find(text="Claude"))
            screenshot("verified-harness-dropdown.png")
            assertTrue(actionNode(requireNotNull(find(text="Ply")),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Stable provider ID submitted"){selected.get()=="ply"}
            screenshot("dsh-verified-provider.png")
        }
        overlay({HarnessChoices(emptyList(),"dsh",selected::set)}) {
            waitFor("Empty host catalogue"){find(text="当前主机没有可用的智能体")!=null}
            assertNull(find(text="DSH"));assertNull(find(text="Ply"))
            screenshot("dsh-unavailable-hidden.png")
        }
    }

    @Test fun harnessModelsAndEffortsUseNativeChoices() {
        val nativeModels=listOf(
            ChatModelInfo("flash","Flash","",listOf("off","low","high","max"),"high",listOf("text","image")),
            ChatModelInfo("plain","Plain","",emptyList(),"",listOf("text")))
        val current=androidx.compose.runtime.mutableStateOf(ComposerInfo(true,false,"",nativeModels,"flash","high",emptyList(),usage(),SkillDraftInfo(emptyList(),emptyList(),true,false,""),emptyList()))
        val selected=java.util.concurrent.atomic.AtomicReference("")
        overlay({HarnessModelChoices(current.value,true, selectSpeed = {}) {model,effort->selected.set("$model:$effort");current.value=current.value.copy(model=model,effort=effort)}}) {
            waitFor("Native Flash and effort available"){find(text="Flash")!=null&&find(text="深入思考")!=null}
            assertTrue(actionNode(requireNotNull(find(text="深入思考")),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Native maximum effort is offered"){find(text="最大思考")!=null}
            screenshot("harness-native-effort-menu.png")
            assertTrue(actionNode(requireNotNull(find(text="最大思考")),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Exact native effort submitted"){selected.get()=="flash:max"}
            waitFor("Model selector returns after effort menu closes"){find(text="Flash")!=null}
            assertTrue(actionNode(requireNotNull(find(text="Flash")),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Native model dropdown"){find(text="Plain")!=null}
            assertTrue(actionNode(requireNotNull(find(text="Plain")),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Non-reasoning model has empty native effort"){selected.get()=="plain:"}
            waitFor("Effort menu closes for non-reasoning model"){find(text="Plain")!=null&&find(text="最大思考")==null}
            assertNull(find(text="深入思考"))
            screenshot("harness-model-without-effort.png")
        }
    }

    @Test fun modelNameHasItsOwnRowWhenEffortAndSpeedAreAvailable() {
        val model = ChatModelInfo("astra", "GPT-6.3 Astra", "", listOf("high", "max"), "high", listOf("text"))
        val longModel = model.copy(model = "long", name = "Qwen3-Coder-480B-A35B-Instruct")
        val speed = SessionSettingInfo("service_tier", "Speed", "default", listOf(SettingChoiceInfo("default", "Standard")))
        val composer = androidx.compose.runtime.mutableStateOf(ComposerInfo(
            true, false, "", listOf(model, longModel), model.model, "max", emptyList(), usage(),
            SkillDraftInfo(emptyList(), emptyList(), true, false, ""), listOf(speed),
        ))
        val permissions = listOf(
            SessionSettingInfo("approval_policy", "Approval", "never", listOf(SettingChoiceInfo("never", "Never"))),
            SessionSettingInfo("sandbox_mode", "Access", "danger-full-access", listOf(SettingChoiceInfo("danger-full-access", "Full"))),
        )
        overlay({
            ModelSettingsDialog(onClose = {}) {
                HarnessModelChoices(composer.value, true, selectSpeed = {}) { id, effort ->
                    composer.value = composer.value.copy(model = id, effort = effort)
                }
                SessionPermissionControls(permissions, true) { _, _ -> }
                AccountUsageAccess(composer.value.usage) {}
            }
        }) {
            waitFor("Model, reasoning and speed") {
                find(text = model.name) != null &&
                    find(text = longModel.name) != null &&
                    find(text = "最大思考") != null &&
                    find(text = "速度") != null &&
                    find(text = "标准") != null
            }
            val settingsWindow = requireNotNull(find(text = model.name)).windowId
            fun setting(label: String) = find(text = label) { it.windowId == settingsWindow }
            fun rect(label: String) = Rect().also {
                requireNotNull(setting(label)) { "Missing model setting: $label" }.getBoundsInScreen(it)
            }
            fun choose(label: String) {
                val option = actionNode(requireNotNull(setting(label)), AccessibilityNodeInfo.ACTION_CLICK)
                assertTrue(option.performAction(AccessibilityNodeInfo.ACTION_CLICK))
            }
            assertEquals(model.name, requireNotNull(setting(model.name)).text.toString())
            val singleLineHeight = rect(model.name).height()
            screenshot("model-settings.png")
            choose(longModel.name)
            waitFor("Long model selected and controls stay visible in the native sheet") {
                composer.value.model == longModel.model &&
                    test.uiAutomation.rootInActiveWindow?.windowId == settingsWindow &&
                    listOf(longModel.name, "最大思考", "标准").all { setting(it) != null }
            }
            val modelBounds = rect(longModel.name)
            val effort = rect("最大思考")
            val speedChoice = rect("标准")
            assertTrue("Long model row keeps readable height (model=${modelBounds.height()} single=$singleLineHeight)", modelBounds.height() >= singleLineHeight)
            assertTrue("The model list precedes both reasoning and speed sections", modelBounds.bottom <= minOf(effort.top, speedChoice.top))
            screenshot("model-settings-long-name.png")
        }
    }

    @Test fun openModelMenuKeepsItsWindowAndBoundsWhileChatUpdates() {
        assumeTrue(Build.VERSION.SDK_INT >= 29)
        val models = (1..24).map { ChatModelInfo("owned-$it", "Owned model $it", "", emptyList(), "", listOf("text")) }
        val composer = androidx.compose.runtime.mutableStateOf(ComposerInfo(true, false, "", models, "owned-1", "",
            emptyList(), usage(), SkillDraftInfo(emptyList(), emptyList(), true, false, ""), emptyList()))
        val body = androidx.compose.runtime.mutableStateOf((1..24).joinToString("\n\n") { "Owned streaming line $it" })
        val selected = java.util.concurrent.atomic.AtomicReference("")
        val sheetOpen = androidx.compose.runtime.mutableStateOf(false)
        overlay({
            val list = rememberLazyListState()
            ChatTailFollow(list, "owned-menu-updates") { true }
            Column(Modifier.fillMaxSize().safeDrawingPadding()) {
                androidx.compose.material3.TextButton(onClick = { sheetOpen.value = true }) {
                    androidx.compose.material3.Text("Open model sheet")
                }
                LazyColumn(Modifier.weight(1f).fillMaxWidth(), state = list) {
                    item(key = "reply") { MarkdownMessage(body.value, streaming = true) }
                    item(key = "conversation-tail") { Spacer(Modifier.height(8.dp)) }
                }
            }
            if (sheetOpen.value) {
                ModelSettingsDialog(onClose = { sheetOpen.value = false }) {
                    HarnessModelChoices(composer.value, true, selectSpeed = {}) { model, _ -> selected.set(model) }
                }
            }
        }) {
            waitFor("Model sheet trigger visible") { find(text = "Open model sheet") != null }
            lateinit var baseWindow: View
            main { baseWindow = android.view.inspector.WindowInspector.getGlobalWindowViews().first() }
            assertTrue(actionNode(requireNotNull(find(text = "Open model sheet")), AccessibilityNodeInfo.ACTION_CLICK)
                .performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Native model sheet opens with >8-model search and radio list") {
                find(text = "Owned model 1") != null && find(text = "Owned model 2") != null
            }
            fun sheetWindow() = android.view.inspector.WindowInspector.getGlobalWindowViews()
                .lastOrNull { it !== baseWindow && it.isShown }
            lateinit var window: View
            val bounds = Rect()
            main { window = requireNotNull(sheetWindow()); window.getGlobalVisibleRect(bounds) }
            val moved = java.util.concurrent.atomic.AtomicInteger()
            val draws = java.util.concurrent.atomic.AtomicInteger()
            val observer = android.view.ViewTreeObserver.OnDrawListener {
                draws.incrementAndGet()
                val current = Rect()
                window.getGlobalVisibleRect(current)
                if (sheetWindow() !== window || !window.isShown || current != bounds) moved.incrementAndGet()
            }
            main { window.viewTreeObserver.addOnDrawListener(observer) }
            try {
                repeat(24) { step ->
                    main {
                        body.value += "\n\nOwned update $step"
                        composer.value = composer.value.copy(details = "Owned telemetry $step")
                        window.invalidate()
                    }
                    test.waitForIdleSync(); SystemClock.sleep(40)
                    assertNotNull("Updates retain the open sheet", find(text = "Owned model 2"))
                }
                assertTrue("The open sheet is drawn during updates", draws.get() >= 24)
                assertEquals("Chat updates must preserve the sheet window identity and pixel bounds", 0, moved.get())
                screenshot("dropdown-during-chat-updates.png")
                assertTrue(actionNode(requireNotNull(find(text = "Owned model 2")), AccessibilityNodeInfo.ACTION_CLICK)
                    .performAction(AccessibilityNodeInfo.ACTION_CLICK))
                waitFor("The native sheet selects the tapped model") { selected.get() == "owned-2" }
            } finally {
                main { if (window.viewTreeObserver.isAlive) window.viewTreeObserver.removeOnDrawListener(observer) }
            }
        }
    }

    @Test fun permissionMenuSurvivesSettingsInsertedBeforeItsAnchor() {
        val existing = SessionSettingInfo("owned-existing", "Owned existing setting", "selected", listOf(
            SettingChoiceInfo("selected", "Owned selected option"),
            SettingChoiceInfo("alternative", "Owned alternative option"),
        ))
        val inserted = existing.copy(id = "owned-inserted", name = "Owned inserted setting",
            options = listOf(SettingChoiceInfo("selected", "Owned inserted option")))
        val settings = androidx.compose.runtime.mutableStateOf(listOf(existing))
        val selected = java.util.concurrent.atomic.AtomicReference("")
        overlay({ SessionPermissionControls(settings.value, true) { id, value -> selected.set("$id:$value") } }) {
            waitFor("The existing setting is visible") { find(text = "Owned selected option") != null }
            assertTrue(actionNode(requireNotNull(find(text = "Owned selected option")), AccessibilityNodeInfo.ACTION_CLICK)
                .performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("The permission menu opens") { find(text = "Owned alternative option") != null }
            main { settings.value = listOf(inserted, existing) }
            test.waitForIdleSync(); SystemClock.sleep(200)
            assertNotNull("Refreshing the catalogue must retain the open setting menu", find(text = "Owned alternative option"))
            assertTrue(actionNode(requireNotNull(find(text = "Owned alternative option")), AccessibilityNodeInfo.ACTION_CLICK)
                .performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Selection stays attached to the original setting") { selected.get() == "owned-existing:alternative" }
        }
    }

    @OptIn(ExperimentalFoundationApi::class)
    @Test fun reversingChatScrollKeepsShortReplyAndNextToolVisible() {
        val density = test.targetContext.resources.displayMetrics.density
        lateinit var list: LazyListState
        lateinit var scope: CoroutineScope
        val chat = Rect()
        fun reply(id: String, text: String) =
            ItemInfo(id, ItemRole.ASSISTANT, listOf(BlockInfo.Text(text)), true, null)
        val tool = ToolInfo(ActivityKind.RUN, "检查本地文件", null, null, 0u, null, ToolPhase.COMPLETED, null, null, 0u, false, "exec", "{}", "ok", true, false, false)
        val entries = chatEntries(listOf(
            reply("long", "较长的准备工作。\n\n".repeat(20)),
            reply("middle", "检查进度。\n\n".repeat(26)),
            reply("short", "检查完成。"),
            ItemInfo("call", ItemRole.TOOL, listOf(BlockInfo.Tool(tool)), false, null),
            reply("end", "下一条消息。\n\n".repeat(7)),
        ))
        overlay({
            list = rememberLazyListState(
                cacheWindow = ChatHistoryCacheWindow,
                initialFirstVisibleItemIndex = 1,
                initialFirstVisibleItemScrollOffset = (220 * density).toInt(),
            )
            scope = rememberCoroutineScope()
            LazyColumn(
                modifier = Modifier.safeDrawingPadding().padding(8.dp).width(320.dp).height(380.dp)
                    .onGloballyPositioned {
                        val pos = it.positionOnScreen()
                        chat.set(pos.x.toInt(), pos.y.toInt(), pos.x.toInt() + it.size.width, pos.y.toInt() + it.size.height)
                    },
                state = list,
            ) {
                items(entries, key = { it.key }, contentType = { if (it is ChatEntry.Work) "work" else "item" }) { entry ->
                    // Keep the direction change inside the middle row at every display density.
                    Box(if (entry.key == "message:middle") Modifier.height(1000.dp) else Modifier) {
                        ChatEntryContent(entry) { _, _ -> }
                    }
                }
            }
        }) {
            // Scroll towards the long reply, reverse before it appears, then reveal the short
            // reply. Leave idle frames between movements for any queued premeasurement to run.
            for (delta in listOf(-20, 100, 520)) {
                runBlocking { scope.launch { list.scrollBy(delta * density) }.join() }
                SystemClock.sleep(180)
            }
            val visible = list.layoutInfo.visibleItemsInfo
            val short = visible.single { it.key == "message:short" }
            assertTrue(
                "One line inherited the offscreen reply's height: ${short.size}",
                short.size in 1..(90 * density).toInt(),
            )
            val card = visible.single { it.key == "work:call" }
            val screen = test.uiAutomation.takeScreenshot()
            try {
                for (row in listOf(short, card)) {
                    val pixels = IntArray(chat.width() * row.size)
                    screen.getPixels(pixels, 0, chat.width(), chat.left, chat.top + row.offset, chat.width(), row.size)
                    assertTrue("Blank row ${row.key}", pixels.any { android.graphics.Color.red(it) > 160 })
                }
            } finally {
                screen.recycle()
            }
        }
    }

    @Test fun wideTableOpensScrollableViewerWithoutLosingOtherMarkdown() {
        val content = """
            ## 执行结果
            下表汇总各环境的检查结果。

            | 服务 | 环境 | 检查状态 | 总耗时 | 负责人 | 备注 |
            | --- | :---: | --- | ---: | --- | --- |
        """.trimIndent() + (1..40).joinToString("") {
            "\n| 服务 $it | STG | **检查通过** | ${it * 2} ms | Reviewer | 左\\|右 $it |"
        } + "\n\n以上共 40 项。\n\n" + "```\n| literal | code | stays | intact |\n```"
        fun click(node: AccessibilityNodeInfo?) {
            assertTrue(actionNode(requireNotNull(node), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
        }
        overlay({
            Column(Modifier.safeDrawingPadding().padding(12.dp)) { MarkdownMessage(content) }
        }) {
            waitFor("Table preview preserves surrounding prose and fenced code") {
                find(text = "执行结果") != null && find(text = "以上共 40 项") != null &&
                    find(text = "literal | code") != null && find(text = "40 行 · 6 列") != null
            }
            screenshot("chat-table-preview.png")
            click(find(text = "查看完整表格"))
            waitFor("The table opens as a dialog with readable cells") {
                find(text = "服务 1") != null && find(text = "检查通过") != null && find(description = "关闭") != null
            }
            SystemClock.sleep(350)
            screenshot("chat-table-viewer.png")
            val header = requireNotNull(find(text = "服务"))
            val headerTop = Rect().also(header::getBoundsInScreen).top
            val display = test.targetContext.resources.displayMetrics
            val area = Rect(0, headerTop + 100, display.widthPixels, display.heightPixels - 100)
            repeat(8) {
                if (find(text = "服务 40") == null) gesture(area, -area.height() * .68f)
            }
            waitFor("Last body row visible") { find(text = "服务 40") != null }
            assertEquals("Header stays pinned", headerTop, Rect().also(requireNotNull(find(text = "服务"))::getBoundsInScreen).top)
            if (find(text = "左|右 40") == null) {
                val down = SystemClock.uptimeMillis()
                fun send(action: Int, x: Float) {
                    val event = MotionEvent.obtain(down, SystemClock.uptimeMillis(), action, x, area.exactCenterY(), 0)
                    event.source = InputDevice.SOURCE_TOUCHSCREEN
                    try { assertTrue(test.uiAutomation.injectInputEvent(event, true)) } finally { event.recycle() }
                }
                send(MotionEvent.ACTION_DOWN, area.width() * .92f)
                for (i in 1..10) send(MotionEvent.ACTION_MOVE, area.width() * (.92f - .085f * i))
                send(MotionEvent.ACTION_UP, area.width() * .07f)
            }
            waitFor("Last column and its header stay aligned") { find(text = "左|右 40") != null && find(text = "备注") != null }
            if (display.widthPixels / display.density >= 300f) {
                assertNotNull("First column remains available next to the last", find(text = "服务 40"))
            }
            screenshot("chat-table-end.png")
            click(find(description = "关闭"))
            waitFor("Returns to the same chat preview") { find(text = "查看完整表格") != null }
        }
    }

    @OptIn(ExperimentalFoundationApi::class)
    @Test fun scrollingBackToATableShowsEveryCellWithoutTapping() {
        lateinit var list: LazyListState
        lateinit var scope: CoroutineScope
        val bounds = Rect()
        val table = "| 模式 | 输入 | 画面 |\n| --- | --- | --- |\n| 只看 | 缩放 | 原图 |\n| 操作 | 点击 | 放大 |"
        val longReply = "明细\n\n$table" + (1..30).joinToString("") { "\n| $it | 多行内容需要换行 | 已完成 |" }
        overlay({
            list = rememberLazyListState(cacheWindow = ChatHistoryCacheWindow)
            scope = rememberCoroutineScope()
            LazyColumn(Modifier.safeDrawingPadding().padding(12.dp).width(310.dp).height(320.dp), state = list) {
                items(40, key = { it }, contentType = { "item" }) { index ->
                    val text = when {
                        index == 15 -> longReply
                        index % 3 == 0 -> table
                        else -> "历史消息 $index"
                    }
                    MarkdownMessage(text, Modifier.onGloballyPositioned {
                        if (index == 0) {
                            val pos = it.positionOnScreen()
                            bounds.set(pos.x.toInt(), pos.y.toInt(), pos.x.toInt() + it.size.width, pos.y.toInt() + it.size.height)
                        }
                    })
                }
            }
        }) {
            val area = Rect()
            for (index in listOf(0, 15, 0, 30, 18, 0)) {
                main { scope.launch { list.scrollToItem(index) } }
                waitFor("Position the chat without tapping a message") {
                    !list.isScrollInProgress && list.firstVisibleItemIndex == index && list.firstVisibleItemScrollOffset == 0
                }
                if (index == 15) {
                    // Fling through a reply taller than the viewport, then reverse direction.
                    gesture(area, -area.height() * .75f, fling = true)
                    waitFor("The long table scrolls off the top") {
                        list.firstVisibleItemIndex > index || list.firstVisibleItemScrollOffset > 0
                    }
                    gesture(area, area.height() * .75f, fling = true)
                    waitFor("The reverse fling settles") { !list.isScrollInProgress }
                }
                if (index != 0) continue
                // The list state can already point at item 0 while the display still shows the fling.
                test.uiAutomation.waitForIdle(200, 4000)
                test.waitForIdleSync()
                main { area.set(bounds) }
                assertFalse("A table-only message must occupy space", area.isEmpty)
                val screen = test.uiAutomation.takeScreenshot()
                try {
                    // Look for light glyphs in each dark cell, not just a populated text buffer.
                    val w = area.width() / 3
                    val h = area.height() / 3
                    val pixels = IntArray(w * h)
                    for (row in 0..2) for (col in 0..2) {
                        screen.getPixels(pixels, 0, w, area.left + col * w, area.top + row * h, w, h)
                        assertTrue("Missing text in cell ($row, $col)", pixels.any { android.graphics.Color.red(it) > 160 })
                    }
                } finally {
                    File(test.targetContext.getExternalFilesDir(null), "markdown-table-return.png").outputStream().use {
                        screen.compress(Bitmap.CompressFormat.PNG, 100, it)
                    }
                    screen.recycle()
                }
            }
        }
    }

    @OptIn(ExperimentalFoundationApi::class)
    @Test fun scrollingMarkdownReusesNativeTextViews() {
        lateinit var list: LazyListState
        lateinit var scope: CoroutineScope
        lateinit var nativeRoot: View
        val views = java.util.Collections.newSetFromMap(java.util.IdentityHashMap<MarkdownTextView, Boolean>())
        fun collect(view: View) {
            if (view is MarkdownTextView && view.text.startsWith("Owned recycled row")) views.add(view)
            if (view is android.view.ViewGroup) for (index in 0 until view.childCount) collect(view.getChildAt(index))
        }
        overlay({
            nativeRoot = androidx.compose.ui.platform.LocalView.current
            list = rememberLazyListState(cacheWindow = ChatHistoryCacheWindow)
            scope = rememberCoroutineScope()
            LazyColumn(Modifier.fillMaxWidth().height(240.dp), state = list) {
                items(48, key = { "recycled-$it" }, contentType = { "markdown" }) { index ->
                    MarkdownMessage("Owned recycled row $index", Modifier.fillMaxWidth().height(56.dp))
                }
            }
        }) {
            for (index in listOf(0, 4, 8, 12, 16, 20, 24, 28, 32, 36, 0)) {
                main { scope.launch { list.scrollToItem(index) } }
                waitFor("The requested local history is positioned") { list.firstVisibleItemIndex == index }
                test.waitForIdleSync(); SystemClock.sleep(40)
                main { collect(nativeRoot) }
            }
            assertTrue("All visible messages were rendered", views.size >= 4)
            File(test.targetContext.getExternalFilesDir(null), "markdown-reuse-validation.json").writeText("""{"uniqueViews":${views.size},"scrollPositions":11,"records":48}""")
            assertTrue("Scrolling must reuse a bounded pool of native Markdown views; allocated=${views.size}", views.size <= 16)
        }
    }

    @Test fun codexSpeedMenuUsesOnlyAvailableTiers() {
        val models = listOf(
            ChatModelInfo("fast", "Fast model", "", emptyList(), "", listOf("text")),
            ChatModelInfo("plain", "Plain model", "", emptyList(), "", listOf("text")),
        )
        val speed = SessionSettingInfo("service_tier", "Speed", "default", listOf(
            SettingChoiceInfo("default", "Standard"), SettingChoiceInfo("priority", "Fast"),
        ))
        val current = androidx.compose.runtime.mutableStateOf(ComposerInfo(
            true, false, "", models, "fast", "", emptyList(), usage(),
            SkillDraftInfo(emptyList(), emptyList(), true, false, ""), listOf(speed),
        ))
        val selected = java.util.concurrent.atomic.AtomicReference("")
        overlay({
            HarnessModelChoices(current.value, true, selectSpeed = { tier ->
                selected.set(tier)
                current.value = current.value.copy(settings = listOf(speed.copy(currentValue = tier)))
            }) { model, effort ->
                current.value = current.value.copy(model = model, effort = effort, settings = emptyList())
            }
        }) {
            waitFor("Standard speed appears") { find(text = "速度 · 标准") != null }
            assertTrue(actionNode(requireNotNull(find(text = "速度 · 标准")), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Fast is offered") { find(text = "快速") != null }
            assertNull(find(text = "极速"))
            assertTrue(actionNode(requireNotNull(find(text = "快速")), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("The selected native tier value reaches the composer") { selected.get() == "priority" && find(text = "速度 · 快速") != null }
            assertTrue(actionNode(requireNotNull(find(text = "Fast model")), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Plain model is offered") { find(text = "Plain model") != null }
            assertTrue(actionNode(requireNotNull(find(text = "Plain model")), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("The unsupported speed selector disappears") { find(text = "Plain model") != null && find(text = "速度 · 快速") == null }
        }
    }

    @Test fun verifiedAntigravityShowsItsNameAndSubmitsItsProviderId() {
        val selected = java.util.concurrent.atomic.AtomicReference("")
        val codex = ProviderInfo("codex", true, true, true, true, true, true, true, true)
        val antigravity = ProviderInfo("antigravity", true, true, true, false, false, false, false, true)
        overlay({ HarnessChoices(listOf(codex), "codex", selected::set) }) {
            waitFor("Codex appears") { find(text = "Codex") != null }
            assertNull(find(text = "Antigravity"))
        }
        overlay({ HarnessChoices(listOf(codex, antigravity), "codex", selected::set) }) {
            waitFor("Codex and Antigravity appear in the inline radio catalogue") {
                find(text = "Codex") != null && find(text = "Antigravity") != null
            }
            val option = requireNotNull(find(text = "Antigravity"))
            assertTrue(actionNode(option, AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Antigravity's provider ID is submitted") { selected.get() == "antigravity" }
        }
    }

    @Test fun verifiedPiShowsItsNameAndSubmitsItsProviderId() {
        val selected = java.util.concurrent.atomic.AtomicReference("")
        val codex = ProviderInfo("codex", true, true, true, true, true, true, true, true)
        val pi = ProviderInfo("pi", true, true, true, true, false, false, false, true)
        overlay({ HarnessChoices(listOf(codex), "codex", selected::set) }) {
            waitFor("Codex appears") { find(text = "Codex") != null }
            assertNull(find(text = "Pi"))
        }
        overlay({ HarnessChoices(listOf(codex, pi), "codex", selected::set) }) {
            waitFor("Codex and Pi appear in the inline radio catalogue") {
                find(text = "Codex") != null && find(text = "Pi") != null
            }
            val option = requireNotNull(find(text = "Pi"))
            assertTrue(actionNode(option, AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Pi's provider ID is submitted") { selected.get() == "pi" }
        }
    }

    @Test fun approvalShowsActualOperationAndSendsOneExplicitChoice() {
        val selected=java.util.concurrent.atomic.AtomicInteger(-1)
        val approval=ApprovalInfo("owned-approval","",null,"df -h\nfree -h","/home/owned",listOf(ApprovalChoice("Yes"),ApprovalChoice("No")),"bash",emptyList())
        overlay({Box(Modifier.padding(16.dp)){ApprovalCard(approval,true,selected::set)}}) {
            waitFor("Readable operation"){find(text="运行命令")!=null&&find(text="df -h")!=null}
            assertNotNull(find(text="free -h"));assertNotNull(find(text="工作目录：/home/owned"));assertNotNull(find(text="允许一次"))
            assertNull(find(text="{\"command\""));screenshot("readable-command-approval.png")
            assertTrue(actionNode(requireNotNull(find(text="允许一次")),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Exact allow choice"){selected.get()==0}
        }
        val file=approval.copy(command=null,operation="read",details=listOf(ApprovalDetailInfo("path","/home/owned/note.txt")))
        overlay({Box(Modifier.padding(16.dp)){ApprovalCard(file,true,selected::set)}}) {
            waitFor("File approval"){find(text="读取文件")!=null&&find(text="/home/owned/note.txt")!=null}
            screenshot("readable-file-approval.png")
            assertTrue(actionNode(requireNotNull(find(text="拒绝")),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Exact reject choice"){selected.get()==1}
        }
    }

    @Test fun permissionMenuShowsNativeOptionsAndSendsExactPolicy() {
        val settings=androidx.compose.runtime.mutableStateOf(listOf(SessionSettingInfo("approval_mode","Tool approval","ask",listOf(SettingChoiceInfo("ask","Ask"),SettingChoiceInfo("risk","Risk"),SettingChoiceInfo("bypass","Bypass")))))
        val selected=java.util.concurrent.atomic.AtomicReference("")
        overlay({androidx.compose.material3.AlertDialog(onDismissRequest={},title={androidx.compose.material3.Text(test.targetContext.getString(R.string.chat_model_settings))},text={SessionPermissionControls(settings.value,true){id,value->selected.set("$id:$value");settings.value=settings.value.map{it.copy(currentValue=value)}}},confirmButton={androidx.compose.material3.TextButton(onClick={}){androidx.compose.material3.Text("关闭")}})}) {
            waitFor("Permission setting"){find(text="每次询问")!=null}
            assertNotNull(find(text="从下一条消息起生效"))
            assertTrue(actionNode(requireNotNull(find(text="每次询问")),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Actual native choices"){find(text="全部允许")!=null&&find(text="按风险策略询问")!=null}
            screenshot("permission-policy-menu.png")
            assertTrue(actionNode(requireNotNull(find(text="按风险策略询问")),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Native policy value submitted"){selected.get()=="approval_mode:risk"}
            waitFor("Native choice retained"){find(text="由已配置的风险检查")!=null}
            screenshot("permission-policy-selected.png")
        }
    }

    @Test fun modelPanelUsageShowsIndependentPeriodsAndMissingDataIsNotZero() {
        overlay({AccountUsageDialog(usage(),"codex",true,{},{})}) {
            waitFor("5-hour quota"){find(text="5小时 · 剩余 73%")!=null}
            assertNotNull(find(text="7天 · 剩余 52%"));assertNotNull(find(text="重置"))
            screenshot("quota-owned-windows.png")
        }
        overlay({AccountUsageDialog(usage(UsageStatus.UNAVAILABLE),"codex",true,{},{})}) {
            waitFor("No data explanation"){find(text="未提供可显示")!=null}
            assertNull(find(text="剩余 0%"));assertNull(find(text="剩余 100%"))
            screenshot("quota-owned-unavailable.png")
        }
        overlay({AccountUsageAccess(usage()) {}}) {
            waitFor("Model picker quota access"){find(text="套餐余量")!=null}
            assertNotNull(find(text="5小时 73%"));assertNotNull(find(text="7天 52%"))
            screenshot("quota-owned-model-access.png")
        }
    }

    @Test fun controlRoomFleetKeepsListFlingsInsideTheSheet() = checkControlRoomScrolling(ControlRoomTab.FLEET)

    @Test fun controlRoomUsageKeepsListFlingsInsideTheSheet() = checkControlRoomScrolling(ControlRoomTab.USAGE)

    @Test fun inboxKeepsListFlingsInsideTheSheet() {
        val notices = List(16) { index ->
            AgentNoticeInfo(
                id = "inbox-scroll-$index", hostId = "inbox-scroll-host", sessionId = "inbox-scroll-session-$index",
                title = "Synthetic notice ${100 + index}", kind = AgentNoticeKind.COMPLETED,
                createdMs = 1_700_000_000_000L - index * 1000L, read = false, alerted = true,
            )
        }
        val title = test.targetContext.getString(R.string.inbox_title)
        val open = androidx.compose.runtime.mutableStateOf(true)
        val inbox = androidx.compose.runtime.mutableStateOf(notices)
        overlay({
            val activity = LocalActivity.current as MainActivity
            val vm = androidx.compose.runtime.remember(activity) { ViewModelProvider(activity)[HostCheckViewModel::class.java] }
            if (open.value) AgentNotificationCenter(
                vm = vm, state = null, inbox = inbox.value, onOpen = {}, onClose = { open.value = false },
            )
        }) {
            val first = notices.first().title
            val last = notices.last().title
            waitFor("The first synthetic notification appears") { find(text = first) != null }
            SystemClock.sleep(700)

            fun textBounds(label: String): Rect {
                val node = requireNotNull(find(text = label)) { "Inbox text disappeared: $label" }
                return Rect().also(node::getBoundsInScreen)
            }
            val header = textBounds(title)
            val forward = AccessibilityNodeInfo.ACTION_SCROLL_FORWARD
            val backward = AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD
            val scroll = actionNode(requireNotNull(find(text = first)), forward)
            val list = Rect().also(scroll::getBoundsInScreen)
            assertFalse("The Inbox list must have a visible viewport", list.isEmpty)
            assertNull("The fixture must extend past the first page", find(text = last))
            val firstBounds = textBounds(first)

            fun flingInsideList(dy: Float, phase: String) {
                gesture(list, dy, fling = true)
                repeat(30) {
                    assertTrue("$phase dismissed the Inbox", open.value)
                    val top = textBounds(title).top
                    assertTrue("$phase moved the Inbox title from ${header.top} to $top", kotlin.math.abs(top - header.top) <= 1)
                    SystemClock.sleep(24)
                }
            }

            fun checkEdge(row: String, toward: Int, away: Int, dy: Float) {
                fun atEdge(): Boolean {
                    val node = find(text = row) ?: return false
                    return actionNode(node, away).actionList.none { it.id == toward }
                }
                for (attempt in 1..8) {
                    if (atEdge()) break
                    flingInsideList(dy, "Fling toward $row (attempt $attempt)")
                }
                assertTrue("Inbox reaches the edge at $row", atEdge())
                val edgeBounds = textBounds(row)
                flingInsideList(dy, "Extra fling at $row")
                assertTrue("Inbox stays at the edge at $row", atEdge())
                assertEquals("The edge row stays in place", edgeBounds, textBounds(row))
            }

            val distance = list.height() * .8f
            checkEdge(last, forward, backward, -distance)
            assertNull("Upward flings scrolled past the first notification", find(text = first))
            checkEdge(first, backward, forward, distance)
            assertEquals("Downward flings return to the original list position", firstBounds, textBounds(first))

            main { inbox.value = notices.take(1) }
            waitFor("A refresh leaves a single notification") { find(text = notices[1].title) == null }
            assertEquals("A shorter list must keep the sheet in place", header.top, textBounds(title).top)

            val headerDrag = Rect(header.left, header.centerY(), header.right, list.bottom - list.height() / 10)
            gesture(headerDrag, headerDrag.height().toFloat(), fling = true)
            waitFor("A downward swipe from the Inbox title dismisses the sheet") { !open.value && find(text = title) == null }
        }
    }

    private fun checkControlRoomScrolling(tab: ControlRoomTab) {
        val reading = usage(UsageStatus.UNAVAILABLE).copy(plan = "max")
        val hosts = List(8) { index ->
            val name = "scroll-host-$index"
            ControlRoomHostSummaryInfo(
                hostId = name, hostLabel = name, address = "$name.example",
                connection = ConnectionStatus.CONNECTED, terminalBackend = TerminalBackendKind.NONE,
                activeSessions = 0u, workingSessions = 0u, blockedSessions = 0u, pendingActionCount = 0u,
                unreadCount = 0u, placementScore = null, telemetry = null,
                accountUsageStatus = HostAccountUsageStatus.READY,
                providersUsage = listOf(ProviderAccountUsageInfo("claude", "account-$index", reading)),
                usageUpdatedMs = reading.updatedMs,
            )
        }
        val count = hosts.size.toUInt()
        val summary = ControlRoomSummaryInfo(count, count, 0u, 0u, 0u, 0u, null, hosts)
        val open = androidx.compose.runtime.mutableStateOf(true)
        val refreshing = androidx.compose.runtime.mutableStateOf(false)
        val context = test.targetContext
        val title = context.getString(R.string.control_room_title)
        fun textTop(text: String) = Rect().also { requireNotNull(find(text = text)).getBoundsInScreen(it) }.top
        overlay({
            if (open.value) ControlRoomSheet(
                summary = summary, refreshing = refreshing.value, onRefresh = { refreshing.value = true },
                onOpenHost = {}, onConnectHost = {}, onClose = { open.value = false },
            )
        }) {
            val first = hosts.first().hostLabel
            val last = hosts.last().hostLabel
            waitFor("Aggregated usage opens by default") { find(text = context.getString(R.string.usage_sources, first)) != null }
            SystemClock.sleep(700)
            val usageTab = requireNotNull(find(text = context.getString(R.string.control_room_tab_usage)))
            val fleetTab = requireNotNull(find(text = context.getString(R.string.control_room_tab_fleet)))
            assertTrue("Usage is first", Rect().also(usageTab::getBoundsInScreen).right <= Rect().also(fleetTab::getBoundsInScreen).left)
            if (tab == ControlRoomTab.FLEET) {
                assertTrue(actionNode(fleetTab, AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
                waitFor("Host cards appear") { find(text = context.getString(R.string.control_room_open_host)) != null }
            }
            val top = textTop(title)
            val scroll = actionNode(requireNotNull(find(text = first)), AccessibilityNodeInfo.ACTION_SCROLL_FORWARD)
            val list = Rect().also(scroll::getBoundsInScreen)
            assertNull(find(text = last))
            val firstTop = textTop(first)
            val refresh = requireNotNull(find(description = context.getString(R.string.control_room_refresh)))
            assertTrue(actionNode(refresh, AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Refresh indicator") { find(description = context.getString(R.string.control_room_refreshing)) != null }
            assertEquals("Refresh must keep the first row in place", firstTop, textTop(first))
            main { refreshing.value = false }

            fun flingTo(dy: Float, expected: String) {
                gesture(list, dy, fling = true)
                val positions = List(30) { textTop(title).also { SystemClock.sleep(24) } }
                assertTrue("$tab sheet moved from $top during a list fling: $positions",
                    positions.all { kotlin.math.abs(it - top) <= 1 })
                assertNotNull("Expected $expected at the edge of $tab", find(text = expected))
            }
            flingTo(-list.height() * .8f, last)
            flingTo(-list.height() * .8f, last)
            flingTo(list.height() * .8f, first)
            flingTo(list.height() * .8f, first)

            val headerDrag = Rect(list.left, top, list.right, list.bottom)
            gesture(headerDrag, headerDrag.height().toFloat(), fling = true)
            waitFor("Dragging the header still dismisses the sheet") { !open.value }
        }
    }

    @Test fun workspaceUsageCombinesEqualReadoutsAcrossHostsAndRetainsThemOnRefreshFailure() {
        val reading = usage()
        val hosts = listOf(
            HostAccountUsageInfo("owned-mac", "QA-Mac", HostAccountUsageStatus.READY,
                listOf(ProviderAccountUsageInfo("codex", null, reading))),
            HostAccountUsageInfo("owned-linux", "QA-Linux", HostAccountUsageStatus.READY,
                listOf(ProviderAccountUsageInfo("codex", null, reading.copy(updatedMs = reading.updatedMs!! + 1000)))),
        )
        val requests = java.util.concurrent.atomic.AtomicInteger()
        overlay({ WorkspaceUsageDialog(load = {
            if (requests.getAndIncrement() > 0) error("Owned refresh failure")
            hosts
        }, close = {}) }) {
            waitFor("One combined source row") { find(text = "来源：QA-Mac、QA-Linux（读数一致）") != null }
            assertNotNull(find(text = "5小时 · 剩余 73% · 已用 27%"))
            assertNotNull(find(text = "7天 · 剩余 52% · 已用 48%"))
            screenshot("quota-unified-sources.png")
            val refresh = test.targetContext.getString(R.string.usage_refresh)
            assertTrue(actionNode(requireNotNull(find(text = refresh)), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Refresh error keeps the previous observation") {
                find(text = test.targetContext.getString(R.string.usage_failed)) != null &&
                    find(text = "5小时 · 剩余 73% · 已用 27%") != null
            }
            assertNotNull(find(text = "来源：QA-Mac、QA-Linux（读数一致）"))
            screenshot("quota-refresh-retains-readout.png")
        }
    }

    @Test fun antigravitySharedPoolKeepsItsServiceScopeVisible() {
        val pool = UsageBucketInfo("3p", "Claude and GPT models", UsageWindowInfo(88u, 300uL, null),
            UsageWindowInfo(64u, 10080uL, null), null, false, false)
        val reading = usage().copy(plan = null, buckets = listOf(pool), ordinaryUsageAllowed = null)
        val hosts = listOf(HostAccountUsageInfo("owned-source", "QA-Source", HostAccountUsageStatus.READY,
            listOf(ProviderAccountUsageInfo("antigravity", null, reading))))
        overlay({ WorkspaceUsageDialog(load = { hosts }, close = {}) }) {
            waitFor("A shared pool clearly belongs to Antigravity") { find(text = "Antigravity · Claude / GPT 共享池") != null }
            assertNotNull(find(text = "Antigravity 内的 Claude / GPT 模型共用此额度"))
            assertNotNull(find(text = "5小时 · 剩余 88% · 已用 12%"))
            assertNull(find(text = "Claude and GPT models"))
            screenshot("quota-antigravity-shared-pool.png")
        }
    }

    @Test fun resetCardCountAndCountdownRemainSeparateFromMissingExpiry() {
        val at=System.currentTimeMillis()/1000+2*86400+3*3600+300
        overlay({AccountUsageDialog(usage().copy(resetCredits=UsageResetCreditsInfo(2uL,at,true)),"codex",true,{},{})}) {
            waitFor("Reset-card count"){find(text="可用重置卡：2 次")!=null}
            assertNotNull(find(text="最早到期还剩 2天3小时"))
            assertNotNull(find(text="到期"))
            screenshot("quota-owned-reset-cards.png")
        }
        overlay({AccountUsageDialog(usage().copy(resetCredits=UsageResetCreditsInfo(3uL,null,false)),"codex",true,{},{})}) {
            waitFor("Known count without expiration"){find(text="可用重置卡：3 次")!=null}
            assertNotNull(find(text="到期时间暂未提供"))
            assertNull(find(text="无到期限制"))
        }
    }

    @Test fun mcpToolCardUsesTheOperationAndKeepsTheOriginalFailureInDetails() {
        val tool = ToolInfo(ActivityKind.DESKTOP, null, "点击", null, 0u, null, ToolPhase.FAILED, null, null, 0u, false, "MCP Tool desktop_click", "owned-argument", "owned-error", true, true, true)
        val item = ItemInfo("mcp", ItemRole.TOOL, listOf(BlockInfo.Tool(tool)), false, null)
        val context = test.targetContext
        val operation = context.getString(R.string.tool_kind_desktop_target, "点击")
        val expandLabel = context.getString(R.string.expand_tool_group, 1)
        val detailsLabel = context.getString(R.string.tool_open_call_details)
        fun toolRow() = find(text = operation) { node ->
            // The group header and the individual call can display the same operation.
            node.text?.toString() == operation &&
                findActionNode(node, AccessibilityNodeInfo.ACTION_CLICK)?.actionList?.any {
                    it.id == AccessibilityNodeInfo.ACTION_CLICK && it.label?.toString() == detailsLabel
                } == true
        }
        fun click(node: AccessibilityNodeInfo?) {
            assertTrue(actionNode(requireNotNull(node), AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
        }
        overlay({
            Column(Modifier.safeDrawingPadding().padding(12.dp)) {
                ToolGroupCard(ChatEntry.Work(listOf(item)), {}, {})
            }
        }) {
            waitFor("Failure and human-readable action are visible") {
                find(text = context.getString(R.string.tool_group_failed, 1)) != null && find(text = operation) != null
            }
            assertNull(find(text = "MCP Tool"))
            assertNull(find(text = "owned-argument"))
            click(find(description = expandLabel))
            waitFor("Expanded group exposes an inspectable call") { toolRow() != null }
            click(toolRow())
            waitFor("The tool detail is open") { find(text = context.getString(R.string.tool_arguments)) != null }
            waitFor("Original call name, input and error retained") {
                find(text = tool.name) != null && find(text = "owned-argument") != null && find(text = "owned-error") != null
            }
        }
    }

    @Test fun toolDetailsLoadOnlyWhenTheIndividualCallIsOpened() {
        val reads = java.util.concurrent.atomic.AtomicInteger()
        val fileId = "a".repeat(32)
        val tool = ToolInfo(ActivityKind.RUN, "读取配置", null, null, 0u, null, ToolPhase.COMPLETED, null, null, 0u, false, "exec_command", "{}", "", true, false, false,
            outputFileId = fileId)
        val item = ItemInfo("lazy-tool", ItemRole.TOOL, listOf(BlockInfo.Tool(tool)), false, null)
        fun click(node: AccessibilityNodeInfo?) {
            assertTrue(actionNode(requireNotNull(node), AccessibilityNodeInfo.ACTION_CLICK)
                .performAction(AccessibilityNodeInfo.ACTION_CLICK))
        }
        overlay({
            ToolGroupCard(ChatEntry.Work(listOf(item)), {}, {}, loadToolText = { requested ->
                assertEquals(fileId, requested)
                reads.incrementAndGet()
                "owned-output"
            })
        }) {
            waitFor("Tool purpose is visible") { find(description = "展开 1 次调用") != null && find(text = "读取配置") != null }
            assertNull(find(text = "exec_command"))
            assertEquals(0, reads.get())
            click(find(description = "展开 1 次调用"))
            waitFor("Tool row is visible") { find(text = "运行命令") != null }
            assertEquals(0, reads.get())
            click(find(text = "运行命令"))
            waitFor("Only the opened call loads output") { find(text = "owned-output") != null }
            assertEquals(1, reads.get())
        }
    }

    @Test fun commentaryIsVisibleWhileToolDetailsStayCollapsed() {
        fun text(id:String,body:String,progress:Boolean)=ItemInfo(id,ItemRole.ASSISTANT,listOf(BlockInfo.Text(body)),progress,null)
        val tool=ItemInfo("owned-call",ItemRole.TOOL,listOf(BlockInfo.Tool(ToolInfo(ActivityKind.RUN,"读取配置",null,null,0u,null,ToolPhase.COMPLETED,null,null,0u,false,"exec_command","owned-argument","owned-output",true,false,false))),false,null)
        val rows=chatEntries(listOf(text("before","已经定位问题，接下来读取配置",true),tool,text("after","配置中发现一个需要你注意的结论",true),text("final","检查完成",false)))
        overlay({Column { rows.forEach { row -> when(row) {
            is ChatEntry.Message -> MarkdownMessage(row.message.text)
            is ChatEntry.Work -> ToolGroupCard(row,{},{})
        } } }}) {
            waitFor("Commentary before tools"){find(text="已经定位问题，接下来读取配置")!=null}
            assertNotNull(find(text="配置中发现一个需要你注意的结论"))
            assertNotNull(find(text="检查完成"))
            assertNotNull(find(text="1 次调用"))
            assertNull(find(text="owned-argument"));assertNull(find(text="owned-output"))
            screenshot("commentary-visible-tools-collapsed.png")
        }
    }

    @Test fun historicalTurnErrorsShowTheCauseAndRecoveryHint() {
        val reason = "server_overloaded: Selected model is at capacity. Please try a different model."
        overlay({Column(Modifier.padding(16.dp)) {
            TurnFailureMessage(reason)
            MarkdownMessage("下一轮可以继续，上一轮的失败原因仍然保留。")
        }}) {
            waitFor("Historical capacity failure remains readable"){find(text="server_overloaded")!=null}
            assertNotNull(find(text=test.targetContext.getString(R.string.response_model_capacity)))
            assertNotNull(find(text=test.targetContext.getString(R.string.response_model_capacity_hint)))
            assertNotNull(find(text="上一轮的失败原因仍然保留"))
            screenshot("codex-historical-capacity-error.png")
        }
        overlay({TurnFailureMessage("")}) {
            waitFor("Missing provider details still produce a visible failure"){find(text=test.targetContext.getString(R.string.response_failure_no_details))!=null}
        }
    }

    @Test fun mixedItemBlocksRenderInOrderWithoutHidingTextOrTools() {
        val file = AttachmentInfo("owned-file", "owned-attachment.txt", "text/plain", 5uL, false)
        fun tool(summary: String) = BlockInfo.Tool(ToolInfo(ActivityKind.RUN, summary, null, null, 0u, null, ToolPhase.COMPLETED, null, null, 0u, false, "exec_command", "owned-argument", "owned-output", true, false, false))
        val item = ItemInfo("owned-mixed", ItemRole.USER, listOf(
            BlockInfo.Text("owned-before"), BlockInfo.Attachment(file),
            BlockInfo.Text("owned-between"),
            BlockInfo.QuestionReply(QuestionReplyInfo("q", "owned-question", "owned-answer")),
            BlockInfo.Text("owned-after"), tool("owned-tool-one"),
            BlockInfo.Text("owned-end"), tool("owned-tool-two"),
        ), false, null)
        overlay({ Column(Modifier.safeDrawingPadding().padding(12.dp)) { ItemContent(item) { files, markdown ->
            if (markdown != null) MarkdownMessage(markdown, attachments = files)
            else files.forEach { attachment -> androidx.compose.material3.Text(attachment.name) }
        } } }) {
            val order = listOf("owned-before", file.name, "owned-between", "owned-question", "owned-answer", "owned-after", "owned-tool-one", "owned-end", "owned-tool-two")
            waitFor("Every mixed block is visible") { order.all { find(text=it)!=null } }
            val positions = order.map { text -> Rect().also { requireNotNull(find(text=text)).getBoundsInScreen(it) }.top }
            val prose = requireNotNull(find(text="owned-before")).text.toString()
            assertTrue(prose.indexOf("owned-before") < prose.indexOf(file.name))
            assertTrue(prose.indexOf(file.name) < prose.indexOf("owned-between"))
            assertTrue("Controls and later content retain their order: $positions", positions.drop(2).zipWithNext().all { (a,b) -> a < b })
            assertNull(find(text="owned-argument"));assertNull(find(text="owned-output"))
            screenshot("mixed-item-block-order.png")
        }
    }

    @Test fun restoredHistoryRemainsVisibleWhileSessionInitializes() {
        assumeTrue(InstrumentationRegistry.getArguments().getString("qa_native_history") == "true")
        val activity = test.startActivitySync(Intent(test.targetContext, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) as MainActivity
        lateinit var vm: HostCheckViewModel
        main { vm = ViewModelProvider(activity)[HostCheckViewModel::class.java] }
        waitFor("Core initialized") { vm.engine.state.value?.initialized == true }
        val saved = requireNotNull(vm.engine.state.value)
        assumeTrue("Only an empty isolated app may use this fixture", saved.hosts.isEmpty())
        @Suppress("UNCHECKED_CAST")
        val display = vm.engine.javaClass.getDeclaredField("current").apply { isAccessible = true }.get(vm.engine) as kotlinx.coroutines.flow.MutableStateFlow<CoreSnapshot?>
        val originalHistory = runBlocking { vm.engine.core.conversationSince(saved.conversationContext, 0uL) }
        val history = "Earlier reply from the restored session"
        val context = "owned-restored-session-initialization"
        val agent = AgentInfo(
            id = "owned-restored-agent",
            name = null,
            agent = "codex",
            title = "Restored session",
            status = "idle",
            paneId = "%owned",
            cwd = null,
            canPause = false,
            launchPending = true,
            managedReady = false,
        )
        val reconnecting = saved.copy(
            connection = ConnectionStatus.RECONNECTING,
            selectedHost = "owned-restored-host",
            selectedSession = "owned-restored-session",
            selectedAgent = agent.id,
            agents = listOf(agent),
            sessions = listOf(SessionInfo("owned-restored-session", "codex", "Restored session", "", null, false, 0, agent.id, "idle", true, emptyList(), false)),
            providers = listOf(ProviderInfo("codex", true, false, false, false, false, false, false, false)),
            composer = saved.composer.copy(ready = false, loading = true, details = ""),
            conversationContext = context,
        )
        val message = ItemInfo("owned-earlier-reply", ItemRole.ASSISTANT, listOf(BlockInfo.Text(history)), false, null)
        val cachedHistory = ConversationDeltaInfo(context, 1uL, true, listOf(ConversationEditInfo(0uL, 0uL, listOf(message))))
        val initializing = activity.getString(R.string.session_initializing_draft)
        try {
            main {
                vm.engine.timeline.prepareContext(context)
                vm.engine.timeline.apply(cachedHistory)
                display.value = reconnecting
            }
            waitFor("Existing history is visible before the connection recovers") { find(text = history) != null }
            main { display.value = reconnecting.copy(connection = ConnectionStatus.CONNECTED) }
            waitFor("Existing history and the initialization notice are both visible") {
                find(text = history) != null && find(text = initializing) != null
            }
        } finally {
            main {
                display.value = saved
                vm.engine.timeline.prepareContext(originalHistory.context)
                vm.engine.timeline.apply(originalHistory)
                activity.finish()
            }
        }
    }

    @Test fun initializationShowsOneSimpleStatusAndKeepsDraftEditingLocked() {
        val changes=java.util.concurrent.atomic.AtomicInteger()
        overlay({ Box(Modifier.fillMaxSize(),contentAlignment=androidx.compose.ui.Alignment.Center) {
            Column(horizontalAlignment=androidx.compose.ui.Alignment.CenterHorizontally) {
                SessionInitializationMessage()
                ChatDraftField("",{changes.incrementAndGet()},Modifier.padding(20.dp),enabled=false)
            }
        } }) {
            waitFor("Plain initialization status"){find(text="正在初始化会话…")!=null}
            assertNull(find(text="正在准备 agent"));assertNull(find(text="记录同步"));assertNull(find(text="重试准备"))
            val input=requireNotNull(find(description="消息输入框"))
            val arguments=Bundle().apply{putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,"must not replace the draft")}
            fun attemptEdit(node:AccessibilityNodeInfo){
                if(node.actionList.any{it.id==AccessibilityNodeInfo.ACTION_SET_TEXT})assertFalse("Disabled editor must reject text changes",node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT,arguments))
                for(i in 0 until node.childCount)node.getChild(i)?.let(::attemptEdit)
            }
            attemptEdit(input)
            assertEquals("Initialization cannot mutate the preserved draft",0,changes.get())
            screenshot("session-initialization.png")
        }
        val retries=java.util.concurrent.atomic.AtomicInteger()
        val detail = "Timed out waiting for Antigravity during session initialization."
        overlay({ Box(Modifier.fillMaxSize(),contentAlignment=androidx.compose.ui.Alignment.Center) { SessionInitializationMessage(failed=true,details=detail,onRetry={retries.incrementAndGet()}) } }) {
            waitFor("Initialization failure remains actionable"){find(text="会话初始化未完成")!=null}
            assertNotNull(find(text=detail))
            assertNull(find(text="正在初始化会话…"))
            assertTrue(actionNode(requireNotNull(find(text="重试")),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Retry invoked once"){retries.get()==1}
            screenshot("session-initialization-failure.png")
        }
    }

    @Test fun latestButtonUsesOnlyAnIconAndRetainsItsAccessibleTouchTarget() {
        val clicks = java.util.concurrent.atomic.AtomicInteger()
        overlay({ Box(Modifier.fillMaxSize(), contentAlignment=androidx.compose.ui.Alignment.Center) { LatestMessageButton({clicks.incrementAndGet()}) } }) {
            waitFor("Accessible latest action"){find(description="回到最新消息")!=null}
            assertNull(find(text="回到最新"))
            val box=bounds("回到最新消息")
            val density=test.targetContext.resources.displayMetrics.density
            assertEquals(48f,box.width()/density,1f)
            assertEquals(48f,box.height()/density,1f)
            assertTrue(actionNode(requireNotNull(find(description="回到最新消息")),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Jump action fires once"){clicks.get()==1}
            screenshot("latest-icon-only.png",box)
        }
    }

    @Test fun answeredQuestionStaysBeforeProgressWhenItsEchoArrives() {
        val timeline = ChatTimelineState()
        val context = "fixture/budget"
        val reply = QuestionReplyInfo("budget", "本次测试的费用上限是多少？", "总预算 1 美元")
        val answer = ItemInfo("local-question", ItemRole.USER, listOf(BlockInfo.QuestionReply(reply)), false, null)
        val progress = ItemInfo("progress", ItemRole.ASSISTANT, listOf(BlockInfo.Text("验证正在进行")), true, null)
        val followUp = ItemInfo("later", ItemRole.USER, listOf(BlockInfo.Text("再检查其他模型")), false, null)
        main {
            timeline.prepareContext(context)
            timeline.apply(ConversationDeltaInfo(context, 1uL, true, listOf(
                ConversationEditInfo(0uL, 0uL, listOf(answer, progress)),
            )))
        }
        fun assertOrder(vararg labels: String) {
            waitFor("Visible conversation rows") { labels.all { find(text = it) != null } }
            val bounds = labels.map { label ->
                Rect().also { requireNotNull(find(text = label)).getBoundsInScreen(it) }
            }
            assertTrue("Rows out of order: $bounds", bounds.zipWithNext().all { (a, b) -> a.bottom <= b.top })
        }
        overlay({
            LazyColumn(Modifier.fillMaxSize().safeDrawingPadding().padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                items(timeline.rows, key = { it.key }) { entry -> ChatEntryContent(entry) { _, _ -> } }
            }
        }) {
            assertOrder(reply.question, reply.answer, progress.text)
            main {
                timeline.apply(ConversationDeltaInfo(context, 3uL, false, listOf(
                    ConversationEditInfo(2uL, 0uL, listOf(followUp)),
                    ConversationEditInfo(0uL, 1uL, listOf(answer.copy(id = "echo"))),
                )))
            }
            test.waitForIdleSync()
            assertOrder(reply.question, reply.answer, progress.text, followUp.text)
            screenshot("question-echo-order.png")
        }
    }

    @Test fun answeredQuestionsKeepPromptsAboveDistinctAnswerPanels() {
        val replies = listOf(
            QuestionReplyInfo("owned-q1", "你希望更新到哪个 `main` 分支？", "更新最新版本"),
            QuestionReplyInfo("owned-q2", "是否保留现有 SSH 信任记录？", "保留，另外检查新版本安装。\n这是一段多行回答。"),
        )
        overlay({Column(Modifier.padding(20.dp)) { AnsweredQuestions(replies) }}) {
            waitFor("Question and answer labels"){find(text="模型提问")!=null && find(text="你的回答")!=null}
            assertNotNull(find(text="更新最新版本"))
            val question = requireNotNull(find(text="是否保留现有 SSH 信任记录"))
            val answer = requireNotNull(find(text="保留，另外检查新版本安装"))
            val q = Rect().also { question.getBoundsInScreen(it) }
            val a = Rect().also { answer.getBoundsInScreen(it) }
            assertTrue("Question must stay above its answer", q.bottom < a.top)
            val bitmap = test.uiAutomation.takeScreenshot()
            val x = (q.left + 2 * test.targetContext.resources.displayMetrics.density).toInt()
            assertEquals(KiteColors.AssistantBubble.toArgb(), bitmap.getPixel(x, q.top - 2))
            assertEquals(KiteColors.UserBubble.toArgb(), bitmap.getPixel(x, a.top - 2))
            bitmap.recycle()
            screenshot("question-answer-paired-panels.png")
        }
    }

    @Test fun pendingQuestionsReplaceThinkingWithAnExplicitWaitingLabel() {
        overlay({ResponseFeedback(responsePresentationPhase(ResponsePhase.THINKING,false,true,false),false)}) {
            waitFor("Waiting for an answer"){find(text="等待你的回答")!=null}
            assertNull(find(text="正在思考"))
            screenshot("question-waiting-instead-of-thinking.png")
        }
    }

    @Test fun actualWorkspaceKeepsSmallDragsQuietAndComposerHasBottomSpace() {
        assumeTrue(InstrumentationRegistry.getArguments().getString("qa_native_history")=="true")
        val activity=test.startActivitySync(Intent(test.targetContext,MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) as MainActivity
        lateinit var vm:HostCheckViewModel
        main{vm=ViewModelProvider(activity)[HostCheckViewModel::class.java]}
        waitFor("Core initialized"){vm.engine.state.value?.initialized==true}
        runBlocking{vm.engine.core.disconnect()}
        main{vm.closeDesktop();vm.settingsVisible=false;vm.draft=""}
        test.waitForIdleSync();SystemClock.sleep(500)
        val delta=runBlocking{vm.engine.core.conversationSince("owned-native-refinement",0uL)}
        val context=requireNotNull(vm.engine.state.value).conversationContext
        val messages=(0 until 501).map{i->ItemInfo("owned-native-$i",ItemRole.ASSISTANT,listOf(BlockInfo.Text(if(i==499)(1..28).joinToString("\n\n"){"Owned final paragraph $it for scroll-margin acceptance."}else if(i==500)"Owned tail status" else"Owned history row $i\nSecond line")),false,null)}
        try{
            main{vm.engine.timeline.prepareContext(context);vm.engine.timeline.apply(ConversationDeltaInfo(context,100000uL,true,listOf(ConversationEditInfo(0uL,0uL,messages))))}
            waitFor("History visible"){find(description="聊天记录")!=null&&find(description="消息输入框")!=null}
            test.waitForIdleSync();SystemClock.sleep(800)
            val density=test.targetContext.resources.displayMetrics.density
            val field=Rect().also{actionNode(requireNotNull(find(description="消息输入框")),AccessibilityNodeInfo.ACTION_SET_TEXT).getBoundsInScreen(it)};val metrics=test.targetContext.resources.displayMetrics
            assertTrue("Empty input too tall: $field",field.height()/density<=58f)
            assertTrue("Composer touches display bottom: $field",metrics.heightPixels-field.bottom>=10*density)
            screenshot("composer-owned-empty.png",Rect(0,(field.top-8*density).toInt().coerceAtLeast(0),metrics.widthPixels,metrics.heightPixels))
            assertNull(find(description="回到最新消息"))
            val chat=bounds("聊天记录")
            gesture(chat,0f);assertNull(find(description="回到最新消息"))
            gesture(chat,36*density);assertNull(find(description="回到最新消息"))
            val grown=messages[499].copy(blocks=listOf(BlockInfo.Text(messages[499].text+"\n\n"+(1..12).joinToString("\n\n"){"Owned streamed paragraph $it grows while reading."})))
            main{vm.engine.timeline.apply(ConversationDeltaInfo(context,100001uL,false,listOf(ConversationEditInfo(499uL,1uL,listOf(grown)))))}
            waitFor("Latest after a paused reply grows beyond the viewport"){find(description="回到最新消息")!=null}
            assertTrue(actionNode(requireNotNull(find(description="回到最新消息")),AccessibilityNodeInfo.ACTION_CLICK).performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Latest hidden after streamed update"){find(description="回到最新消息")==null}
            test.waitForIdleSync();SystemClock.sleep(400)
            gesture(chat,320*density)
            waitFor("Latest button after meaningful drag"){find(description="回到最新消息")!=null}
            val latest=actionNode(requireNotNull(find(description="回到最新消息")),AccessibilityNodeInfo.ACTION_CLICK);assertTrue(latest.performAction(AccessibilityNodeInfo.ACTION_CLICK))
            waitFor("Latest hidden after returning"){find(description="回到最新消息")==null}
            assertEquals(501,vm.engine.timeline.messages.size)
            val longDraft=(1..9).joinToString("\n"){"Owned editable draft line $it"}
            val node=actionNode(requireNotNull(find(description="消息输入框")),AccessibilityNodeInfo.ACTION_SET_TEXT)
            assertTrue(node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT,Bundle().apply{putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,longDraft)}))
            waitFor("Direct editor updates draft"){vm.draft==longDraft}
            assertTrue(bounds("消息输入框").height()/density<=134f)
            File(test.targetContext.filesDir,"workspace-refinement-validation.json").writeText("""{"records":501,"touchDoesNotShowLatest":true,"smallDragDoesNotShowLatest":true,"streamingGrowthShowsLatest":true,"largeDragShowsLatest":true,"returnHidesLatest":true,"dataRetained":true,"emptyInputDp":${field.height()/density},"bottomGapDp":${(metrics.heightPixels-field.bottom)/density},"nativeDraftInput":true}""")
        }finally{
            main{vm.draft="";vm.engine.timeline.prepareContext(delta.context);vm.engine.timeline.apply(delta);activity.finish()}
        }
    }
}
