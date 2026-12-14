package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.SubagentInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors

internal data class CodexMember(val task: SubagentInfo, val status: SessionStatus) {
    val running = status == SessionStatus.Running || status == SessionStatus.Starting
    val attention = status == SessionStatus.Attention || status == SessionStatus.Question || status == SessionStatus.Failed
    val done = status == SessionStatus.Completed
    val title = associatedTaskTitle(task).ifBlank { task.id.take(8) }
    val visual = when {
        running -> BeeVisualState.Working
        status == SessionStatus.Stopped -> BeeVisualState.Retired
        done || status == SessionStatus.Idle -> BeeVisualState.Parked
        else -> BeeVisualState.Waiting
    }

    fun hiveThread() = HiveThread(
        id = task.id,
        title = title,
        state = when {
            running -> "running"
            done -> "done"
            status == SessionStatus.Failed -> "stuck"
            attention -> "needs"
            else -> ""
        },
        doneCount = if (done) 1 else 0,
        totalCount = 1,
        bees = listOf(task.id),
        status = status,
    )
}

internal class CodexSwarmPresentation(
    val members: List<CodexMember>,
    val failed: Boolean,
    val connected: Boolean,
) {
    val active = members.count { it.running }
    val done = members.count { it.done }
    val alerts = members.filter { it.attention }
    val entry = SwarmEntry(members.isNotEmpty(), active, failed || alerts.isNotEmpty())
}

internal fun codexSwarmPresentation(
    tasks: List<SubagentInfo>,
    failed: Boolean,
    connected: Boolean,
): CodexSwarmPresentation {
    // Core merges native workers and delegated Kite sessions for the associated
    // task list. Only native threads belong to the selected Codex swarm.
    val members = tasks.asSequence()
        .filter { it.sessionId == null && it.hostId == null && it.id.isNotBlank() }
        .distinctBy { it.id }
        .map { task ->
            val status = sessionStatus(task.status, connected)
            val stale = failed && status in listOf(
                SessionStatus.Running, SessionStatus.Starting, SessionStatus.Question, SessionStatus.Attention,
            )
            CodexMember(task, if (stale) SessionStatus.Unknown else status)
        }.toList()
    return CodexSwarmPresentation(members, failed, connected)
}

@Composable
internal fun CodexSwarmPanel(
    swarm: CodexSwarmPresentation,
    title: String,
    splitMode: Boolean,
    onClose: () -> Unit,
    onInspect: (SubagentInfo) -> Unit,
    modifier: Modifier = Modifier,
) {
    var tab by remember { mutableStateOf(SwarmTab.Overview) }
    val members = swarm.members
    val byId = remember(members) { members.associateBy { it.task.id } }
    val warning = when {
        !swarm.connected -> R.string.swarm_disconnected_hint
        swarm.failed -> R.string.codex_swarm_failed
        else -> null
    }
    Column(
        modifier.fillMaxSize().background(KiteColors.Surface)
            .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Vertical)),
    ) {
        SwarmHeader(
            title = stringResource(R.string.codex_swarm_title),
            meta = if (members.isEmpty()) null else stringResource(R.string.codex_swarm_counts, members.size, swarm.active, swarm.done),
            working = swarm.active > 0,
            splitMode = splitMode,
            onClose = onClose,
        ) { HarnessIcon("codex", Modifier.size(18.dp), decorative = true) }
        if (members.isEmpty()) {
            SwarmCenteredState(
                title = stringResource(if (warning != null) R.string.codex_swarm_unavailable else R.string.codex_swarm_empty),
                body = stringResource(warning ?: R.string.codex_swarm_hint),
                watching = false,
                splitMode = splitMode,
                onBack = onClose,
            )
            return@Column
        }
        if (warning != null) {
            Text(
                stringResource(warning), color = KiteColors.Warning, fontSize = 12.sp,
                modifier = Modifier.fillMaxWidth().background(KiteColors.WarningSurface).padding(12.dp),
            )
        }
        SwarmTabRow(tab, swarm.alerts.size, messageCount = null, memberCount = members.size) { tab = it }
        if (tab == SwarmTab.Overview) {
            LazyColumn(
                Modifier.fillMaxSize(), contentPadding = PaddingValues(12.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                item {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        SwarmProgressRing(swarm.done, members.size, swarm.active)
                        Text(title, fontWeight = FontWeight.Medium, fontSize = 15.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    }
                }
                item {
                    fun inspect(id: String) {
                        if (id == "coordinator") onClose() else byId[id]?.let { onInspect(it.task) }
                    }
                    HiveMap(
                        threads = remember(members) { members.map { it.hiveThread() } },
                        visuals = remember(members) { members.associate { it.task.id to it.visual } },
                        totalTasks = members.size,
                        doneTasks = swarm.done,
                        onSelectThread = ::inspect,
                        onInspectMember = ::inspect,
                        coordinator = R.string.codex_swarm_parent,
                        hint = R.string.codex_swarm_hive_hint,
                        showBeeNames = false,
                    )
                }
                if (swarm.alerts.isNotEmpty()) {
                    item { Text(stringResource(R.string.swarm_alerts_title), fontSize = 13.sp, color = KiteColors.Warning) }
                    items(swarm.alerts, key = { it.task.id }) { CodexMemberRow(it, onInspect) }
                }
                if (swarm.active > 0) {
                    item { Text(stringResource(R.string.swarm_running_tasks, swarm.active), fontSize = 13.sp, color = KiteColors.Running) }
                    items(members.filter { it.running }, key = { it.task.id }) { CodexMemberRow(it, onInspect) }
                }
            }
        } else {
            LazyColumn(
                Modifier.fillMaxSize(), contentPadding = PaddingValues(12.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                items(members, key = { it.task.id }) { CodexMemberRow(it, onInspect) }
            }
        }
    }
}

@Composable
private fun CodexMemberRow(member: CodexMember, onInspect: (SubagentInfo) -> Unit) {
    val task = member.task
    Surface(onClick = { onInspect(task) }, color = KiteColors.Raised, shape = RoundedCornerShape(12.dp)) {
        Row(
            Modifier.fillMaxWidth().padding(12.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            SwarmBeeSprite(task.id, member.visual, width = 32.dp)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Text(member.title, color = KiteColors.Text, fontSize = 14.sp, fontWeight = FontWeight.Medium, maxLines = 2, overflow = TextOverflow.Ellipsis)
                val detail = listOf(task.name, task.task).distinct().filter { it.isNotBlank() && it != member.title }
                if (detail.isNotEmpty()) {
                    Text(detail.joinToString(" · "), fontSize = 11.sp, color = KiteColors.Muted, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
            }
            SessionStatusBadge(member.status)
            ProductIcon(Mark.Chevron, KiteColors.Muted, Modifier.size(14.dp))
        }
    }
}
