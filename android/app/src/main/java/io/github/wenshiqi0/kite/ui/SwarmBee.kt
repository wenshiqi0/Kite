package io.github.wenshiqi0.kite.ui

import android.graphics.Bitmap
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
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sqrt

internal enum class BeeVisualState {
    Working,
    Waiting,
    Parked,
    Retired,
}

private const val BEE_W = 22
private const val BEE_H = 18

private val WORKER_HUES = floatArrayOf(
    12f, 150f, 262f, 330f, 196f, 228f, 96f, 28f, 290f, 175f, 350f, 60f,
)

internal fun swarmBeeHash(name: String): Int {
    var acc = 7u
    for (ch in name) {
        acc = acc * 31u + ch.code.toUInt()
    }
    return (acc % WORKER_HUES.size.toUInt()).toInt()
}

internal fun swarmBeeHue(name: String): Float =
    if (name == "coordinator") 46f else WORKER_HUES[swarmBeeHash(name)]

private fun shiftHue(h: Float, target: Float, amt: Float): Float {
    val d = ((target - h + 540f) % 360f) - 180f
    return h + d * amt
}

internal fun hslToColor(hDeg: Float, sPct: Float, lPct: Float, alpha: Float = 1f): Color {
    val h = ((hDeg % 360f) + 360f) % 360f
    val s = sPct / 100f
    val l = lPct / 100f
    val a = s * min(l, 1f - l)
    fun f(n: Float): Float {
        val k = (n + h / 30f) % 12f
        return (l - a * max(-1f, min(k - 3f, min(9f - k, 1f)))).coerceIn(0f, 1f)
    }
    return Color(red = f(0f), green = f(8f), blue = f(4f), alpha = alpha)
}

internal fun swarmBeeAccentColor(name: String): Color = hslToColor(swarmBeeHue(name), 78f, 64f)

private data class BeeRamp(
    val spec: Int,
    val hi: Int,
    val mid: Int,
    val sh: Int,
    val ol: Int,
    val skh: Int,
    val sk: Int,
    val skd: Int,
)

private fun beeRamp(name: String): BeeRamp {
    val h = swarmBeeHue(name)
    return BeeRamp(
        spec = hslToColor(shiftHue(h, 55f, 0.28f), 96f, 90f).toArgb(),
        hi = hslToColor(shiftHue(h, 55f, 0.18f), 90f, 74f).toArgb(),
        mid = hslToColor(h, 78f, 60f).toArgb(),
        sh = hslToColor(shiftHue(h, 265f, 0.22f), 58f, 44f).toArgb(),
        ol = hslToColor(shiftHue(h, 265f, 0.35f), 42f, 19f).toArgb(),
        skh = hslToColor(shiftHue(h, 265f, 0.15f), 20f, 30f).toArgb(),
        sk = hslToColor(shiftHue(h, 265f, 0.30f), 24f, 18f).toArgb(),
        skd = hslToColor(shiftHue(h, 265f, 0.45f), 32f, 10f).toArgb(),
    )
}

private val spriteCache = ConcurrentHashMap<String, ImageBitmap>()

/**
 * Generates the exact 22x18 pixel-art bee sprite matching Antigravity's native Swarm UI
 * (`drawBee` in swarm_board/hive.js), cached by (member, state, frame).
 */
