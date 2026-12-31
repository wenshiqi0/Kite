package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.ui.theme.KiteColors

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

enum class Mark { Search, Sort, Menu, Monitor, Eye, Expand, Shrink, Split, Dock, Keyboard, Stop, Plus, Send, Close, Touchpad, Clipboard, Pan, More, Back, Terminal, Settings, Chat, Chevron, Check, Image, Audio, AudioMute, Video, Play, Pause, File, Pointer, Rotate, Zoom, Mouse, Wheel, Windows, Skill, Bell, Dashboard, Branch, Refresh, Lock, Handoff, Turns, Archive, Trash, Sliders, Copy, Edit, Alert, Dash }

/** The parent IconButton owns the 48 dp touch target and disabled semantics. */
@Composable
internal fun PrimaryActionIcon(mark: Mark, enabled: Boolean, diameter: Dp) {
    Box(
        Modifier.size(diameter).background(if (enabled) KiteColors.Action else Color.Transparent, CircleShape),
        contentAlignment = Alignment.Center,
    ) {
        ProductIcon(mark, if (enabled) KiteColors.OnAction else KiteColors.Muted)
    }
}

@Composable
fun ProductIcon(mark: Mark, color: Color = KiteColors.Muted, modifier: Modifier = Modifier) {
    Canvas(modifier.size(22.dp)) {
        val unit = size.width / 24f
        val stroke = Stroke(1.7f * unit, cap = StrokeCap.Round)
        fun line(x: Float, y: Float, xx: Float, yy: Float) = drawLine(color, Offset(x * unit, y * unit), Offset(xx * unit, yy * unit), stroke.width, StrokeCap.Round)
        fun box(x: Float, y: Float, w: Float, h: Float, r: Float = 2f) = drawRoundRect(color, Offset(x * unit, y * unit), Size(w * unit, h * unit), CornerRadius(r * unit), style = stroke)
        when (mark) {
            Mark.Search -> {drawCircle(color, 6.5f*unit, Offset(10*unit,10*unit), style=stroke);line(15f,15f,21f,21f)}
            Mark.Sort -> {line(4f,6f,20f,6f);line(4f,12f,15f,12f);line(4f,18f,10f,18f)}
            Mark.Windows -> {
                drawRoundRect(color, Offset(3*unit,4*unit),Size(13*unit,12*unit),CornerRadius(2*unit),style=stroke)
                drawRoundRect(color, Offset(8*unit,9*unit),Size(13*unit,12*unit),CornerRadius(2*unit),style=stroke)
            }
            Mark.Mouse -> {box(6f,2f,12f,20f,6f);line(6f,10f,18f,10f);line(12f,2f,12f,10f)}
            Mark.Wheel -> {box(7f,3f,10f,18f,4f);line(10f,8f,14f,8f);line(10f,12f,14f,12f);line(10f,16f,14f,16f)}
            Mark.Menu -> { line(4f, 6f, 20f, 6f); line(4f, 12f, 20f, 12f); line(4f, 18f, 20f, 18f) }
            Mark.Monitor -> { box(3f, 4f, 18f, 13f); line(12f, 17f, 12f, 21f); line(8f, 21f, 16f, 21f) }
            Mark.Terminal -> { box(3f, 4f, 18f, 16f); line(7f, 8f, 10f, 11f); line(10f, 11f, 7f, 14f); line(12f, 15f, 17f, 15f) }
            Mark.Eye -> {
                val p = Path().apply { moveTo(2f * unit, 12f * unit); cubicTo(7f * unit, 4f * unit, 17f * unit, 4f * unit, 22f * unit, 12f * unit); cubicTo(17f * unit, 20f * unit, 7f * unit, 20f * unit, 2f * unit, 12f * unit) }
                drawPath(p, color, style = stroke); drawCircle(color, 2.4f * unit, Offset(12f * unit, 12f * unit), style = stroke)
            }
            Mark.Expand, Mark.Shrink -> {
                val a = if (mark == Mark.Expand) 4f else 9f; val b = if (mark == Mark.Expand) 9f else 4f
                line(a, a, b, a); line(a, a, a, b); line(24-a, a, 24-b, a); line(24-a, a, 24-a, b)
                line(a, 24-a, b, 24-a); line(a, 24-a, a, 24-b); line(24-a, 24-a, 24-b, 24-a); line(24-a, 24-a, 24-a, 24-b)
            }
            Mark.Split -> { box(3f, 3f, 18f, 18f); line(3f, 11f, 21f, 11f) }
            Mark.Dock -> { box(3f, 4f, 18f, 16f); box(12f, 12f, 8f, 7f, 1f) }
            Mark.Keyboard -> { box(2f, 5f, 20f, 14f); for (y in listOf(9f, 12f)) for (x in listOf(6f, 10f, 14f, 18f)) drawCircle(color, .65f * unit, Offset(x * unit, y * unit)); line(7f, 16f, 17f, 16f) }
            Mark.Stop -> drawRoundRect(color, Offset(5f * unit, 5f * unit), Size(14f * unit, 14f * unit), CornerRadius(2f * unit))
            Mark.Plus -> { line(12f, 4f, 12f, 20f); line(4f, 12f, 20f, 12f) }
            Mark.Skill -> { line(12f, 3f, 14.5f, 9.5f); line(14.5f, 9.5f, 21f, 12f); line(21f, 12f, 14.5f, 14.5f); line(14.5f, 14.5f, 12f, 21f); line(12f, 21f, 9.5f, 14.5f); line(9.5f, 14.5f, 3f, 12f); line(3f, 12f, 9.5f, 9.5f); line(9.5f, 9.5f, 12f, 3f) }
            Mark.Close -> { line(6f, 6f, 18f, 18f); line(18f, 6f, 6f, 18f) }
            Mark.Send -> { line(4f, 5f, 21f, 12f); line(21f, 12f, 4f, 19f); line(4f, 19f, 7f, 12f); line(7f, 12f, 4f, 5f); line(7f, 12f, 15f, 12f) }
            Mark.Touchpad -> { box(3f, 4f, 18f, 16f); line(3f, 15f, 21f, 15f); line(12f, 15f, 12f, 20f); line(10f, 8f, 14f, 8f) }
            Mark.Clipboard -> { box(6f, 5f, 13f, 17f); box(9f, 2f, 7f, 5f, 1f) }
            Mark.Pan -> { line(12f, 2f, 12f, 22f); line(2f, 12f, 22f, 12f); line(12f, 2f, 9f, 5f); line(12f, 2f, 15f, 5f); line(2f, 12f, 5f, 9f); line(22f, 12f, 19f, 9f); line(12f, 22f, 9f, 19f) }
            Mark.More -> for (y in listOf(5f, 12f, 19f)) drawCircle(color, 1.6f * unit, Offset(12f * unit, y * unit))
            Mark.Back -> { line(15f, 4f, 7f, 12f); line(7f, 12f, 15f, 20f) }
            Mark.Settings -> { drawCircle(color, 7f * unit, center, style = stroke); drawCircle(color, 2.3f * unit, center, style = stroke); line(12f, 1f, 12f, 4f); line(12f, 20f, 12f, 23f); line(1f, 12f, 4f, 12f); line(20f, 12f, 23f, 12f) }
            Mark.Chevron -> { line(7f, 10f, 12f, 15f); line(12f, 15f, 17f, 10f) }
            Mark.Check -> { line(5f, 12f, 10f, 17f); line(10f, 17f, 20f, 6f) }
            Mark.File -> { box(5f, 2f, 14f, 20f); line(9f, 10f, 15f, 10f); line(9f, 14f, 15f, 14f); line(9f, 18f, 13f, 18f) }
            Mark.Image -> { box(3f, 3f, 18f, 18f); drawCircle(color, 2f * unit, Offset(8f * unit, 8f * unit), style = stroke); line(3f, 17f, 9f, 12f); line(9f, 12f, 13f, 16f); line(13f, 16f, 17f, 11f); line(17f, 11f, 21f, 16f) }
            Mark.Audio -> { for ((x, h) in listOf(4f to 4f, 8f to 10f, 12f to 16f, 16f to 8f, 20f to 4f)) line(x, 12f-h/2, x, 12f+h/2) }
            Mark.AudioMute -> {
                for ((x, h) in listOf(4f to 4f, 8f to 10f, 12f to 16f, 16f to 8f, 20f to 4f)) line(x, 12f-h/2, x, 12f+h/2)
                line(4f, 4f, 20f, 20f)
            }
            Mark.Video -> { box(3f, 5f, 18f, 14f); val p = Path().apply { moveTo(10f*unit, 9f*unit); lineTo(16f*unit, 12f*unit); lineTo(10f*unit, 15f*unit); close() }; drawPath(p, color) }
            Mark.Play -> { val p = Path().apply { moveTo(8f*unit, 4f*unit); lineTo(20f*unit, 12f*unit); lineTo(8f*unit, 20f*unit); close() }; drawPath(p, color) }
            Mark.Pause -> { line(8f, 5f, 8f, 19f); line(16f, 5f, 16f, 19f) }
            Mark.Pointer -> { val p = Path().apply { moveTo(5f*unit, 3f*unit); lineTo(19f*unit, 12f*unit); lineTo(12f*unit, 13f*unit); lineTo(10f*unit, 20f*unit); close() }; drawPath(p, color, style = stroke) }
            Mark.Rotate -> { box(7f, 6f, 10f, 14f, 2f); line(3f, 8f, 3f, 3f); line(3f, 3f, 8f, 3f); line(21f, 16f, 21f, 21f); line(21f, 21f, 16f, 21f) }
            Mark.Zoom -> { drawCircle(color, 6.5f*unit, Offset(10f*unit, 10f*unit), style = stroke); line(15f,15f,21f,21f); line(7f,10f,13f,10f); line(10f,7f,10f,13f) }
            Mark.Chat -> { box(3f, 4f, 18f, 13f, 3f); line(7f, 17f, 6f, 21f); line(6f, 21f, 12f, 17f); line(7f, 9f, 17f, 9f); line(7f, 13f, 14f, 13f) }
            Mark.Bell -> {
                val p = Path().apply {
                    moveTo(6f * unit, 16f * unit)
                    lineTo(6f * unit, 10f * unit)
                    cubicTo(6f * unit, 6.2f * unit, 8.7f * unit, 4f * unit, 12f * unit, 4f * unit)
                    cubicTo(15.3f * unit, 4f * unit, 18f * unit, 6.2f * unit, 18f * unit, 10f * unit)
                    lineTo(18f * unit, 16f * unit)
                    lineTo(20f * unit, 18f * unit)
                    lineTo(4f * unit, 18f * unit)
                    close()
                }
                drawPath(p, color, style = stroke)
                line(10f, 20.5f, 14f, 20.5f)
            }
            Mark.Dashboard -> {
                box(3f, 3f, 7.5f, 7.5f, 1.5f)
                box(13.5f, 3f, 7.5f, 7.5f, 1.5f)
                box(3f, 13.5f, 7.5f, 7.5f, 1.5f)
                box(13.5f, 13.5f, 7.5f, 7.5f, 1.5f)
            }
            Mark.Branch -> {
                drawCircle(color, 2.2f * unit, Offset(7f * unit, 6f * unit), style = stroke)
                drawCircle(color, 2.2f * unit, Offset(7f * unit, 18f * unit), style = stroke)
                drawCircle(color, 2.2f * unit, Offset(17f * unit, 9f * unit), style = stroke)
                line(7f, 8.2f, 7f, 15.8f)
                val p = Path().apply {
                    moveTo(7f * unit, 15.8f * unit)
                    cubicTo(7f * unit, 12f * unit, 17f * unit, 13f * unit, 17f * unit, 11.2f * unit)
                }
                drawPath(p, color, style = stroke)
            }
            Mark.Refresh -> {
                val p = Path().apply {
                    moveTo(19f * unit, 12f * unit)
                    cubicTo(19f * unit, 15.9f * unit, 15.9f * unit, 19f * unit, 12f * unit, 19f * unit)
                    cubicTo(8.1f * unit, 19f * unit, 5f * unit, 15.9f * unit, 5f * unit, 12f * unit)
                    cubicTo(5f * unit, 8.1f * unit, 8.1f * unit, 5f * unit, 12f * unit, 5f * unit)
                    cubicTo(14.6f * unit, 5f * unit, 16.9f * unit, 6.4f * unit, 18.1f * unit, 8.5f * unit)
                }
                drawPath(p, color, style = stroke)
                line(18.5f, 4.5f, 18.5f, 9f)
                line(14f, 9f, 18.5f, 9f)
            }
            Mark.Lock -> {
                box(5f, 11f, 14f, 10f, 2f)
                val p = Path().apply {
                    moveTo(8f * unit, 11f * unit)
                    lineTo(8f * unit, 8f * unit)
                    cubicTo(8f * unit, 5.8f * unit, 9.8f * unit, 4f * unit, 12f * unit, 4f * unit)
                    cubicTo(14.2f * unit, 4f * unit, 16f * unit, 5.8f * unit, 16f * unit, 8f * unit)
                    lineTo(16f * unit, 11f * unit)
                }
                drawPath(p, color, style = stroke)
            }
            Mark.Handoff -> {
                line(4f, 8f, 19f, 8f)
                line(15f, 4f, 19f, 8f)
                line(15f, 12f, 19f, 8f)
                line(20f, 16f, 5f, 16f)
                line(9f, 12f, 5f, 16f)
                line(9f, 20f, 5f, 16f)
            }
            Mark.Turns -> {
                val p = Path().apply {
                    moveTo(5f * unit, 4f * unit)
                    lineTo(13f * unit, 4f * unit)
                    lineTo(13f * unit, 19f * unit)
                    lineTo(9f * unit, 15.5f * unit)
                    lineTo(5f * unit, 19f * unit)
                    close()
                }
                drawPath(p, color, style = stroke)
                line(16.5f, 7f, 20.5f, 7f)
                line(16.5f, 12f, 20.5f, 12f)
                line(16.5f, 17f, 20.5f, 17f)
            }
            Mark.Archive -> {
                box(3f, 4f, 18f, 4.5f, 1.5f)
                box(4.5f, 8.5f, 15f, 11.5f, 1.5f)
                line(9.5f, 13f, 14.5f, 13f)
            }
            Mark.Trash -> {
                line(4f, 6.5f, 20f, 6.5f)
                line(9f, 6.5f, 9f, 4f)
                line(9f, 4f, 15f, 4f)
                line(15f, 4f, 15f, 6.5f)
                box(6f, 6.5f, 12f, 13.5f, 1.5f)
                line(10f, 10f, 10f, 16.5f)
                line(14f, 10f, 14f, 16.5f)
            }
            Mark.Sliders -> {
                line(4f, 7f, 20f, 7f)
                drawCircle(color, 2.2f * unit, Offset(9f * unit, 7f * unit), style = stroke)
                line(4f, 17f, 20f, 17f)
                drawCircle(color, 2.2f * unit, Offset(15f * unit, 17f * unit), style = stroke)
            }
            Mark.Copy -> {
                box(8f, 8f, 12f, 13f, 2f)
                line(5f, 15f, 5f, 5f)
                line(5f, 5f, 15f, 5f)
            }
            Mark.Edit -> {
                val p = Path().apply {
                    moveTo(4f * unit, 20f * unit)
                    lineTo(8.5f * unit, 19f * unit)
                    lineTo(19.5f * unit, 8f * unit)
                    lineTo(16f * unit, 4.5f * unit)
                    lineTo(5f * unit, 15.5f * unit)
                    close()
                }
                drawPath(p, color, style = stroke)
                line(13.5f, 7f, 17f, 10.5f)
            }
            Mark.Alert -> {
                drawCircle(color, 9f * unit, center, style = stroke)
                line(12f, 7.5f, 12f, 13f)
                drawCircle(color, 1f * unit, Offset(12f * unit, 16.5f * unit))
            }
            Mark.Dash -> {
                line(6f, 12f, 18f, 12f)
            }
        }
    }
}
