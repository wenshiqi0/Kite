package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.SessionHandoffOriginInfo
import io.github.wenshiqi0.kite.core.SubagentInfo
import io.github.wenshiqi0.kite.core.WorkflowStageSummaryInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors

internal fun associatedTaskTitle(task: SubagentInfo): String = if (task.sessionId != null) task.name else task.task.substringAfterLast('/').ifBlank { task.name }

@Composable
internal fun PermissionPolicyBadge(
    policy: String?,
    inheritedFromParent: Boolean,
    modifier: Modifier = Modifier,
) {
    val badge = delegationPermissionBadge(policy, inheritedFromParent) ?: return
    val (bg, fg) = when (badge.tone) {
        PermissionPolicyTone.ACCENT -> KiteColors.AccentSurface to KiteColors.Accent
        PermissionPolicyTone.WARNING -> KiteColors.WarningSurface to KiteColors.Warning
        PermissionPolicyTone.MUTED -> KiteColors.Raised to KiteColors.Muted
    }
    Surface(
        color = bg,
        shape = RoundedCornerShape(5.dp),
        border = BorderStroke(1.dp, fg.copy(alpha = 0.35f)),
        modifier = modifier,
    ) {
        Text(
            text = stringResource(badge.labelRes),
            fontSize = 9.sp,
            fontWeight = FontWeight.Medium,
            color = fg,
            maxLines = 1,
            modifier = Modifier.padding(horizontal = 5.dp, vertical = 1.dp),
        )
    }
}

