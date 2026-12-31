package io.github.wenshiqi0.kite

import android.app.NotificationManager
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.View
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.FrameLayout
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.ComposeView
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.lifecycle.ViewModelProvider
import androidx.test.platform.app.InstrumentationRegistry
import io.github.wenshiqi0.kite.core.*
import io.github.wenshiqi0.kite.data.ResourceNotifications
import io.github.wenshiqi0.kite.ui.HostResourcesCard
import io.github.wenshiqi0.kite.ui.HostCheckViewModel
import io.github.wenshiqi0.kite.ui.theme.KiteTheme
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File
import java.util.UUID
import java.util.concurrent.atomic.AtomicReference

/** Synthetic resource records only. No provider prompt or live limit change. */
class HostResourcesPresentationTest {
    private val test get() = InstrumentationRegistry.getInstrumentation()
    private val gib = 1073741824uL
    private fun profile() = HostResourcesInfo(
        available=true,problem=null,sampledAtMs=1u,cpuPercent=72.5,cpuCores=8u,cpuThreads=16u,
        loadOne=2.1,loadFive=1.4,loadFifteen=0.8,memoryTotalBytes=20uL*gib,memoryAvailableBytes=12uL*gib,
        swapTotalBytes=4uL*gib,swapUsedBytes=gib/2uL,memoryPressureSome=0.0,memoryPressureFull=0.0,
        agentMemoryUsedBytes=2uL*gib,agentReclaimableBytes=gib/4uL,agentMemoryLimitBytes=10uL*gib,
        agentMigrationReservedBytes=0uL,agentStartupReservedBytes=0uL,agentKernelLimitBytes=10uL*gib,
        agentCpuPercent=15.0,agentProcessCount=10u,agentOomKills=0uL,budgetSupported=true,limitEnforced=true,
        memoryPressure=HostMemoryPressure.NORMAL,reason=MemoryWarningReason.NONE,canStartAgents=true,
        processes=listOf(ResourceProcessInfo(42u,"fixture-worker",gib,10.0,true)),
        powerProfile=PowerProfileInfo("amd-pstate-epp","powersave","balance_performance","balanced",true),
        cpuFreqMhz=3100u,cpuTempC=58.5,
        gpu=GpuTelemetryInfo("amdgpu (1002:1900)","amdgpu",12.0,46.0,14.5,gib/4uL,2uL*gib,800u),
        storageTempC=38.0,wifiTempC=48.0,packagePowerWatts=14.5,
        sensors=listOf(ThermalSensorInfo("k10temp","Tctl",58.5,null,null)),
        history=listOf(TelemetryPointInfo(1uL,"balanced/balance_performance",72.5,3100u,2.1,8uL*gib,20uL*gib,2uL*gib,12.0,46.0,58.5,38.0,14.5)),
    )
    private fun main(block:()->Unit) { test.runOnMainSync(block) }
    private fun find(text:String?=null,editable:Boolean=false,description:String?=null):AccessibilityNodeInfo? {
        fun walk(node:AccessibilityNodeInfo?):AccessibilityNodeInfo? {
            node?:return null
            if (description != null && node.contentDescription?.toString() == description) return node
            if(text!=null&&node.text?.toString()?.contains(text)==true||editable&&node.isEditable)return node
            for(i in 0 until node.childCount)walk(node.getChild(i))?.let{return it}
            return null
        }
        if(Build.VERSION.SDK_INT>=33)test.uiAutomation.clearCache()
        return walk(test.uiAutomation.rootInActiveWindow)
    }
    private fun waitFor(label:String,condition:()->Boolean){val end=SystemClock.uptimeMillis()+7000;while(!condition()&&SystemClock.uptimeMillis()<end)SystemClock.sleep(50);assertTrue(label,condition())}
    private fun click(node:AccessibilityNodeInfo){var n:AccessibilityNodeInfo?=node;while(n!=null&&!n.isClickable)n=n.parent;assertTrue(requireNotNull(n).performAction(AccessibilityNodeInfo.ACTION_CLICK));test.waitForIdleSync()}
    private fun overlay(content: @Composable () -> Unit,check:()->Unit){
        val activity=test.startActivitySync(Intent(test.targetContext,MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        val root=activity.findViewById<FrameLayout>(android.R.id.content);val original=mutableListOf<View>();lateinit var panel:ComposeView
        try{
            main{for(i in 0 until root.childCount)root.getChildAt(i).let{original.add(it);it.visibility=View.INVISIBLE};panel=ComposeView(activity).apply{setContent{KiteTheme{Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState())){content()}}}};root.addView(panel,FrameLayout.LayoutParams(-1,-1))}
            test.waitForIdleSync();check()
        }finally{main{panel.disposeComposition();root.removeView(panel);original.forEach{it.visibility=View.VISIBLE};activity.finish()}}
    }
    private fun capture(name:String){val bitmap=requireNotNull(test.uiAutomation.takeScreenshot());File(test.targetContext.getExternalFilesDir(null),name).outputStream().use{bitmap.compress(Bitmap.CompressFormat.PNG,100,it)};bitmap.recycle()}

