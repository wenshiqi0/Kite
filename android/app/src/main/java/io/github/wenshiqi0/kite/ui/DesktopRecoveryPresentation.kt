package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.ConnectionStatus
import io.github.wenshiqi0.kite.core.DesktopStatus

/** Presentation rules for keeping the desktop surface alive across SSH reconnect in watch-only mode. */
internal enum class DesktopRecoveryOverlay {
    NONE,
    RECONNECTING,
    CONNECTING,
    STOPPING,
    FAILED,
    DISCONNECTED,
}

/** Keep VideoSurface mounted through transient RECONNECTING so Core's retained MediaSink can auto-resume. */
internal fun desktopSurfaceVisible(showDesktop: Boolean, connection: ConnectionStatus?): Boolean =
    showDesktop && (connection == ConnectionStatus.CONNECTED || connection == ConnectionStatus.RECONNECTING)

/** Takeover input is strictly disabled whenever SSH is not CONNECTED (including RECONNECTING). */
internal fun desktopTakeoverActive(
    connection: ConnectionStatus?,
    snapshotTakeover: Boolean,
    hideChrome: Boolean,
    settingsVisible: Boolean,
): Boolean = connection == ConnectionStatus.CONNECTED && snapshotTakeover && !hideChrome && !settingsVisible

internal fun desktopRecoveryOverlay(
    connection: ConnectionStatus,
    desktopStatus: DesktopStatus,
    docked: Boolean,
): DesktopRecoveryOverlay {
    if (docked) return DesktopRecoveryOverlay.NONE
    if (connection == ConnectionStatus.RECONNECTING) return DesktopRecoveryOverlay.RECONNECTING
    return when (desktopStatus) {
        DesktopStatus.STREAMING, DesktopStatus.PAIRING -> DesktopRecoveryOverlay.NONE
        DesktopStatus.STARTING -> DesktopRecoveryOverlay.CONNECTING
        DesktopStatus.STOPPING -> DesktopRecoveryOverlay.STOPPING
        DesktopStatus.FAILED -> DesktopRecoveryOverlay.FAILED
        DesktopStatus.IDLE -> DesktopRecoveryOverlay.DISCONNECTED
    }
}

/**
 * After RECONNECTING -> CONNECTED, Rust Core auto-resumes the desktop stream in watch-only mode.
 * Only trigger a fallback startDesktop call if Core left the stream IDLE or FAILED.
 */
internal fun shouldFallbackRetryDesktopOnReconnect(
    previousConnection: ConnectionStatus?,
    currentConnection: ConnectionStatus,
    videoSuspended: Boolean,
    foreground: Boolean,
    target: Long,
    showDesktop: Boolean,
    desktopStatus: DesktopStatus,
): Boolean =
    previousConnection == ConnectionStatus.RECONNECTING &&
        currentConnection == ConnectionStatus.CONNECTED &&
        videoSuspended &&
        foreground &&
        target != 0L &&
        showDesktop &&
        (desktopStatus == DesktopStatus.IDLE || desktopStatus == DesktopStatus.FAILED)

/** Reconnect, disconnect, backgrounding, or closing desktop MUST clear any pending takeover request. */
internal fun shouldArmPendingTakeover(
    pendingTakeoverOnStream: Boolean,
    connection: ConnectionStatus,
    desktopStatus: DesktopStatus,
    layout: DesktopLayout,
    foreground: Boolean,
): Boolean =
    pendingTakeoverOnStream &&
        connection == ConnectionStatus.CONNECTED &&
        desktopStatus == DesktopStatus.STREAMING &&
        (layout == DesktopLayout.Split || layout == DesktopLayout.Fullscreen) &&
        foreground
