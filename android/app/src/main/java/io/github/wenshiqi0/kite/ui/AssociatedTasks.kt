package io.github.wenshiqi0.kite.ui

import android.animation.ValueAnimator
import androidx.compose.foundation.BorderStroke
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathMeasure
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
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

internal data class TaskRoutePulse(
    val start: Float,
    val end: Float,
    val opacity: Float,
    val tipGlow: Float,
)

internal data class TaskRouteFlowState(
    val left: TaskRoutePulse,
    val right: TaskRoutePulse,
) {
    companion object {
        const val CYCLE_MS = 1600
        private const val STREAK_LENGTH = 0.42f

        fun sample(phase: Float): TaskRouteFlowState {
            val normalized = ((phase % 1f) + 1f) % 1f
            val rightPhase = (normalized + 0.5f) % 1f
            return TaskRouteFlowState(left = pulse(normalized), right = pulse(rightPhase))
        }

        private fun pulse(phase: Float): TaskRoutePulse {
            val travel = phase * (1f + STREAK_LENGTH)
            val end = travel.coerceAtMost(1f)
            val start = (travel - STREAK_LENGTH).coerceAtLeast(0f)
            val fadeIn = smoothstep(phase / 0.12f)
            val fadeOut = 1f - smoothstep((phase - 0.85f) / 0.15f)
            val tipGlow = if (phase > 0.56f && phase < 0.96f) {
                kotlin.math.sin(Math.PI * (phase - 0.56f) / 0.40f).toFloat()
            } else {
                0f
            }
            return TaskRoutePulse(
                start = start,
                end = end,
                opacity = (fadeIn * fadeOut).coerceIn(0f, 1f),
                tipGlow = tipGlow.coerceIn(0f, 1f),
            )
        }

        private fun smoothstep(value: Float): Float {
            val t = value.coerceIn(0f, 1f)
            return t * t * (3f - 2f * t)
        }
    }
}

internal fun taskPanelIconColor(running: Boolean, active: Boolean = false): Color = when {
    running -> KiteColors.Running
    active -> KiteColors.Link
    else -> KiteColors.Muted
}

internal fun taskPanelRunningRailColor(): Color = KiteColors.Muted

private fun buildRoundedTriangle(
    target: Path,
    tipX: Float, tipY: Float,
    w1X: Float, w1Y: Float,
    w2X: Float, w2Y: Float,
    radius: Float,
) {
    val xs = floatArrayOf(tipX, w1X, w2X)
    val ys = floatArrayOf(tipY, w1Y, w2Y)
    target.reset()
    for (i in 0 until 3) {
        val prev = (i + 2) % 3
        val next = (i + 1) % 3
        val v1x = xs[prev] - xs[i]
        val v1y = ys[prev] - ys[i]
        val v2x = xs[next] - xs[i]
        val v2y = ys[next] - ys[i]
        val l1 = kotlin.math.hypot(v1x.toDouble(), v1y.toDouble()).toFloat()
        val l2 = kotlin.math.hypot(v2x.toDouble(), v2y.toDouble()).toFloat()
        val r = minOf(radius, l1 * 0.3f, l2 * 0.3f)
        val sx = xs[i] + v1x / l1 * r
        val sy = ys[i] + v1y / l1 * r
        val ex = xs[i] + v2x / l2 * r
        val ey = ys[i] + v2y / l2 * r
        if (i == 0) target.moveTo(sx, sy) else target.lineTo(sx, sy)
        target.quadraticTo(xs[i], ys[i], ex, ey)
    }
    target.close()
}

internal fun shouldAnimateTaskRouteFlow(
    running: Boolean,
    animatorsEnabled: Boolean = ValueAnimator.areAnimatorsEnabled(),
): Boolean = running && animatorsEnabled

internal fun taskPanelRailColor(
    running: Boolean,
    active: Boolean,
    animatorsEnabled: Boolean,
): Color = if (shouldAnimateTaskRouteFlow(running = running, animatorsEnabled = animatorsEnabled)) {
    taskPanelRunningRailColor()
} else {
    taskPanelIconColor(running = running, active = active)
}