@Composable
internal fun HandoffOriginBadge(
    origin: SessionHandoffOriginInfo,
    modifier: Modifier = Modifier,
) {
    val summary = handoffOriginSummary(origin, providerLabel(origin.fromProvider))
    Surface(
        color = KiteColors.AccentSurface,
        shape = RoundedCornerShape(6.dp),
        border = BorderStroke(1.dp, KiteColors.Accent.copy(alpha = 0.35f)),
        modifier = modifier,
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(3.dp),
        ) {
            ProductIcon(Mark.Handoff, KiteColors.Accent, Modifier.size(10.dp))
            Text(
                text = stringResource(R.string.handoff_origin_badge, summary),
                fontSize = 9.sp,
                color = KiteColors.Accent,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

internal data class AssociatedTaskRow(val task: SubagentInfo, val status: SessionStatus) {
    val running = status == SessionStatus.Running || status == SessionStatus.Starting
}

internal class AssociatedTaskList(tasks: List<SubagentInfo>, val failed: Boolean, connected: Boolean) {
    // Keep Core's flat ordering and original read targets, even for nested and cross-host tasks.
    val rows = tasks.distinctBy { it.id }.map { task ->
        val stale = failed && task.sessionId == null && task.status in listOf("working", "starting", "blocked", "question")
        AssociatedTaskRow(task, sessionStatus(if (stale) "unknown" else task.status, task.connected ?: connected))
    }
    val activeCount = rows.count { it.running }
    val completedCount = rows.count { it.status == SessionStatus.Completed || it.status == SessionStatus.Released }
    val hasContent = rows.isNotEmpty() || failed
}

// Animate only the mark, so the count and touch target stay fixed.
@Composable
private fun Modifier.taskMotion(running: Boolean): Modifier {
    if (!running) return this
    val lift = rememberInfiniteTransition(label = "task").animateFloat(
        initialValue = -1.5f, targetValue = 1.5f,
        animationSpec = infiniteRepeatable(tween(420), RepeatMode.Reverse),
        label = "task-lift",
    )
    return graphicsLayer { translationY = lift.value.dp.toPx() }
}

@Composable
internal fun TaskPanelIcon(running: Boolean) {
    ProductIcon(
        Mark.Branch, if (running) KiteColors.Running else KiteColors.Link,
        Modifier.size(24.dp).taskMotion(running),
    )
}

@Composable
internal fun AssociatedTaskPanel(
    tasks: AssociatedTaskList,
    provider: String,
    splitMode: Boolean,
    onClose: () -> Unit,
    inspect: (SubagentInfo) -> Unit,
    modifier: Modifier = Modifier,
    workflowSummary: WorkflowStageSummaryInfo? = null,
) {
    val running = tasks.activeCount > 0
    val stages = workflowStagePills(workflowSummary?.takeIf {
        !tasks.failed && it.total.toInt() == tasks.rows.size && it.running.toInt() == tasks.activeCount
    })
    Column(
        modifier.fillMaxSize().background(KiteColors.Surface)
            .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Vertical)),
    ) {
        SwarmHeader(
            title = stringResource(R.string.associated_tasks_count, tasks.rows.size),
            meta = if (stages.isNotEmpty() || tasks.rows.isEmpty()) null else listOf(
                stringResource(R.string.associated_tasks_active, tasks.activeCount),
                stringResource(R.string.associated_tasks_completed, tasks.completedCount),
            ).joinToString(" · "),
            working = running, splitMode = splitMode, onClose = onClose,
            collapseLabel = R.string.associated_tasks_collapse,
            icon = { TaskPanelIcon(running) },
        )
        if (tasks.failed) {
            Text(stringResource(R.string.associated_tasks_unavailable), color = KiteColors.Warning,
                fontSize = 12.sp, modifier = Modifier.fillMaxWidth().background(KiteColors.WarningSurface).padding(12.dp))
        }
        if (stages.isNotEmpty()) {
            Row(
                Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(start = 12.dp, end = 12.dp, top = 10.dp),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                stages.forEach { pill ->
                    val color = when (pill.tone) {
                        WorkflowStageTone.ACCENT -> KiteColors.Running
                        WorkflowStageTone.WARNING -> KiteColors.Warning
                        WorkflowStageTone.SUCCESS -> KiteColors.Success
                        WorkflowStageTone.ERROR -> MaterialTheme.colorScheme.error
                    }
                    Surface(color = color.copy(alpha = 0.14f), shape = RoundedCornerShape(6.dp)) {
                        Text(stringResource(pill.labelRes, pill.count), fontSize = 12.sp, color = color,
                            maxLines = 1, modifier = Modifier.padding(horizontal = 7.dp, vertical = 3.dp))
                    }
                }
            }
        }
        val label = stringResource(R.string.associated_tasks_title)
        LazyColumn(
            Modifier.fillMaxSize().semantics { contentDescription = label },
            contentPadding = PaddingValues(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            items(tasks.rows, key = { it.task.id }) { row ->
                TaskCard(row, provider) { inspect(row.task) }
            }
        }
    }
}

@Composable
private fun TaskCard(row: AssociatedTaskRow, parentProvider: String, inspect: () -> Unit) {
    val task = row.task
    val title = associatedTaskTitle(task).ifBlank { task.id.take(8) }
    val details = listOfNotNull(task.machine, task.role, task.label, if (task.sessionId == null) task.name else task.task)
        .map { it.trim() }.filter { it.isNotEmpty() && it != title }.distinct().joinToString(" · ")
    Surface(onClick = inspect, color = KiteColors.Raised, shape = RoundedCornerShape(12.dp)) {
        Row(
            Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(12.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            HarnessIcon(task.provider ?: parentProvider, Modifier.size(26.dp).taskMotion(row.running))
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Text(title, fontSize = 14.sp, fontWeight = FontWeight.Medium, maxLines = 2,
                    overflow = TextOverflow.Ellipsis, color = KiteColors.Text)
                if (details.isNotEmpty()) Text(details, fontSize = 12.sp, color = KiteColors.Muted,
                    maxLines = 2, overflow = TextOverflow.Ellipsis)
                PermissionPolicyBadge(task.delegationPolicy, task.inheritedFromParent)
            }
            SessionStatusBadge(row.status)
            ProductIcon(Mark.Chevron, KiteColors.Muted, Modifier.size(14.dp).rotate(-90f))
        }
    }
}