internal fun swarmBeeBitmap(name: String, state: BeeVisualState, frame: Int): ImageBitmap {
    val effectiveFrame = if (state == BeeVisualState.Working) (frame and 1) else 0
    val key = "$name\u0000${state.ordinal}\u0000$effectiveFrame"
    spriteCache[key]?.let { return it }
    if (spriteCache.size > 512) spriteCache.clear()

    val bmp = Bitmap.createBitmap(BEE_W, BEE_H, Bitmap.Config.ARGB_8888)
    val pixels = IntArray(BEE_W * BEE_H)
    fun put(x: Int, y: Int, argb: Int) {
        if (x in 0 until BEE_W && y in 0 until BEE_H) {
            pixels[y * BEE_W + x] = argb
        }
    }

    val r = beeRamp(name)
    val queen = name == "coordinator"
    val landed = state != BeeVisualState.Working
    val asleep = state == BeeVisualState.Parked

    val cx = 11f
    val cy = 10.5f
    val rx = 7.3f
    val ry = 4.8f
    fun inside(x: Int, y: Int): Boolean {
        val nx = (x + 0.5f - cx) / rx
        val ny = (y + 0.5f - cy) / ry
        return nx * nx + ny * ny <= 1f
    }

    val lx0 = -0.42f
    val ly0 = -0.62f
    val lz0 = 0.66f
    val lNorm = sqrt(lx0 * lx0 + ly0 * ly0 + lz0 * lz0)
    val lx = lx0 / lNorm
    val ly = ly0 / lNorm
    val lz = lz0 / lNorm

    val n4 = arrayOf(1 to 0, -1 to 0, 0 to 1, 0 to -1)

    fun rows(vararg spec: Triple<Int, Int, Int>): List<Pair<Int, Int>> = buildList {
        for ((y, x0, x1) in spec) {
            for (x in x0..x1) add(x to y)
        }
    }

    val wingEdge = Color(140 / 255f, 160 / 255f, 192 / 255f, 0.90f).toArgb()
    val wingFill = Color(1f, 1f, 1f, 0.72f).toArgb()
    val white = 0xFFFFFFFF.toInt()

    fun drawWing(pts: List<Pair<Int, Int>>, glint: Boolean) {
        val set = pts.toHashSet()
        for ((x, y) in pts) {
            val isEdge = n4.any { (dx, dy) -> (x + dx to y + dy) !in set }
            put(x, y, if (isEdge) wingEdge else wingFill)
        }
        if (glint) {
            val topLeft = pts
                .filter { (x, y) -> n4.none { (dx, dy) -> (x + dx to y + dy) !in set } }
                .minWithOrNull(compareBy<Pair<Int, Int>> { it.second }.thenBy { it.first })
            if (topLeft != null) put(topLeft.first, topLeft.second, white)
        }
    }

    val backWing: List<Pair<Int, Int>>?
    val frontWing: List<Pair<Int, Int>>
    if (landed) {
        backWing = null
        frontWing = rows(Triple(5, 14, 17), Triple(6, 13, 18))
    } else if (effectiveFrame == 0) {
        backWing = rows(
            Triple(1, 16, 17),
            Triple(2, 16, 18),
            Triple(3, 15, 18),
            Triple(4, 15, 17),
            Triple(5, 15, 16),
        )
        frontWing = rows(
            Triple(0, 13, 14),
            Triple(1, 12, 15),
            Triple(2, 11, 15),
            Triple(3, 11, 14),
            Triple(4, 11, 13),
            Triple(5, 11, 12),
        )
    } else {
        backWing = rows(Triple(3, 16, 18), Triple(4, 15, 19), Triple(5, 16, 18))
        frontWing = rows(
            Triple(3, 13, 16),
            Triple(4, 12, 17),
            Triple(5, 12, 17),
            Triple(6, 13, 15),
        )
    }

    if (backWing != null) drawWing(backWing, false)

    fun stripe(x: Int, y: Int): Boolean {
        val ny = (y + 0.5f - cy) / ry
        val u = x + 0.5f + 1.15f * ny * ny
        return (u > 10.6f && u < 12.5f) || (u > 14.3f && u < 16.1f) || (u > 17.9f)
    }

    for (y in 0 until BEE_H) {
        for (x in 0 until BEE_W) {
            if (!inside(x, y)) continue
            val nx = (x + 0.5f - cx) / rx
            val ny = (y + 0.5f - cy) / ry
            val rr = min(1f, nx * nx + ny * ny)
            val nz = sqrt(1f - rr)
            val intensity = nx * lx + ny * ly + nz * lz
            val col = if (stripe(x, y)) {
                when {
                    intensity > 0.80f -> r.skh
                    intensity > 0.30f -> r.sk
                    else -> r.skd
                }
            } else {
                when {
                    intensity > 0.965f -> r.spec
                    intensity > 0.78f -> r.hi
                    intensity > 0.26f -> r.mid
                    else -> r.sh
                }
            }
            put(x, y, col)
        }
    }

    for (y in 0 until BEE_H) {
        for (x in 0 until BEE_W) {
            if (inside(x, y)) continue
            val neighbors = n4.filter { (dx, dy) -> inside(x + dx, y + dy) }
            if (neighbors.isEmpty()) continue
            val nx = (x + 0.5f - cx) / rx
            val ny = (y + 0.5f - cy) / ry
            val nLen = hypot(nx.toDouble(), ny.toDouble()).toFloat().coerceAtLeast(1e-4f)
            val dot = (nx / nLen) * lx + (ny / nLen) * ly
            val nextToStripe = neighbors.any { (dx, dy) -> stripe(x + dx, y + dy) }
            put(x, y, if (dot > 0.5f && !nextToStripe) r.sh else r.ol)
        }
    }

    // Stinger
    put(19, 10, r.ol)
    put(20, 10, r.ol)

    // Face & blush
    if (asleep) {
        put(6, 10, r.ol)
        put(7, 10, r.ol)
    } else {
        put(6, 9, white)
        put(7, 9, r.skd)
        put(6, 10, r.skd)
        put(7, 10, r.skd)
    }
    put(5, 11, Color(1f, 128 / 255f, 150 / 255f, 0.55f).toArgb())
    put(4, 11, Color(1f, 128 / 255f, 150 / 255f, 0.35f).toArgb())

    // Queen crown vs worker antennae
    if (queen) {
        val g1 = 0xFFF7CE5B.toInt()
        val g2 = 0xFFFFE9A6.toInt()
        val g3 = 0xFFC98A2B.toInt()
        val ruby = 0xFFE4566A.toInt()
        for (x in 5..9) put(x, 5, g1)
        put(5, 4, g2)
        put(7, 4, g2)
        put(9, 4, g2)
        put(7, 3, g2)
        put(5, 5, g3)
        put(9, 5, g3)
        put(7, 5, ruby)
    } else {
        put(7, 5, r.ol); put(6, 4, r.ol); put(5, 3, r.ol); put(4, 3, r.sk)
        put(9, 5, r.ol); put(9, 4, r.ol); put(9, 3, r.ol); put(8, 2, r.sk)
    }

    drawWing(frontWing, true)

    // Sleeping Z
    if (asleep) {
        val zCol = 0xFF8C90A6.toInt()
        val zPts = arrayOf(
            0 to 0, 1 to 0, 2 to 0, 3 to 0,
            2 to 1, 1 to 2,
            0 to 3, 1 to 3, 2 to 3, 3 to 3,
        )
        for ((x, y) in zPts) put(x, y, zCol)
    }

    bmp.setPixels(pixels, 0, BEE_W, 0, 0, BEE_W, BEE_H)
    val image = bmp.asImageBitmap()
    spriteCache[key] = image
    return image
}

