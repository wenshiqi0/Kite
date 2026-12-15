package io.github.wenshiqi0.kite.ui

import androidx.annotation.DrawableRes
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import io.github.wenshiqi0.kite.R

@DrawableRes
internal fun harnessIconRes(provider: String): Int? = when (provider) {
    "codex" -> R.drawable.harness_codex
    "antigravity" -> R.drawable.harness_antigravity
    "claude" -> R.drawable.harness_claude
    "dsh" -> R.drawable.harness_dsh
    "ply" -> R.drawable.harness_ply
    "pi" -> R.drawable.harness_pi
    else -> null
}

@Composable
internal fun HarnessIcon(provider: String, modifier: Modifier = Modifier, decorative: Boolean = false) {
    val icon = harnessIconRes(provider)
    val label = if (decorative) null else providerLabel(provider)
    val size = modifier.size(20.dp)
    if (icon != null) {
        Image(painterResource(icon), contentDescription = label, modifier = size)
    } else {
        ProductIcon(Mark.Terminal, modifier = size.semantics { if (label != null) contentDescription = label })
    }
}
