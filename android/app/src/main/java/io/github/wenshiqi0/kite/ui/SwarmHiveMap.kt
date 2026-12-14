package io.github.wenshiqi0.kite.ui

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.PathMeasure
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.SwarmMemberInfo
import io.github.wenshiqi0.kite.core.SwarmMessageInfo
import io.github.wenshiqi0.kite.core.SwarmSnapshotInfo
import io.github.wenshiqi0.kite.core.SwarmThreadInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

private val HV_RING = arrayOf(
    0 to -1,
    1 to -1,
    1 to 0,
    0 to 1,
    -1 to 1,
    -1 to 0,
)

private val HV_FEW = mapOf(
    1 to intArrayOf(0),
    2 to intArrayOf(5, 1),
    3 to intArrayOf(0, 2, 4),
    4 to intArrayOf(5, 1, 4, 2),
    5 to intArrayOf(5, 0, 1, 4, 2),
)

/**
 * Ring-by-ring axial hexagon spiral around (0, 0), mirroring Antigravity's hiveSlots(n).
 */
internal fun hiveAxialSlots(count: Int): List<Pair<Int, Int>> {
    if (count <= 0) return emptyList()
    HV_FEW[count]?.let { indices ->
        return indices.map { HV_RING[it] }
    }
    val dirs = arrayOf(
        1 to 0,
        0 to 1,
        -1 to 1,
        -1 to 0,
        0 to -1,
        1 to -1,
    )
    val out = ArrayList<Pair<Int, Int>>(count)
    var k = 1
    while (out.size < count) {
        var q = 0
        var r = -k
        for ((dq, dr) in dirs) {
            for (j in 0 until k) {
                out.add(q to r)
                q += dq
                r += dr
            }
        }
        k++
    }
    return out.take(count)
}

private fun hexPath(cx: Float, cy: Float, radius: Float, startDeg: Float = 0f): Path {
    val path = Path()
    for (k in 0 until 6) {
        val rad = ((startDeg + 60f * k) * PI / 180.0)
        val x = cx + (radius * cos(rad)).toFloat()
        val y = cy + (radius * sin(rad)).toFloat()
        if (k == 0) path.moveTo(x, y) else path.lineTo(x, y)
    }
    path.close()
    return path
}

// Member keys are board names on Antigravity and stable thread IDs on Codex.
internal data class HiveThread(
    val id: String,
    val title: String,
    val state: String,
    val doneCount: Int,
    val totalCount: Int,
    val bees: List<String>,
    val status: SessionStatus? = null,
)

private data class PositionedCell(
    val thread: HiveThread?, // null = central coordinator cell
    val cx: Float,
    val cy: Float,
    val progress: Float,
    val accent: Color,
    val fill: Color,
    val bees: List<String>,
)

private data class BeeSpot(
    val name: String,
    val x: Float,
    val y: Float,
    val widthDp: Float,
)

@Composable
internal fun SwarmHiveMap(
    snapshot: SwarmSnapshotInfo,
    onInspectMember: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val members = remember(snapshot.members) { snapshot.members.associateBy { it.name } }
    val threads = remember(snapshot.threads, members) {
        snapshot.threads.map { thread ->
            val bees = thread.members.distinct().filter { it in members }.sortedBy { name ->
                when (members[name]?.status) {
                    "issue", "needs_you" -> 0
                    "waiting_on" -> 1
                    "working" -> 2
                    "waiting" -> 3
                    else -> 4
                }
            }
            HiveThread(thread.id, thread.title, thread.state, thread.doneCount.toInt(), thread.totalCount.toInt(), bees)
        }
    }
    var selectedThreadId by remember(snapshot.swarmId) { mutableStateOf<String?>(null) }
    val latestPost = remember(snapshot.messages, snapshot.finished) {
        if (snapshot.finished) null else snapshot.messages.lastOrNull { !it.isControl && it.agent.isNotBlank() }
    }
    key(snapshot.swarmId) {
        HiveMap(
            threads = threads,
            visuals = remember(members) {
                members.mapValues { (_, member) -> beeVisualState(member.status, member.killed, member.parked) }
            },
            totalTasks = snapshot.counts.totalTasks.toInt().coerceAtLeast(1),
            doneTasks = snapshot.counts.doneTasks.toInt(),
            coordNeedsYou = members["coordinator"]?.status == "needs_you",
            waiting = remember(members) { members.values.filter { it.status == "waiting_on" } },
            latestPost = latestPost,
            selectedThreadId = selectedThreadId,
            onSelectThread = { id -> selectedThreadId = id.takeUnless { it == selectedThreadId } },
            onInspectMember = { name ->
                if (name == "coordinator") selectedThreadId = null
                onInspectMember(name)
            },
            modifier = modifier,
        ) {
            snapshot.threads.find { it.id == selectedThreadId }?.let { thread ->
                HiveSelectedThreadCard(thread, members, onInspectMember) { selectedThreadId = null }
            }
        }
    }
}