internal fun beeVisualState(status: String, killed: Boolean, parked: Boolean): BeeVisualState = when {
    killed -> BeeVisualState.Retired
    status == "working" -> BeeVisualState.Working
    parked && status == "waiting" -> BeeVisualState.Parked
    else -> BeeVisualState.Waiting
}

/**
 * Animated crisp pixel-art bee sprite. Flaps wings and gently hovers when Working.
 */
@Composable
internal fun SwarmBeeSprite(
    name: String,
    state: BeeVisualState,
    width: Dp = 36.dp,
    modifier: Modifier = Modifier,
) {
    val height = width * (BEE_H.toFloat() / BEE_W.toFloat())
    val working = state == BeeVisualState.Working
    val phase = if (working) {
        val transition = rememberInfiniteTransition(label = "bee-flap-$name")
        val value by transition.animateFloat(
            initialValue = 0f,
            targetValue = 1f,
            animationSpec = infiniteRepeatable(
                animation = tween(durationMillis = 320, easing = LinearEasing),
                repeatMode = RepeatMode.Restart,
            ),
            label = "bee-frame-$name",
        )
        value
    } else {
        0f
    }
    val frame = if (working && phase >= 0.5f) 1 else 0
    val bobDp = if (working) ((0.5f - abs(phase - 0.5f)) * 2f - 0.5f) * 2.2f else 0f
    val bitmap = remember(name, state, frame) { swarmBeeBitmap(name, state, frame) }
    val alpha = if (state == BeeVisualState.Retired) 0.42f else 1f

    Canvas(
        modifier = modifier
            .size(width, height)
            .offset(y = bobDp.dp)
            .alpha(alpha),
    ) {
        drawImage(
            image = bitmap,
            dstOffset = IntOffset.Zero,
            dstSize = IntSize(size.width.roundToInt().coerceAtLeast(1), size.height.roundToInt().coerceAtLeast(1)),
            filterQuality = FilterQuality.None,
        )
    }
}

