package io.github.wenshiqi0.kite.ui.theme

import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import io.github.wenshiqi0.kite.BuildConfig

/** Shared by Compose and native Markdown. See docs/spec/client-design.md. */
object KiteColors {
    val Background = Color(BuildConfig.COLOR_BACKGROUND)
    val Surface = Color(BuildConfig.COLOR_SURFACE)
    val AssistantBubble = Color(BuildConfig.COLOR_ASSISTANT_BUBBLE)
    val UserBubble = Color(BuildConfig.COLOR_USER_BUBBLE)
    val ToolSurface = Color(BuildConfig.COLOR_TOOL_SURFACE)
    val RunningSurface = Color(BuildConfig.COLOR_RUNNING_SURFACE)
    val Field = Color(BuildConfig.COLOR_FIELD)
    val Selected = Color(BuildConfig.COLOR_SELECTED)

    val Text = Color(BuildConfig.COLOR_TEXT)
    val OnUserBubble = Color(BuildConfig.COLOR_ON_USER_BUBBLE)
    val Muted = Color(BuildConfig.COLOR_MUTED)
    val Link = Color(BuildConfig.COLOR_LINK)
    val Code = Color(BuildConfig.COLOR_CODE)
    val CodeSurface = Color(BuildConfig.COLOR_CODE_SURFACE)
    val Line = Color(BuildConfig.COLOR_LINE)
    val Outline = Color(BuildConfig.COLOR_OUTLINE)

    val Action = Color(BuildConfig.COLOR_ACTION)
    val OnAction = Color(BuildConfig.COLOR_ON_ACTION)
    val Focus = Color(BuildConfig.COLOR_FOCUS)
    val OnWarning = Color(BuildConfig.COLOR_ON_WARNING)
    val Running = Color(BuildConfig.COLOR_RUNNING)
    val Success = Color(BuildConfig.COLOR_SUCCESS)
    val Warning = Color(BuildConfig.COLOR_WARNING)
    val Error = Color(BuildConfig.COLOR_ERROR)

    // Orange belongs to send and new-session actions, never to generic Material controls.
    val Accent = Link
    val OnAccent = Background
    val AccentSurface = Selected
    val Raised = Field
    val Hover = Selected
    val WarningSurface = Warning.copy(alpha = .12f).compositeOver(Background)
    val ErrorSurface = Error.copy(alpha = .12f).compositeOver(Background)
    val SuccessSurface = Success.copy(alpha = .12f).compositeOver(Background)
    val Mouse = Raised
    val MouseLine = Muted
}

private val colors = with(KiteColors) {
    darkColorScheme(
        primary = Link, onPrimary = OnAccent,
        primaryContainer = Selected, onPrimaryContainer = Text,
        secondary = Muted, onSecondary = Background,
        secondaryContainer = Selected, onSecondaryContainer = Text,
        tertiary = Running, onTertiary = Background,
        tertiaryContainer = RunningSurface, onTertiaryContainer = Running,
        background = Background, onBackground = Text,
        surface = Surface, onSurface = Text,
        surfaceVariant = Raised, onSurfaceVariant = Muted,
        surfaceDim = Background, surfaceBright = Hover,
        surfaceContainerLowest = Background, surfaceContainerLow = Surface,
        surfaceContainer = Raised, surfaceContainerHigh = Raised, surfaceContainerHighest = Hover,
        outline = Muted, outlineVariant = Line,
        error = Error, onError = Background,
        errorContainer = ErrorSurface, onErrorContainer = Text,
        inverseSurface = Text, inverseOnSurface = Background, inversePrimary = UserBubble,
    )
}

@Composable
fun KiteTheme(content: @Composable () -> Unit) {
    MaterialTheme(colorScheme = colors) {
        CompositionLocalProvider(LocalContentColor provides KiteColors.Text, content = content)
    }
}
