package io.github.wenshiqi0.kite

import android.content.Context
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Rect
import android.os.Build
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.view.accessibility.AccessibilityNodeInfo
import android.view.inputmethod.InputMethodManager
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.lifecycle.ViewModelProvider
import androidx.test.platform.app.InstrumentationRegistry
import io.github.wenshiqi0.kite.core.*
import io.github.wenshiqi0.kite.media.VideoSurface
import io.github.wenshiqi0.kite.ui.DesktopLayout
import io.github.wenshiqi0.kite.ui.HostCheckViewModel
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File

/** Real workspace, SurfaceHolder callbacks and Android IME; synthetic state, no host. */
class SplitKeyboardLifecycleTest {
    private val test get() = InstrumentationRegistry.getInstrumentation()
    private fun main(block: () -> Unit) {
        var failure: Throwable? = null
        test.runOnMainSync { try { block() } catch (error: Throwable) { failure = error } }
        failure?.let { throw it }
    }
    private fun waitFor(label: String, condition: () -> Boolean) {
        val end = SystemClock.uptimeMillis() + 8000
        while (!condition() && SystemClock.uptimeMillis() < end) SystemClock.sleep(50)
        assertTrue(label, condition())
    }
    private fun video(view: View): VideoSurface? {
        if (view is VideoSurface) return view
        if (view is ViewGroup) for (i in 0 until view.childCount) video(view.getChildAt(i))?.let { return it }
        return null
    }
    private fun node(description: String? = null, text: String? = null): AccessibilityNodeInfo? {
        fun visit(value: AccessibilityNodeInfo?): AccessibilityNodeInfo? {
            value ?: return null
            val matches = (description != null && value.contentDescription?.toString() == description) ||
                (text != null && value.text?.contains(text) == true)
            if (value.isVisibleToUser && matches) return value
            for (i in 0 until value.childCount) visit(value.getChild(i))?.let { return it }
            return null
        }
        if (Build.VERSION.SDK_INT >= 33) test.uiAutomation.clearCache()
        return visit(test.uiAutomation.rootInActiveWindow)
    }
    private fun click(description: String) = click(requireNotNull(node(description)) { "Missing control: $description" })
    private fun click(button: AccessibilityNodeInfo) {
        var target = button
        while (!target.isClickable) target = requireNotNull(target.parent)
        assertTrue(target.isEnabled)
        assertTrue(target.performAction(AccessibilityNodeInfo.ACTION_CLICK))
    }
    private fun imeVisible(view: View) = ViewCompat.getRootWindowInsets(view)?.isVisible(WindowInsetsCompat.Type.ime()) == true
    private fun served(video: VideoSurface) = (video.context.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager).isActive(video)
    private fun screenshot(name: String) {
        val bitmap = test.uiAutomation.takeScreenshot()
        File(test.targetContext.getExternalFilesDir(null), name).outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
        bitmap.recycle()
    }
    @Suppress("UNCHECKED_CAST")
    private fun display(vm: HostCheckViewModel) =
        vm.engine.javaClass.getDeclaredField("current").apply { isAccessible = true }.get(vm.engine) as MutableStateFlow<CoreSnapshot?>

