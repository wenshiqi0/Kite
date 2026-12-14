package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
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
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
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

@Composable
internal fun AssociatedTasks(
    context: String,
    tasks: List<SubagentInfo>,
    failed: Boolean,
    connected: Boolean,
    modifier: Modifier = Modifier,
    initiallyExpanded: Boolean = false,
    inspect: ((SubagentInfo) -> Unit)? = null,
    workflowSummary: WorkflowStageSummaryInfo? = null,
) {
    if (tasks.isEmpty() && !failed) return
    var expanded by rememberSaveable(context) { mutableStateOf(initiallyExpanded) }
    // Provider ancestry remains in each record for read authorization, never UI indentation.
    val rows = remember(tasks) { tasks.distinctBy { it.id } }
    val stagePills = remember(workflowSummary) { workflowStagePills(workflowSummary) }
    val active = rows.count { (it.connected ?: connected) && it.status in listOf("working", "starting") }
    val completed = rows.count { sessionStatus(it.status, it.connected ?: connected) in listOf(SessionStatus.Completed, SessionStatus.Released) }
    Column(modifier.fillMaxWidth()) {
        Row(
            Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable { expanded = !expanded }.padding(horizontal = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            ProductIcon(Mark.Chevron, modifier = Modifier.size(15.dp).rotate(if (expanded) 0f else -90f))
            Text(stringResource(R.string.associated_tasks_count, rows.size), color = KiteColors.Muted, fontSize = 12.sp)
            if (stagePills.isNotEmpty()) {
                Row(
                    modifier = Modifier.weight(1f).horizontalScroll(rememberScrollState()),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    stagePills.forEach { pill ->
                        val color = when (pill.tone) {
                            WorkflowStageTone.ACCENT -> KiteColors.Running
                            WorkflowStageTone.WARNING -> KiteColors.Warning
                            WorkflowStageTone.SUCCESS -> KiteColors.Success
                            WorkflowStageTone.ERROR -> MaterialTheme.colorScheme.error
                        }
                        Surface(
                            color = color.copy(alpha = 0.14f),
                            shape = RoundedCornerShape(6.dp),
                        ) {
                            Text(
                                text = stringResource(pill.labelRes, pill.count),
                                fontSize = 10.sp,
                                color = color,
                                maxLines = 1,
                                modifier = Modifier.padding(horizontal = 5.dp, vertical = 1.dp),
                            )
                        }
                    }
                }
            } else {
                if (active > 0) Text(stringResource(R.string.associated_tasks_active, active), color = KiteColors.Running, fontSize = 11.sp)
                if (completed > 0) Text(stringResource(R.string.associated_tasks_completed, completed), color = KiteColors.Success, fontSize = 11.sp)
            }
        }
        if (expanded) {
            if (failed) Text(stringResource(R.string.associated_tasks_unavailable), color = KiteColors.Warning, fontSize = 11.sp, modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp))
            // Keep the header reachable and leave the main conversation room to read.
            val label = stringResource(R.string.associated_tasks_title)
            LazyColumn(Modifier.fillMaxWidth().heightIn(max = 96.dp).semantics { contentDescription = label }) {
                items(rows, key = { it.id }) { task ->
                    Row(
                        Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(enabled = inspect != null) { inspect?.invoke(task) }.padding(horizontal = 12.dp, vertical = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(1.dp)) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(5.dp),
                            ) {
                                Text(
                                    associatedTaskTitle(task),
                                    fontSize = 12.sp,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    color = KiteColors.Text,
                                    modifier = Modifier.weight(1f, fill = false),
                                )
                                PermissionPolicyBadge(task.delegationPolicy, task.inheritedFromParent)
                            }
                            val roleLabel = subagentRoleLabel(task.role, task.label)
                            val source = listOfNotNull(
                                task.machine,
                                roleLabel,
                                task.task.takeIf { task.sessionId != null && it.isNotBlank() },
                            ).joinToString(" · ")
                            if (task.provider != null || source.isNotEmpty()) {
                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                                    task.provider?.let { HarnessIcon(it, Modifier.size(14.dp)) }
                                    if (source.isNotEmpty()) Text(source, fontSize = 10.sp, color = KiteColors.Muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                            }
                            if (task.name.isNotBlank() && task.name != associatedTaskTitle(task)) Text(task.name, fontSize = 10.sp, color = KiteColors.Muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                        SessionStatusBadge(sessionStatus(if (failed && task.sessionId == null && task.status in listOf("working", "blocked", "question", "starting")) "unknown" else task.status, task.connected ?: connected))
                    }
                }
            }
        }
    }
}
