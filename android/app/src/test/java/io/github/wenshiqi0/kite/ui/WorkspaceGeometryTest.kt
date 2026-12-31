package io.github.wenshiqi0.kite.ui

import org.junit.Assert.*
import org.junit.Test

class WorkspaceGeometryTest {
    @Test fun split_layout_reserves_chat_space_with_trackpad_open(){
        for(width in listOf(320f,360f,411f))for(height in listOf(592f,732f,866f)){
            val layout = WorkspaceGeometry.split(width, height, 16f/9f, 60f, 0f, padRequested = true)
            assertTrue(layout.padHeight >= 144f)
            val chat=height-48-48-layout.padHeight-60-layout.videoHeight
            assertTrue("chat=$chat at $width x $height",chat>=143.9f)
            assertTrue(layout.videoHeight >= 64f)
        }
    }
    @Test fun keyboard_layout_can_fit_without_a_second_input_panel(){
        val video = WorkspaceGeometry.split(360f, 480f, 16f/9f, 60f, 0f, padRequested = false).videoHeight
        assertTrue(480-96-60-video>=144)
        assertTrue(video<=360f*9/16)
    }

    @Test fun shortLandscapeReservesChatAndComposerBeforeTheTouchpadOrPreview() {
        for (height in listOf(120f, 160f, 204f, 250f, 304f, 360f, 410f, 500f, 640f)) {
            for (footer in listOf(60f, 90f, 142f)) {
                val layout = WorkspaceGeometry.split(826f, height, 16f/9f, footer, 240f, padRequested = true)
                val bars = listOf(layout.showHeader, layout.showToolbar).count { it } * 48f
                val remaining = height - bars - layout.videoHeight - layout.padHeight
                assertTrue("height=$height footer=$footer $layout", remaining >= minOf(height, footer + 48f))
                if (height == 304f || height == 360f) {
                    assertFalse(layout.padAvailable)
                    assertEquals(0f, layout.padHeight, 0f)
                    assertTrue(layout.showToolbar)
                    if (footer <= 90f) assertTrue(layout.videoHeight >= 64f)
                }
            }
        }
    }

    @Test fun imeCanBeExchangedForATouchpadWhenTheUnobstructedHeightIsEnough() {
        val layout = WorkspaceGeometry.split(372f, 340f, 16f/9f, 90f, 0f, padRequested = false, heightWithoutIme = 754f)
        assertTrue(layout.padAvailable)
        assertEquals(0f, layout.padHeight, 0f)
    }

    @Test fun fixedRowsAndFindResultsShareTheActualLandscapeHeight() {
        for (bars in listOf(48f, 95f, 95f + 48f, 95f + 48f + 52f)) {
            val layout = WorkspaceGeometry.split(768f, 304f, 16f/9f, 66f, 0f, padRequested = true, chatBarsHeight = bars)
            val chrome = listOf(layout.showHeader, layout.showToolbar).count { it } * 48f
            val consumed = chrome + layout.padHeight + layout.videoHeight + minOf(bars, layout.maxChatBarsHeight)
            assertTrue("bars=$bars $layout", 304f - consumed >= 66f + 48f)
        }
    }
}