@Composable
internal fun HiveMap(
    threads: List<HiveThread>,
    visuals: Map<String, BeeVisualState>,
    totalTasks: Int,
    doneTasks: Int,
    onSelectThread: (String) -> Unit,
    onInspectMember: (String) -> Unit,
    modifier: Modifier = Modifier,
    hint: Int = R.string.swarm_hive_hint,
    coordinator: Int = R.string.swarm_hive_coordinator,
    showBeeNames: Boolean = true,
    coordNeedsYou: Boolean = false,
    waiting: List<SwarmMemberInfo> = emptyList(),
    latestPost: SwarmMessageInfo? = null,
    selectedThreadId: String? = null,
    details: @Composable () -> Unit = {},
) {
    val density = LocalDensity.current
    var zoom by remember { mutableFloatStateOf(1f) }
    val beamTransition = rememberInfiniteTransition(label = "hive-beam")
    val beamT by beamTransition.animateFloat(
        initialValue = 0f,
        targetValue = 1f,
        animationSpec = infiniteRepeatable(
            animation = tween(durationMillis = 1800, easing = LinearEasing),
            repeatMode = RepeatMode.Restart,
        ),
        label = "hive-beam-t",
    )

    Surface(
        modifier = modifier.fillMaxWidth(),
        color = KiteColors.Raised,
        shape = RoundedCornerShape(14.dp),
    ) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(
                        text = stringResource(R.string.swarm_hive_title),
                        fontSize = 13.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = KiteColors.Text,
                    )
                    Text(
                        text = stringResource(hint),
                        fontSize = 11.sp,
                        color = KiteColors.Muted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
                    HiveZoomChip("-") { zoom = (zoom / 1.25f).coerceIn(1f, 2.4f) }
                    if (zoom > 1.05f) {
                        HiveZoomChip(stringResource(R.string.swarm_hive_zoom_fit)) { zoom = 1f }
                    }
                    HiveZoomChip("+") { zoom = (zoom * 1.25f).coerceIn(1f, 2.4f) }
                }
            }

            BoxWithConstraints(Modifier.fillMaxWidth()) {
                val viewportW = maxWidth.value.coerceAtLeast(240f)
                val slots = remember(threads.size) { hiveAxialSlots(threads.size) }
                val kRatio = (sqrt(3.0) / 2.0).toFloat()

                val ux = { q: Int -> 1.5f * q }
                val uy = { q: Int, r: Int -> 2f * kRatio * (r + q / 2f) }
                val xs = listOf(0f) + slots.map { ux(it.first) }
                val ys = listOf(0f) + slots.map { uy(it.first, it.second) }
                val minX = xs.minOrNull() ?: 0f
                val maxX = xs.maxOrNull() ?: 0f
                val minY = ys.minOrNull() ?: 0f
                val maxY = ys.maxOrNull() ?: 0f
                val spanX = maxX - minX + 2f
                val spanY = maxY - minY + 2f * kRatio

                val fit = (viewportW - 12f) / spanX
                val gap = if (fit < 46f) 4f else 7f
                val rFit = (fit - gap / 2f).coerceIn(34f, 84f)
                val radius = (rFit * zoom).coerceIn(34f, 112f)
                val pitch = radius + gap / 2f

                val stageW = max(viewportW, spanX * pitch + 16f)
                val stageH = (spanY * pitch + 18f).coerceAtLeast(190f)
                val ox = stageW / 2f - ((minX + maxX) / 2f) * pitch
                val oy = 9f + kRatio * radius - minY * pitch

                val cells = buildList {
                    add(
                        PositionedCell(
                            thread = null,
                            cx = ox,
                            cy = oy,
                            progress = (doneTasks.toFloat() / totalTasks.toFloat()).coerceIn(0f, 1f),
                            accent = if (coordNeedsYou) KiteColors.Warning else Color(0xFFF7CE5B),
                            fill = Color(0xFF1C1B22),
                            bees = listOf("coordinator"),
                        ),
                    )
                    threads.forEachIndexed { idx, thread ->
                        val (q, r) = slots[idx]
                        val cx = ox + ux(q) * pitch
                        val cy = oy + uy(q, r) * pitch
                        val frac = if (thread.totalCount > 0) {
                            (thread.doneCount.toFloat() / thread.totalCount.toFloat()).coerceIn(0f, 1f)
                        } else {
                            if (thread.state == "done") 1f else 0f
                        }
                        val (fill, accent) = when (thread.state) {
                            "needs", "waiting" -> KiteColors.WarningSurface to KiteColors.Warning
                            "stuck" -> KiteColors.ErrorSurface to KiteColors.Error
                            "running" -> KiteColors.RunningSurface to KiteColors.Running
                            "done" -> KiteColors.SuccessSurface to KiteColors.Success
                            else -> KiteColors.Surface to KiteColors.Line
                        }
                        add(PositionedCell(thread, cx, cy, frac, accent, fill, thread.bees))
                    }
                }

                // Compute bee positions in dp for crisp sprites & link geometry.
                val beeSpots = LinkedHashMap<String, BeeSpot>()
                val queenWidth = (radius * 0.62f).coerceIn(28f, 52f)
                beeSpots["coordinator"] = BeeSpot("coordinator", ox, oy - radius * 0.10f, queenWidth)

                val beeWidth = (radius * 0.42f).coerceIn(20f, 36f)
                for (cell in cells) {
                    if (cell.thread == null) continue
                    val visible = cell.bees.take(4)
                    val cols = if (visible.size <= 2) visible.size.coerceAtLeast(1) else 2
                    val rowsCount = if (visible.size > 2) 2 else 1
                    val spacingX = (radius * 0.56f).coerceIn(22f, 44f)
                    val spacingY = (radius * 0.40f).coerceIn(18f, 30f)
                    val baseY = cell.cy + radius * (if (rowsCount == 2) 0.08f else 0.22f)
                    visible.forEachIndexed { idx, name ->
                        val row = idx / cols
                        val col = idx % cols
                        val rowLen = if (row == rowsCount - 1) visible.size - row * cols else cols
                        val bx = cell.cx + (col - (rowLen - 1) / 2f) * spacingX
                        val by = baseY + (row - (rowsCount - 1) / 2f) * spacingY
                        if (name !in beeSpots) {
                            beeSpots[name] = BeeSpot(name, bx, by, beeWidth)
                        }
                    }
                }

                val scroll = rememberScrollState()
                Box(
                    Modifier
                        .fillMaxWidth()
                        .horizontalScroll(scroll)
                        .clip(RoundedCornerShape(10.dp))
                        .background(KiteColors.Background.copy(alpha = 0.72f)),
                ) {
                    Box(
                        Modifier
                            .width(stageW.dp)
                            .height(stageH.dp)
                            .pointerInput(cells, radius) {
                                detectTapGestures { offset ->
                                    val tapX = offset.x / density.density
                                    val tapY = offset.y / density.density
                                    val hit = cells.minByOrNull { hypot((tapX - it.cx).toDouble(), (tapY - it.cy).toDouble()) }
                                    if (hit != null && hypot((tapX - hit.cx).toDouble(), (tapY - hit.cy).toDouble()) <= radius * 0.96f) {
                                        if (hit.thread == null) {
                                            onInspectMember("coordinator")
                                        } else {
                                            onSelectThread(hit.thread.id)
                                        }
                                    }
                                }
                            },
                    ) {
                        // Layer 1: Hexagon cells, progress arcs, wait arrows, and newest post beam.
                        Canvas(Modifier.width(stageW.dp).height(stageH.dp)) {
                            val d = density.density
                            val rPx = radius * d

                            for (cell in cells) {
                                val cxPx = cell.cx * d
                                val cyPx = cell.cy * d
                                val baseHex = hexPath(cxPx, cyPx, rPx, 0f)
                                drawPath(baseHex, color = cell.fill)
                                drawPath(
                                    baseHex,
                                    color = KiteColors.Line.copy(alpha = 0.85f),
                                    style = Stroke(width = 1.2f * d, join = StrokeJoin.Round),
                                )
                                // Progress perimeter arc.
                                if (cell.progress > 0f) {
                                    val progHex = hexPath(cxPx, cyPx, rPx - 2.2f * d, -120f)
                                    val pm = PathMeasure()
                                    pm.setPath(progHex, true)
                                    val segment = Path()
                                    pm.getSegment(0f, pm.length * cell.progress.coerceIn(0f, 1f), segment, true)
                                    drawPath(
                                        segment,
                                        color = cell.accent,
                                        style = Stroke(width = 2.4f * d, cap = StrokeCap.Round, join = StrokeJoin.Round),
                                    )
                                }
                                if (cell.thread != null && cell.thread.id == selectedThreadId) {
                                    drawPath(
                                        hexPath(cxPx, cyPx, rPx + 2f * d, 0f),
                                        color = KiteColors.Accent,
                                        style = Stroke(width = 2f * d, join = StrokeJoin.Round),
                                    )
                                }
                            }

                            // Waiting dashed links (bee -> awaited bee).
                            val dashEffect = PathEffect.dashPathEffect(floatArrayOf(5f * d, 4f * d), 0f)
                            for (member in waiting) {
                                val target = member.waitingOn ?: continue
                                val a = beeSpots[member.name] ?: continue
                                val b = beeSpots[target] ?: continue
                                val x1 = a.x * d; val y1 = a.y * d
                                val x2 = b.x * d; val y2 = b.y * d
                                val dx = x2 - x1; val dy = y2 - y1
                                val len = hypot(dx.toDouble(), dy.toDouble()).toFloat().coerceAtLeast(1f)
                                if (len < 36f * d) continue
                                val vx = dx / len; val vy = dy / len
                                val sx = x1 + vx * (16f * d); val sy = y1 + vy * (16f * d)
                                val ex = x2 - vx * (18f * d); val ey = y2 - vy * (18f * d)
                                val mx = (sx + ex) / 2f - vy * (14f * d)
                                val my = (sy + ey) / 2f + vx * (14f * d)
                                val curve = Path().apply { moveTo(sx, sy); quadraticTo(mx, my, ex, ey) }
                                drawPath(curve, color = KiteColors.Warning.copy(alpha = 0.85f), style = Stroke(1.6f * d, pathEffect = dashEffect, cap = StrokeCap.Round))
                                // Arrowhead
                                val adx = ex - mx; val ady = ey - my
                                val aLen = hypot(adx.toDouble(), ady.toDouble()).toFloat().coerceAtLeast(1f)
                                val uxA = adx / aLen; val uyA = ady / aLen
                                val bx = ex - uxA * (7f * d); val by = ey - uyA * (7f * d)
                                val arrow = Path().apply {
                                    moveTo(ex, ey)
                                    lineTo(bx - uyA * 3.5f * d, by + uxA * 3.5f * d)
                                    lineTo(bx + uyA * 3.5f * d, by - uxA * 3.5f * d)
                                    close()
                                }
                                drawPath(arrow, color = KiteColors.Warning)
                            }

                            // Newest board post beam animation.
                            if (latestPost != null) {
                                val src = beeSpots[latestPost.agent]
                                if (src != null) {
                                    for (dstName in latestPost.mentions.take(3)) {
                                        val dst = beeSpots[dstName] ?: continue
                                        val x1 = src.x * d; val y1 = src.y * d
                                        val x2 = dst.x * d; val y2 = dst.y * d
                                        val dx = x2 - x1; val dy = y2 - y1
                                        val len = hypot(dx.toDouble(), dy.toDouble()).toFloat().coerceAtLeast(1f)
                                        if (len < 30f * d) continue
                                        val vx = dx / len; val vy = dy / len
                                        val sx = x1 + vx * 14f * d; val sy = y1 + vy * 14f * d
                                        val ex = x2 - vx * 14f * d; val ey = y2 - vy * 14f * d
                                        val mx = (sx + ex) / 2f - vy * 12f * d
                                        val my = (sy + ey) / 2f + vx * 12f * d
                                        val beamPath = Path().apply { moveTo(sx, sy); quadraticTo(mx, my, ex, ey) }
                                        drawPath(beamPath, color = KiteColors.Running.copy(alpha = 0.55f), style = Stroke(1.8f * d, cap = StrokeCap.Round))
                                        val inv = 1f - beamT
                                        val px = inv * inv * sx + 2f * inv * beamT * mx + beamT * beamT * ex
                                        val py = inv * inv * sy + 2f * inv * beamT * my + beamT * beamT * ey
                                        drawCircle(KiteColors.Running, radius = 3.2f * d, center = Offset(px, py))
                                    }
                                }
                            }
                        }

                        // Layer 2: Cell labels.
                        for (cell in cells) {
                            val labelW = (radius * 1.48f).coerceAtLeast(54f)
                            if (cell.thread == null) {
                                Column(
                                    modifier = Modifier
                                        .width(labelW.dp)
                                        .offset {
                                            IntOffset(
                                                ((cell.cx - labelW / 2f) * density.density).roundToInt(),
                                                ((cell.cy + radius * 0.19f) * density.density).roundToInt(),
                                            )
                                        },
                                    horizontalAlignment = Alignment.CenterHorizontally,
                                ) {
                                    Text(
                                        text = stringResource(coordinator),
                                        fontSize = 10.sp,
                                        fontWeight = FontWeight.SemiBold,
                                        lineHeight = 12.sp,
                                        color = KiteColors.Text,
                                        maxLines = 1,
                                    )
                                    Text(
                                        text = if (coordNeedsYou) stringResource(R.string.swarm_member_status_needs_you) else "$doneTasks/$totalTasks",
                                        fontSize = 9.sp,
                                        lineHeight = 11.sp,
                                        color = if (coordNeedsYou) KiteColors.Warning else KiteColors.Muted,
                                        maxLines = 1,
                                    )
                                }
                            } else {
                                Column(
                                    modifier = Modifier
                                        .width(labelW.dp)
                                        .offset {
                                            IntOffset(
                                                ((cell.cx - labelW / 2f) * density.density).roundToInt(),
                                                ((cell.cy - kRatio * radius + 8f) * density.density).roundToInt(),
                                            )
                                        },
                                    horizontalAlignment = Alignment.CenterHorizontally,
                                ) {
                                    Text(
                                        text = cell.thread.title,
                                        fontSize = if (radius >= 68f) 10.sp else 9.sp,
                                        fontWeight = FontWeight.Medium,
                                        lineHeight = 12.sp,
                                        color = KiteColors.Text,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                    Text(
                                        text = cell.thread.status?.let { stringResource(it.label) }
                                            ?: "${cell.thread.doneCount}/${cell.thread.totalCount}" +
                                            if (cell.bees.size > 4) " · +${cell.bees.size - 4}" else "",
                                        fontSize = 9.sp,
                                        lineHeight = 11.sp,
                                        color = KiteColors.Muted,
                                        maxLines = 1,
                                    )
                                }
                            }
                        }

                        // Layer 3: Animated clickable pixel bees inside their honeycomb cells.
                        for (spot in beeSpots.values) {
                            val visual = visuals[spot.name] ?: BeeVisualState.Waiting
                            val hDp = spot.widthDp * (18f / 22f)
                            Box(
                                modifier = Modifier
                                    .offset {
                                        IntOffset(
                                            ((spot.x - spot.widthDp / 2f) * density.density).roundToInt(),
                                            ((spot.y - hDp / 2f) * density.density).roundToInt(),
                                        )
                                    }
                                    .clip(RoundedCornerShape(8.dp))
                                    .clickable { onInspectMember(spot.name) }
                                    .padding(2.dp),
                                contentAlignment = Alignment.Center,
                            ) {
                                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                                    SwarmBeeSprite(name = spot.name, state = visual, width = spot.widthDp.dp)
                                    if (radius >= 68f && spot.name != "coordinator" && showBeeNames) {
                                        Text(
                                            text = spot.name,
                                            fontSize = 8.sp,
                                            color = KiteColors.Muted,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }

            details()
        }
    }
}

@Composable
private fun HiveZoomChip(label: String, onClick: () -> Unit) {
    Surface(
        onClick = onClick,
        color = KiteColors.Surface,
        shape = RoundedCornerShape(8.dp),
    ) {
        Text(
            text = label,
            color = KiteColors.Muted,
            fontSize = 11.sp,
            fontWeight = FontWeight.Medium,
            modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
        )
    }
}

@Composable
private fun HiveSelectedThreadCard(
    thread: SwarmThreadInfo,
    memberByName: Map<String, SwarmMemberInfo>,
    onInspectMember: (String) -> Unit,
    onClose: () -> Unit,
) {
    Surface(
        color = KiteColors.Surface,
        shape = RoundedCornerShape(12.dp),
        modifier = Modifier
            .fillMaxWidth()
            .border(1.dp, KiteColors.Accent.copy(alpha = 0.45f), RoundedCornerShape(12.dp)),
    ) {
        Column(Modifier.padding(10.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(thread.title, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = KiteColors.Text)
                    if (thread.goal.isNotBlank()) {
                        Text(thread.goal, fontSize = 11.sp, color = KiteColors.Muted, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    }
                }
                Text(
                    text = "${thread.doneCount}/${thread.totalCount}",
                    fontSize = 11.sp,
                    color = KiteColors.Accent,
                    fontWeight = FontWeight.SemiBold,
                )
                Spacer(Modifier.width(4.dp))
                TextButton(onClick = onClose) {
                    Text(stringResource(R.string.dismiss), fontSize = 11.sp)
                }
            }
            thread.tasks.forEach { task ->
                val owner = memberByName[task.owner]
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(8.dp))
                        .background(KiteColors.Raised)
                        .clickable(enabled = owner != null) { if (owner != null) onInspectMember(owner.name) }
                        .padding(horizontal = 8.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    if (owner != null) {
                        SwarmBeeSprite(
                            name = owner.name,
                            state = beeVisualState(owner.status, owner.killed, owner.parked),
                            width = 28.dp,
                        )
                    } else {
                        Box(
                            Modifier
                                .size(8.dp)
                                .clip(CircleShape)
                                .background(taskStateColor(task.state)),
                        )
                    }
                    Column(Modifier.weight(1f)) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(task.title, fontSize = 12.sp, fontWeight = FontWeight.Medium, color = KiteColors.Text, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                            if (task.owner.isNotBlank()) {
                                Text("@${task.owner}", fontSize = 11.sp, color = swarmBeeAccentColor(task.owner))
                            }
                        }
                        val detail = task.liveActivity?.takeIf { it.isNotBlank() } ?: task.note
                        if (detail.isNotBlank()) {
                            Text(
                                text = detail,
                                fontSize = 11.sp,
                                color = if (!task.liveActivity.isNullOrBlank()) KiteColors.Running else KiteColors.Muted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                    Box(
                        Modifier
                            .size(8.dp)
                            .clip(CircleShape)
                            .background(taskStateColor(task.state)),
                    )
                }
            }
        }
    }
}

internal fun taskStateColor(state: String): Color = when (state) {
    "done" -> KiteColors.Success
    "running" -> KiteColors.Running
    "blocked" -> KiteColors.Warning
    else -> KiteColors.Muted
}