    private fun fixture(takeover: Boolean = true, check: (HostCheckViewModel, VideoSurface, View) -> Unit) {
        assumeTrue(InstrumentationRegistry.getArguments().getString("qa_native_history") == "true")
        val activity = test.startActivitySync(Intent(test.targetContext, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) as MainActivity
        lateinit var vm: HostCheckViewModel
        main { vm = ViewModelProvider(activity)[HostCheckViewModel::class.java] }
        waitFor("Core initialized") { vm.engine.state.value?.initialized == true }
        val saved = requireNotNull(vm.engine.state.value)
        assumeTrue("Only an empty isolated app may use this fixture", saved.hosts.isEmpty())
        val display = display(vm)
        // No selected host: renderer-ready/gone callbacks cannot start a network stream.
        val snapshot = saved.copy(connection = ConnectionStatus.CONNECTED, selectedHost = null,
            desktop = saved.desktop.copy(status = DesktopStatus.STREAMING, takeover = takeover, sourceWidth = 1920u, sourceHeight = 1080u))
        val root = activity.findViewById<View>(android.R.id.content)
        try {
            main {
                display.value = snapshot
                if (takeover) vm.takeOverDesktop() else vm.openDesktop()
                assertEquals(DesktopLayout.Split, vm.layout)
                assertEquals(ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED, vm.orientationRequest)
            }
            waitFor("Real split workspace has a renderer") { video(root)?.target?.let { it != 0L } == true && node("键盘") != null }
            val surface = requireNotNull(video(root))
            waitFor("Split video reflects the input mode") { surface.takeover == takeover && surface.gesturesEnabled && surface.hasWindowFocus() }
            check(vm, surface, root)
        } catch (error: Throwable) {
            runCatching { screenshot("split-keyboard-failure.png") }
            throw error
        } finally {
            main { video(root)?.closeRemoteKeyboard(); display.value = saved; activity.finish() }
        }
    }
    private fun open(video: VideoSurface, label: String) {
        click("键盘")
        waitFor(label) { imeVisible(video) && served(video) && video.remoteKeyboardActive }
        test.waitForIdleSync()
        SystemClock.sleep(350)
    }

    @Test fun watchOnlyToolbarKeepsIconActionsOnOneRow() = fixture(takeover = false) { vm, _, root ->
        val audio = if (vm.engine.desktopAudioEnabled) R.string.desktop_audio_mute else R.string.desktop_audio_enable
        val actions = listOf(
            R.string.mode_watch, R.string.trackpad, audio, R.string.keyboard, R.string.mode_fullscreen, R.string.desktop_disconnect,
        )
        val bounds = actions.map { id ->
            val label = root.resources.getString(id)
            val button = requireNotNull(node(label)) { "Missing toolbar action: $label" }
            assertTrue("Icon only: $label", button.text.isNullOrEmpty() && button.childCount == 0)
            assertEquals(label, id != R.string.trackpad && id != R.string.keyboard, button.isEnabled)
            Rect().also(button::getBoundsInScreen)
        }
        val target = (48 * root.resources.displayMetrics.density + 0.5f).toInt()
        assertTrue("Full touch targets: $bounds", bounds.all { it.width() >= target && it.height() >= target })
        assertTrue("Aligned, separate controls: $bounds", bounds.zipWithNext().all { (left, right) ->
            left.centerY() == right.centerY() && left.right <= right.left
        })
        test.uiAutomation.waitForIdle(200, 4000)
        screenshot("split-toolbar-watch.png")
        click(root.resources.getString(R.string.mode_watch))
        waitFor("Mode menu retains its explanation") {
            node(text = root.resources.getString(R.string.mode_operate_hint)) != null
        }
    }

    @Test fun fullscreenIsExplicitAndReturnsToSplit() = fixture { vm, _, root ->
        val fullscreen = root.resources.getString(R.string.mode_fullscreen)
        val chat = root.resources.getString(R.string.rail_chat)
        click(fullscreen)
        waitFor("Fullscreen rail is visible") { vm.layout == DesktopLayout.Fullscreen && node(chat) != null }
        click(chat)
        waitFor("Chat and desktop share the screen again") {
            vm.layout == DesktopLayout.Split && node(fullscreen) != null && node("消息输入框") != null
        }
        assertEquals(ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED, vm.orientationRequest)
    }

    @Test fun rotatingWithTouchpadOpenKeepsChatAndComposerUsable() = fixture { vm, surface, root ->
        val portrait = Configuration.ORIENTATION_PORTRAIT
        assumeTrue(root.resources.configuration.orientation == portrait)
        click("触控板")
        waitFor("Pad appears in portrait") { node("收起触控板") != null }
        main { vm.rotateDesktop(landscape = false) }
        waitFor("Phone landscape releases the pad and reserves space for chat") {
            root.resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE &&
                !vm.touchpadVisible && node("触控板")?.isEnabled == false && node("聊天记录") != null && node("消息输入框") != null
        }
        assertEquals(DesktopLayout.Split, vm.layout)
        assertTrue(surface.height > 1 && surface.gesturesEnabled)
        test.uiAutomation.waitForIdle(200, 4000)
        screenshot("split-short-landscape.png")
        click("消息输入框")
        waitFor("Local input remains visible above the landscape IME") {
            val bottom = ViewCompat.getRootWindowInsets(root)?.getInsets(WindowInsetsCompat.Type.ime())?.bottom ?: 0
            val field = node("消息输入框") ?: return@waitFor false
            val bounds = Rect().also(field::getBoundsInScreen)
            imeVisible(surface) && bottom > 0 && bounds.height() > 0 && bounds.bottom <= root.height - bottom && node("聊天记录") != null
        }
        test.uiAutomation.waitForIdle(200, 4000)
        screenshot("split-short-landscape-ime.png")
        test.sendKeyDownUpSync(android.view.KeyEvent.KEYCODE_BACK)
        waitFor("Keyboard closes") { !imeVisible(surface) }
        main { vm.rotateDesktop(landscape = true) }
        waitFor("Portrait restores pad availability without reopening it") {
            root.resources.configuration.orientation == portrait && node("触控板")?.isEnabled == true && !vm.touchpadVisible
        }
    }

    @Test fun shortLandscapeFindReservesHistoryAndInputAfterImeCloses() = fixture { vm, surface, root ->
        val find = root.resources.getString(R.string.chat_find_in_session)
        val more = root.resources.getString(R.string.more_actions)
        main { vm.rotateDesktop(landscape = false) }
        waitFor("Landscape menu") {
            root.resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE && node(more) != null
        }
        test.uiAutomation.waitForIdle(200, 4000)
        click(more)
        waitFor("Find action") { node(text = find) != null }
        click(requireNotNull(node(text = find)))
        waitFor("Search editor") { node(find) != null && imeVisible(surface) }
        main { (root.context.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager).hideSoftInputFromWindow(root.windowToken, 0) }
        waitFor("Search stays open after the keyboard closes") {
            !imeVisible(surface) && ViewCompat.getRootWindowInsets(root)?.getInsets(WindowInsetsCompat.Type.ime())?.bottom == 0 &&
                node(find) != null && node("聊天记录") != null && node("消息输入框") != null
        }
        test.uiAutomation.waitForIdle(200, 4000)
        screenshot("split-landscape-find.png")
        val density = root.resources.displayMetrics.density
        fun bounds(id: Int): Rect {
            val label = root.resources.getString(id)
            return Rect().also(requireNotNull(node(label)) { "Missing $label while searching" }::getBoundsInScreen)
        }
        val history = bounds(R.string.chat_history_label)
        val input = bounds(R.string.message_input)
        assertTrue("History remains readable: $history", history.height() >= 48 * density - 1)
        assertTrue("Input stays below history: $input", input.top >= history.bottom && input.height() >= 20 * density)
        click(root.resources.getString(R.string.dismiss))
        waitFor("Closing search restores the desktop preview") {
            node(find) == null && node("调整分屏比例") != null && surface.height >= 32 * density
        }
        assertEquals(DesktopLayout.Split, vm.layout)
    }

    @Test fun wideTaskPanelYieldsToChatAndHostDesktopRequests() = fixture(takeover = false) { vm, surface, root ->
        assumeTrue("Needs a side-by-side workspace", root.resources.configuration.screenWidthDp >= 840)
        val display = display(vm)
        val initial = requireNotNull(display.value)
        val host = HostRecord("fixture", "studio-a", 22u, "tester", null, null, 47989u)
        val agent = AgentInfo("agent", null, "codex", "Desktop task", "blocked", "%test", null, false, false, true)
        val session = SessionInfo("session", "codex", "Desktop task", "", null, false, 0, agent.id, "blocked", true,
            listOf(SubagentInfo("task", agent.id, "Desktop test", "inspect", "done", 0)), false)
        val state = initial.copy(hosts = listOf(host), selectedHost = host.id, sessions = listOf(session), selectedSession = session.id,
            agents = listOf(agent), selectedAgent = agent.id, desktop = initial.desktop.copy(status = DesktopStatus.STARTING))
        fun openPanel() {
            waitFor("Task entry") { node("打开关联任务") != null }
            click("打开关联任务")
            waitFor("Panel covers preview but leaves chat visible") {
                node("收起关联任务") != null && node("接管桌面") != null && !surface.gesturesEnabled
            }
        }
        main { display.value = state }
        openPanel()
        main { vm.openMachineSettings(host.id) }
        waitFor("Same-host settings") { vm.settingsVisible && node(text = host.host) != null }
        main { vm.openDesktop() } // Successful host selection ends here, without touching a real host.
        waitFor("Settings open reveals the split desktop") {
            node("调整分屏比例") != null && surface.width > 10 && surface.gesturesEnabled
        }
        openPanel()
        click("接管桌面")
        waitFor("Chat takeover reveals the split desktop") {
            node("调整分屏比例") != null && surface.width > 10 && surface.gesturesEnabled
        }
        main {
            // Replace the pending native request with the simulated stream response.
            vm.exitTakeover()
            display.value = state.copy(desktop = initial.desktop.copy(takeover = true))
        }
        waitFor("Visible video accepts control") {
            surface.takeover && surface.gesturesEnabled && surface.width == root.width && node("键盘")?.isEnabled == true
        }
        test.uiAutomation.waitForIdle(200, 4000)
        screenshot("split-wide-chat-takeover.png")
    }

    @Test fun toolbarReopensAfterTheSameVideoViewRecreatesItsSurface() = fixture { vm, surface, root ->
        open(surface, "Initial toolbar keyboard opens")
        repeat(3) { cycle ->
            main { surface.closeRemoteKeyboard() }
            waitFor("Keyboard hidden before recreation") { !imeVisible(surface) }
            val oldTarget = surface.target
            // Visibility drives actual SurfaceHolder destruction/recreation without
            // removing its AndroidView from composition or calling its factory again.
            main { surface.getChildAt(0).visibility = View.INVISIBLE }
            waitFor("Old renderer is destroyed") { surface.target == 0L }
            main { surface.getChildAt(0).visibility = View.VISIBLE }
            waitFor("The retained view has a new renderer") { surface.target != 0L && surface.target != oldTarget }
            assertSame("This must exercise Surface recreation rather than a new view factory", surface, video(root))
            open(surface, "Toolbar reopens the remote keyboard after Surface recreation $cycle")
            assertNotNull("The current editor keeps its text flush callback", vm.flushRemoteText)
        }
        screenshot("split-keyboard-after-recreation.png")
    }

    @Test fun splitToolbarSwitchesBetweenChatTouchpadAndRemoteInput() = fixture { vm, surface, _ ->
        repeat(3) {
            click("消息输入框")
            waitFor("Chat owns the local keyboard") { imeVisible(surface) && !surface.hasFocus() }
            open(surface, "Toolbar takes the keyboard back from chat")
            click("触控板")
            waitFor("Touchpad appears without the keyboard") {
                vm.touchpadVisible && !imeVisible(surface) && node("收起触控板") != null
            }
            if (it == 0) {
                test.uiAutomation.waitForIdle(200, 4000)
                screenshot("split-toolbar-touchpad.png")
            }
            open(surface, "Toolbar opens while hiding the touchpad")
            assertFalse(vm.touchpadVisible)
        }
        screenshot("split-keyboard-after-chat-and-touchpad.png")
    }
}
