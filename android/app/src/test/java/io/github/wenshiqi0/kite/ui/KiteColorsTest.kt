package io.github.wenshiqi0.kite.ui

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class KiteColorsTest {
    private fun checkContrast(foreground: Color, background: Color, minimum: Float = 4.5f) {
        val a = foreground.luminance()
        val b = background.luminance()
        val ratio = (maxOf(a, b) + .05f) / (minOf(a, b) + .05f)
        assertTrue("$foreground over $background has contrast $ratio", ratio >= minimum)
    }

    @Test fun messageAndActionPairsRemainLegible() = with(KiteColors) {
        assertNotEquals(Background, AssistantBubble)
        assertNotEquals(UserBubble, Selected)
        assertNotEquals(Action, Link)
        checkContrast(Text, AssistantBubble)
        checkContrast(OnUserBubble, UserBubble)
        checkContrast(Link, UserBubble)
        checkContrast(Link, AssistantBubble)
        checkContrast(Code, CodeSurface)
        checkContrast(OnAction, Action)
        checkContrast(OnWarning, Warning)
        checkContrast(Muted, Field)
        checkContrast(Focus, Field, 3f)
        checkContrast(Running, RunningSurface)
    }

    @Test fun statusKeepsItsMeaningOnSelectedAndOrdinaryRows() = with(KiteColors) {
        assertEquals(Running, sessionStatusColor(SessionStatus.Running))
        assertEquals(Running, sessionStatusColor(SessionStatus.Starting))
        assertEquals(Success, sessionStatusColor(SessionStatus.Completed))
        assertEquals(Warning, sessionStatusColor(SessionStatus.Question))
        assertEquals(Warning, sessionStatusColor(SessionStatus.Attention))
        assertEquals(Error, sessionStatusColor(SessionStatus.Failed))
        assertEquals(Muted, sessionStatusColor(SessionStatus.Disconnected))
        for (status in SessionStatus.entries) {
            checkContrast(sessionStatusColor(status), Selected)
            checkContrast(sessionStatusColor(status), Surface)
        }
    }
}
