package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.ConnectionStatus
import io.github.wenshiqi0.kite.core.DesktopStatus
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DesktopRecoveryPresentationTest {
    @Test
    fun surfaceStaysMountedAcrossTransientReconnectWhileTakeoverStaysDisabled() {
        assertTrue(desktopSurfaceVisible(showDesktop = true, connection = ConnectionStatus.CONNECTED))
        assertTrue(desktopSurfaceVisible(showDesktop = true, connection = ConnectionStatus.RECONNECTING))
        assertFalse(desktopSurfaceVisible(showDesktop = true, connection = ConnectionStatus.DISCONNECTED))
        assertFalse(desktopSurfaceVisible(showDesktop = true, connection = ConnectionStatus.FAILED))
        assertFalse(desktopSurfaceVisible(showDesktop = false, connection = ConnectionStatus.CONNECTED))

        assertTrue(desktopTakeoverActive(ConnectionStatus.CONNECTED, snapshotTakeover = true, hideChrome = false, settingsVisible = false))
        assertFalse(desktopTakeoverActive(ConnectionStatus.RECONNECTING, snapshotTakeover = true, hideChrome = false, settingsVisible = false))
        assertFalse(desktopTakeoverActive(ConnectionStatus.CONNECTED, snapshotTakeover = false, hideChrome = false, settingsVisible = false))
    }

    @Test
    fun reconnectingOverlayReplacesStaleFailureUntilCoreAutoResumesWatchStream() {
        assertEquals(
            DesktopRecoveryOverlay.RECONNECTING,
            desktopRecoveryOverlay(ConnectionStatus.RECONNECTING, DesktopStatus.FAILED, docked = false),
        )
        assertEquals(
            DesktopRecoveryOverlay.CONNECTING,
            desktopRecoveryOverlay(ConnectionStatus.CONNECTED, DesktopStatus.STARTING, docked = false),
        )
        assertEquals(
            DesktopRecoveryOverlay.NONE,
            desktopRecoveryOverlay(ConnectionStatus.CONNECTED, DesktopStatus.STREAMING, docked = false),
        )
        assertEquals(
            DesktopRecoveryOverlay.NONE,
            desktopRecoveryOverlay(ConnectionStatus.RECONNECTING, DesktopStatus.FAILED, docked = true),
        )
        assertEquals(
            DesktopRecoveryOverlay.FAILED,
            desktopRecoveryOverlay(ConnectionStatus.CONNECTED, DesktopStatus.FAILED, docked = false),
        )
    }

    @Test
    fun fallbackRetryOnlyRunsIfCoreDidNotAutoResumeAndNeverArmsTakeoverOutsideFullscreenConnected() {
        // Core already auto-resumed into STARTING or STREAMING -> no duplicate startDesktop call.
        assertFalse(
            shouldFallbackRetryDesktopOnReconnect(
                previousConnection = ConnectionStatus.RECONNECTING,
                currentConnection = ConnectionStatus.CONNECTED,
                videoSuspended = true,
                foreground = true,
                target = 42L,
                showDesktop = true,
                desktopStatus = DesktopStatus.STARTING,
            ),
        )
        assertFalse(
            shouldFallbackRetryDesktopOnReconnect(
                previousConnection = ConnectionStatus.RECONNECTING,
                currentConnection = ConnectionStatus.CONNECTED,
                videoSuspended = true,
                foreground = true,
                target = 42L,
                showDesktop = true,
                desktopStatus = DesktopStatus.STREAMING,
            ),
        )
        // If Core remained IDLE/FAILED after reconnect while surface is alive, trigger watch-only fallback.
        assertTrue(
            shouldFallbackRetryDesktopOnReconnect(
                previousConnection = ConnectionStatus.RECONNECTING,
                currentConnection = ConnectionStatus.CONNECTED,
                videoSuspended = true,
                foreground = true,
                target = 42L,
                showDesktop = true,
                desktopStatus = DesktopStatus.IDLE,
            ),
        )

        assertTrue(
            shouldArmPendingTakeover(
                pendingTakeoverOnStream = true,
                connection = ConnectionStatus.CONNECTED,
                desktopStatus = DesktopStatus.STREAMING,
                layout = DesktopLayout.Fullscreen,
                foreground = true,
            ),
        )
        assertFalse(
            shouldArmPendingTakeover(
                pendingTakeoverOnStream = false,
                connection = ConnectionStatus.CONNECTED,
                desktopStatus = DesktopStatus.STREAMING,
                layout = DesktopLayout.Fullscreen,
                foreground = true,
            ),
        )
        assertFalse(
            shouldArmPendingTakeover(
                pendingTakeoverOnStream = true,
                connection = ConnectionStatus.RECONNECTING,
                desktopStatus = DesktopStatus.STREAMING,
                layout = DesktopLayout.Fullscreen,
                foreground = true,
            ),
        )
    }
}