    @Test fun metricsAndEditableBudgetRenderAndSubmitBinaryGiB(){
        val saved=AtomicReference<ULong?>(null)
        overlay({HostResourcesCard(profile(),true,false,{}, {saved.set(it)})}){
            waitFor("Resource overview"){find("Agent 内存预算")!=null}
            assertNotNull(find("72.5%"));assertNotNull(find("8 核 16 线程"));assertNotNull(find("2.0 GiB / 10.0 GiB"));assertNotNull(find("系统内存上限已生效"))
            capture("host-resources-normal.png")
            click(requireNotNull(find("调整 Agent 内存上限")))
            waitFor("Budget input"){find(editable=true)!=null}
            val args=Bundle().apply{putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,"6")}
            assertTrue(requireNotNull(find(editable=true)).performAction(AccessibilityNodeInfo.ACTION_SET_TEXT,args));test.waitForIdleSync()
            waitFor("Edited budget text"){find(editable=true)?.text?.toString()=="6"}
            capture("host-resources-limit-dialog.png")
            click(requireNotNull(find("保存上限")));waitFor("Exact binary budget callback: ${saved.get()}"){saved.get()==6uL*gib}
        }
    }
    @Test fun criticalMemoryShowsPausedStartsAndOfflineHasNoInventedMetrics(){
        val critical=profile().copy(agentMemoryUsedBytes=19uL*gib/2uL,memoryPressure=HostMemoryPressure.CRITICAL,reason=MemoryWarningReason.AGENT_BUDGET,canStartAgents=false)
        overlay({HostResourcesCard(critical,true,false,{}, {})}){
            waitFor("Critical warning"){find("Agent 内存接近上限")!=null};assertNotNull(find("已暂停新建"));capture("host-resources-critical.png")
        }
        overlay({HostResourcesCard(null,false,false,{}, {})}){
            waitFor("Disconnected state"){find("连接这台主机后查看实时资源")!=null};assertNull(find("0.0 GiB"));assertNull(find("上限已生效"))
        }
    }
    private fun withEmptyWorkspace(check: (MainActivity, HostCheckViewModel, MutableStateFlow<CoreSnapshot?>, CoreSnapshot) -> Unit) {
        assumeTrue(InstrumentationRegistry.getArguments().getString("qa_native_history") == "true")
        val activity = test.startActivitySync(Intent(test.targetContext, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) as MainActivity
        lateinit var vm: HostCheckViewModel
        main { vm = ViewModelProvider(activity)[HostCheckViewModel::class.java] }
        waitFor("Core initialized") { vm.engine.state.value?.initialized == true }
        val saved = requireNotNull(vm.engine.state.value)
        assumeTrue("Requires an empty, isolated app", saved.hosts.isEmpty())
        @Suppress("UNCHECKED_CAST")
        val display = vm.engine.javaClass.getDeclaredField("current").apply { isAccessible = true }.get(vm.engine) as MutableStateFlow<CoreSnapshot?>
        try {
            check(activity, vm, display, saved)
        } finally {
            main { display.value = saved; activity.finish() }
        }
    }

    @Test fun warningPreservesTheChatEditorAndSendButtonAboveLandscapeIme() = withEmptyWorkspace { activity, vm, display, saved ->
        val root = activity.findViewById<View>(android.R.id.content)
        val agent = AgentInfo("active", null, "codex", "Chat", "idle", "%test", null, false, false, true)
        val snapshot = saved.copy(
            connection = ConnectionStatus.CONNECTED, selectedHost = "fixture",
            selectedSession = "chat", selectedAgent = agent.id, agents = listOf(agent),
            providers = listOf(ProviderInfo("codex", true, false, false, false, false, false, false, false)),
            agentPause = AgentPauseStatus.RUNNING, responsePhase = ResponsePhase.IDLE,
            composer = saved.composer.copy(ready = true, loading = false, details = ""),
            sessions = listOf(SessionInfo("chat", "codex", "Chat", "", null, false, 0, agent.id, "idle", true, emptyList(), false)),
            hostResources = profile().copy(memoryPressure = HostMemoryPressure.WARNING, reason = MemoryWarningReason.HOST_MEMORY),
        )
        main { display.value = snapshot; vm.settingsVisible = false; vm.rotateDesktop(landscape = false) }
        val input = activity.getString(R.string.message_input)
        val send = activity.getString(R.string.send_prompt)
        waitFor("Regular landscape chat with a resource warning") {
            root.resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE &&
                !vm.showDesktop && find("主机可用内存不足") != null && find(description = input) != null
        }
        click(requireNotNull(find(description = input)))
        fun keyboard() = ViewCompat.getRootWindowInsets(root)?.getInsets(WindowInsetsCompat.Type.ime())?.bottom ?: 0
        waitFor("Soft keyboard occupies the lower part of the window") { keyboard() > root.height / 3 }
        test.uiAutomation.waitForIdle(400, 4000)
        capture("landscape-chat-warning-ime.png")
        val density = root.resources.displayMetrics.density
        fun verifyVisible(label: String, minHeight: Int) {
            val bounds = Rect().also(requireNotNull(find(description = label)) { "Missing $label" }::getBoundsInScreen)
            assertTrue("$label: $bounds", bounds.height() >= minHeight * density - 1 && bounds.bottom <= root.height - keyboard())
        }
        verifyVisible(input, 20)
        verifyVisible(send, 48)
    }

    @Test fun workspaceWarningShowsOnlyTheSummaryAndOpensHostDetails() = withEmptyWorkspace { _, vm, display, saved ->
        val host = HostRecord("warning", "studio-a", 22u, "tester", null, null, 47989u)
        val other = host.copy(id = "other", host = "studio-b")
        val warning = profile().copy(
            memoryAvailableBytes = gib, memoryPressure = HostMemoryPressure.WARNING,
            reason = MemoryWarningReason.HOST_MEMORY, canStartAgents = false,
        )
        val connection = HostConnectionInfo(host.id, ConnectionStatus.CONNECTED, TerminalBackendKind.HERDR_CORE,
            warning, emptyList(), null, emptyList(), SessionSortOrder.NEWEST)
        val second = connection.copy(hostId = other.id, resources = profile())
        val snapshot = saved.copy(connection = ConnectionStatus.CONNECTED, selectedHost = host.id, hosts = listOf(host, other),
            hostConnections = listOf(connection, second), hostResources = warning)
        fun bounds(text: String) = Rect().also(requireNotNull(find(text))::getBoundsInScreen)
        main { vm.settingsVisible = false; display.value = snapshot }
        waitFor("Compact warning") { find("主机可用内存不足") != null && find("详情") != null }
        test.uiAutomation.waitForIdle(200, 4000)
        assertNull(find("已暂停新建"))
        capture("workspace-memory-warning.png")
        click(requireNotNull(find("主机可用内存不足")))
        waitFor("Full explanation in the selected host's settings") {
            vm.settingsVisible && vm.form.id == host.id && find("已暂停新建") != null
        }
        val title = bounds(host.host)
        assertTrue("Host identity is above the resource metrics", title.bottom <= bounds("主机资源").top)
        test.uiAutomation.waitForIdle(200, 4000)
        capture("host-resources-title.png")
        val scroll = generateSequence(find("主机资源")) { it.parent }.first { it.isScrollable }
        assertTrue(scroll.performAction(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD))
        test.uiAutomation.waitForIdle(200, 4000)
        assertEquals("Host name stays pinned", title, bounds(host.host))
        main { vm.hostEditorVisible = false }
        val edit = test.targetContext.getString(R.string.host_edit_named, other.host)
        waitFor("Other host in the list") { find(description = edit) != null }
        click(requireNotNull(find(description = edit)))
        waitFor("Resource page follows the edited host, not the active chat") {
            vm.form.id == other.id && find(other.host) != null && find("主机资源") != null
        }
        main { vm.updateForm(vm.form.copy(host = "unsaved.example")) }
        test.uiAutomation.waitForIdle(200, 4000)
        assertTrue(bounds(other.host).bottom <= bounds("主机资源").top)
        val healthy = profile()
        main {
            vm.settingsVisible = false
            display.value = snapshot.copy(hostResources = healthy, hostConnections = listOf(connection.copy(resources = healthy), second))
        }
        waitFor("Recovered host clears the warning") { find("主机可用内存不足") == null && find("新建会话") != null }
    }

    @Test fun backgroundWarningUsesTheRealNotificationManager(){
        val activity=test.startActivitySync(Intent(test.targetContext,MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        val engine=(test.targetContext.applicationContext as KiteApplication).engine
        val host="resource-qa-"+UUID.randomUUID();val manager=test.targetContext.getSystemService(NotificationManager::class.java)
        try{
            waitFor("Core initialization"){engine.state.value?.initialized==true}
            val state=requireNotNull(engine.state.value).copy(selectedHost=host,connection=ConnectionStatus.CONNECTED,
                hostResources=profile().copy(memoryPressure=HostMemoryPressure.CRITICAL,reason=MemoryWarningReason.AGENT_BUDGET,canStartAgents=false))
            ResourceNotifications(test.targetContext).observe(state,false)
            waitFor("System resource warning"){manager.activeNotifications.any{it.tag=="resource-$host"}}
            val posted=manager.activeNotifications.first{it.tag=="resource-$host"}.notification
            assertNotNull(posted.contentIntent);assertEquals("Agent 内存接近上限",posted.extras.getString("android.title"))
        }finally{manager.cancel("resource-$host",3);test.targetContext.getSharedPreferences("host-resource-alerts",0).edit().remove("$host/time").remove("$host/level").apply();main{activity.finish()}}
    }
}
