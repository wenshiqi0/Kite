package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AgentInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors

/** The destination host may still be showing a previous conversation during startup. */
internal data class NewSessionTarget(val host: String, val provider: String, val existingIds: Set<String>) {
    fun ownsDraft(selectedHost: String?, id: String?, selectedProvider: String?, draftKey: String?): Boolean =
        selectedHost == host && selectedProvider == provider && !id.isNullOrBlank() &&
            id !in existingIds && draftKey == "$host/$id"
}

enum class SessionStartupPhase {
    INITIALIZING, READY, FAILED, INACTIVE;
    val canSubmit: Boolean get() = this == READY
}

fun sessionStartupPhase(creating: Boolean, connected: Boolean, agent: AgentInfo?, composerReady: Boolean, failed: Boolean, managedChat: Boolean = agent?.agent == "codex"): SessionStartupPhase = when {
    creating -> SessionStartupPhase.INITIALIZING
    !connected -> SessionStartupPhase.INACTIVE
    failed -> SessionStartupPhase.FAILED
    agent == null -> SessionStartupPhase.INACTIVE
    agent.launchPending || managedChat && !composerReady -> SessionStartupPhase.INITIALIZING
    else -> SessionStartupPhase.READY
}

@Composable
fun SessionInitializationMessage(
    modifier: Modifier = Modifier,
    failed: Boolean = false,
    draftAvailable: Boolean = false,
    details: String? = null,
    retryEnabled: Boolean = true,
    onRetry: () -> Unit = {},
) {
    Column(modifier.verticalScroll(rememberScrollState()).padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (!failed) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp, color = KiteColors.Running)
        val label = when {
            failed -> R.string.session_initialization_failed
            draftAvailable -> R.string.session_initializing_draft
            else -> R.string.session_initializing
        }
        Text(stringResource(label), color = if (failed) KiteColors.Error else KiteColors.Running, fontSize = 14.sp)
        if (failed) {
            details?.trim()?.takeIf { it.isNotEmpty() }?.let { Text(it, color = KiteColors.Muted, fontSize = 13.sp) }
            TextButton(onClick = onRetry, enabled = retryEnabled) { Text(stringResource(R.string.retry)) }
        }
    }
}