internal fun orchestrationBadgeText(activeCount: Int, hasAlert: Boolean): String? {
    val count = when {
        activeCount > 99 -> "99+"
        activeCount > 0 -> activeCount.toString()
        else -> ""
    }
    return (count + if (hasAlert) "!" else "").ifEmpty { null }
}

internal data class OrchestrationEntryStyle(val container: Color, val border: Color)

internal fun orchestrationEntryStyle(active: Boolean, open: Boolean, hasAlert: Boolean): OrchestrationEntryStyle =
    OrchestrationEntryStyle(
        container = when {
            open -> KiteColors.AccentSurface
            hasAlert -> KiteColors.WarningSurface
            active -> KiteColors.Raised
            else -> Color.Transparent
        },
        border = when {
            open -> KiteColors.Accent.copy(alpha = 0.7f)
            hasAlert -> KiteColors.Warning.copy(alpha = 0.7f)
            active -> KiteColors.Line
            else -> Color.Transparent
        },
    )

/**
 * Keep the touch target and the title width stable as the number of workers changes.
 */
@Composable
internal fun OrchestrationEntryButton(
    active: Boolean,
    open: Boolean,
    activeCount: Int,
    hasAlert: Boolean,
    contentDesc: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    icon: @Composable () -> Unit,
) {
    val style = orchestrationEntryStyle(active = active, open = open, hasAlert = hasAlert)
    val badge = orchestrationBadgeText(activeCount, hasAlert)
    val description = listOfNotNull(
        if (activeCount > 0) stringResource(R.string.associated_tasks_active, activeCount) else null,
        if (hasAlert) stringResource(R.string.swarm_alerts_title) else null,
    ).joinToString(" · ")
    Box(
        modifier = modifier
            .size(48.dp)
            .clip(RoundedCornerShape(8.dp))
            .clickable(role = Role.Button, onClick = onClick)
            // Expose one button with a live count, not separate nodes for its label and badge.
            .clearAndSetSemantics {
                contentDescription = contentDesc
                if (description.isNotEmpty()) stateDescription = description
            },
        contentAlignment = Alignment.Center,
    ) {
        Box(
            Modifier.size(36.dp)
                .background(style.container, RoundedCornerShape(12.dp))
                .border(1.dp, style.border, RoundedCornerShape(12.dp)),
            contentAlignment = Alignment.Center,
        ) {
            icon()
        }
        if (badge != null) {
            Box(
                Modifier.align(Alignment.TopEnd).padding(top = 2.dp, end = 1.dp)
                    .widthIn(min = 16.dp)
                    .background(if (hasAlert) KiteColors.Warning else KiteColors.Running, RoundedCornerShape(8.dp))
                    .padding(horizontal = 4.dp, vertical = 1.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = badge,
                    color = if (hasAlert) KiteColors.OnWarning else KiteColors.OnAccent,
                    fontSize = 9.sp,
                    lineHeight = 12.sp,
                    maxLines = 1,
                    fontWeight = FontWeight.Bold,
                )
            }
        }
    }
}