@Composable
internal fun TaskPanelIcon(running: Boolean, active: Boolean = false) {
    val animatorsEnabled = ValueAnimator.areAnimatorsEnabled()
    val flow = if (shouldAnimateTaskRouteFlow(running = running, animatorsEnabled = animatorsEnabled)) {
        val phase by rememberInfiniteTransition(label = "task-flow").animateFloat(
            initialValue = 0f,
            targetValue = 1f,
            animationSpec = infiniteRepeatable(
                animation = tween(TaskRouteFlowState.CYCLE_MS, easing = LinearEasing),
                repeatMode = RepeatMode.Restart,
            ),
            label = "task-flow-phase",
        )
        TaskRouteFlowState.sample(phase)
    } else {
        null
    }
    val railColor = taskPanelRailColor(running = running, active = active, animatorsEnabled = animatorsEnabled)
    val rails = remember { Path() }
    val leftRoute = remember { Path() }
    val rightRoute = remember { Path() }
    val leftHead = remember { Path() }
    val rightHead = remember { Path() }
    val measure = remember { PathMeasure() }
    val segment = remember { Path() }
    val lead = remember { Path() }
    Canvas(Modifier.size(24.dp)) {
        val unit = size.minDimension / 24f
        val ox = (size.width - 24f * unit) / 2f
        val oy = (size.height - 24f * unit) / 2f
        fun x(v: Float) = ox + v * unit
        fun y(v: Float) = oy + v * unit

        leftRoute.reset()
        leftRoute.moveTo(x(12f), y(20.6f))
        leftRoute.lineTo(x(12f), y(15.8f))
        leftRoute.cubicTo(x(12f), y(11.4f), x(9.5f), y(9.2f), x(6.4f), y(6.7f))

        rightRoute.reset()
        rightRoute.moveTo(x(12f), y(20.6f))
        rightRoute.lineTo(x(12f), y(15.8f))
        rightRoute.cubicTo(x(12f), y(11.4f), x(14.5f), y(9.2f), x(17.6f), y(6.7f))

        rails.reset()
        rails.moveTo(x(12f), y(20.6f))
        rails.lineTo(x(12f), y(15.8f))
        rails.cubicTo(x(12f), y(11.4f), x(9.5f), y(9.2f), x(6.4f), y(6.7f))
        rails.moveTo(x(12f), y(15.8f))
        rails.cubicTo(x(12f), y(11.4f), x(14.5f), y(9.2f), x(17.6f), y(6.7f))

        buildRoundedTriangle(
            leftHead,
            x(4.4f), y(5.1f),
            x(9.8f), y(5.4f),
            x(5.9f), y(10.2f),
            0.9f * unit,
        )
        buildRoundedTriangle(
            rightHead,
            x(19.6f), y(5.1f),
            x(18.1f), y(10.2f),
            x(14.2f), y(5.4f),
            0.9f * unit,
        )
        val stroke = Stroke(width = 1.85f * unit, cap = StrokeCap.Round, join = StrokeJoin.Round)

        drawPath(rails, railColor, style = stroke)
        drawPath(leftHead, railColor)
        drawPath(rightHead, railColor)

        if (flow == null) return@Canvas

        fun drawStream(route: Path, head: Path, pulse: TaskRoutePulse) {
            if (pulse.end > pulse.start && pulse.opacity > 0.01f) {
                measure.setPath(route, false)
                val len = measure.length
                segment.reset()
                if (measure.getSegment(pulse.start * len, pulse.end * len, segment, true)) {
                    drawPath(segment, KiteColors.Running.copy(alpha = pulse.opacity), style = stroke)
                }
                val tipStart = maxOf(pulse.start, pulse.end - 0.13f)
                if (pulse.end > tipStart && pulse.end < 0.995f) {
                    lead.reset()
                    if (measure.getSegment(tipStart * len, pulse.end * len, lead, true)) {
                        drawPath(lead, KiteColors.Text.copy(alpha = 0.65f * pulse.opacity), style = stroke)
                    }
                }
            }
            if (pulse.tipGlow > 0.01f) {
                drawPath(head, KiteColors.Running.copy(alpha = pulse.tipGlow))
            }
        }

        drawStream(leftRoute, leftHead, flow.left)
        drawStream(rightRoute, rightHead, flow.right)
    }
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
    // Core projects delegated stages even when the native worker list is unavailable.
    val stages = workflowStagePills(workflowSummary)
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
            icon = { TaskPanelIcon(running = running, active = true) },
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
            HarnessIcon(task.provider ?: parentProvider, Modifier.size(26.dp))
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
