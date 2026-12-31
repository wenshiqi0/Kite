package io.github.wenshiqi0.kite.ui

/** Layout units are dp; video resolution and input coordinates stay in source pixels. */
object WorkspaceGeometry {
    private const val BAR = 48f
    private const val MIN_CHAT = 48f
    private const val MIN_VIDEO = 64f

    data class Split(
        val showHeader: Boolean,
        val showToolbar: Boolean,
        val videoHeight: Float,
        val padHeight: Float,
        val padAvailable: Boolean,
        val maxChatBarsHeight: Float,
    )

    fun split(
        width: Float, usableHeight: Float, aspect: Float, footer: Float, adjustment: Float,
        padRequested: Boolean, heightWithoutIme: Float = usableHeight, chatBarsHeight: Float = 0f,
    ): Split {
        // Keep the switch usable while the IME is up: tapping it first dismisses the IME.
        // Reserve the composer even if it was clipped on the previous measurement pass.
        val composerAndChat = footer.coerceAtLeast(66f) + MIN_CHAT
        val reserved = composerAndChat + chatBarsHeight
        val padRoom = heightWithoutIme - reserved - 2 * BAR - MIN_VIDEO
        val pad = when {
            padRoom < 144f -> 0f
            heightWithoutIme < 640f || padRoom < 176f -> 144f
            else -> 176f
        }
        val chromeRoom = usableHeight - reserved
        val padHeight = if (padRequested && chromeRoom >= 2 * BAR + MIN_VIDEO + pad) pad else 0f
        // In a shallow viewport, reclaim the header before hiding the preview.
        val showHeader = chromeRoom >= 2 * BAR + MIN_VIDEO
        val videoRoom = chromeRoom - (if (showHeader) 2 * BAR else BAR) - padHeight
        val videoHeight = if (videoRoom >= MIN_VIDEO) {
            val preferred = width / aspect.coerceIn(.1f, 10f) + adjustment
            preferred.coerceIn(MIN_VIDEO, (videoRoom + MIN_CHAT - 144f).coerceAtLeast(MIN_VIDEO))
        } else if (videoRoom >= 32f) videoRoom else 0f
        return Split(
            showHeader = showHeader,
            showToolbar = chromeRoom >= BAR,
            videoHeight = videoHeight,
            padHeight = padHeight,
            padAvailable = pad > 0f,
            maxChatBarsHeight = (usableHeight - composerAndChat).coerceAtLeast(BAR),
        )
    }
}
