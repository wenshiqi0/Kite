package io.github.wenshiqi0.kite.ui

import androidx.annotation.StringRes
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AgentPauseStatus
import io.github.wenshiqi0.kite.core.ResponsePhase

/** Presentation helpers for one-tap Chat ↔ Desktop takeover, capsule status, and handoff drafts. */
enum class CapsuleAgentState(@param:StringRes val label: Int) {
    Working(R.string.capsule_status_working),
    WaitingApproval(R.string.capsule_status_waiting_approval),
    WaitingAnswer(R.string.capsule_status_waiting_answer),
    Completed(R.string.capsule_status_completed),
    Paused(R.string.agent_paused),
    Idle(R.string.agent_idle),
}

internal fun capsuleAgentState(
    agentStatus: String?,
    responsePhase: ResponsePhase,
    agentPause: AgentPauseStatus,
    hasApproval: Boolean,
    hasQuestion: Boolean,
): CapsuleAgentState = when {
    agentPause == AgentPauseStatus.PAUSED -> CapsuleAgentState.Paused
    hasApproval -> CapsuleAgentState.WaitingApproval
    hasQuestion -> CapsuleAgentState.WaitingAnswer
    responsePhase in listOf(
        ResponsePhase.SENDING,
        ResponsePhase.THINKING,
        ResponsePhase.TOOL,
        ResponsePhase.RESPONDING,
    ) || agentStatus == "working" -> CapsuleAgentState.Working
    agentStatus == "blocked" -> CapsuleAgentState.WaitingApproval
    agentStatus == "done" || agentStatus == "completed" -> CapsuleAgentState.Completed
    else -> CapsuleAgentState.Idle
}

internal fun shouldShowDesktopTakeoverChip(hasComputerTool: Boolean, desktopEnabled: Boolean): Boolean =
    desktopEnabled && hasComputerTool

internal fun shouldShowBlockedGuiTakeoverChip(
    agentStatus: String?,
    hasApproval: Boolean,
    hasQuestion: Boolean,
    responseInProgress: Boolean,
    desktopEnabled: Boolean,
): Boolean = desktopEnabled && agentStatus == "blocked" && !hasApproval && !hasQuestion && !responseInProgress

internal fun shouldShowAssistantDesktopChip(
    isLatestAssistant: Boolean,
    hasRecentComputerTool: Boolean,
    waitingOnUser: Boolean,
    desktopEnabled: Boolean,
): Boolean = desktopEnabled && isLatestAssistant && hasRecentComputerTool && waitingOnUser

/**
 * Prefills an editable draft hint after desktop handoff while preserving any existing user draft.
 * Never submits or mutates remote session state.
 */
internal fun buildHandoffDraft(
    existingDraft: String,
    activeWindowTitle: String?,
    hintWithWindow: (String) -> String,
    genericHint: String,
): String {
    val cleanTitle = activeWindowTitle?.trim()?.takeIf { it.isNotEmpty() }
    val hint = (if (cleanTitle != null) hintWithWindow(cleanTitle) else genericHint).trim()
    val existing = existingDraft.trim()
    if (existing.isEmpty()) return hint
    if (hint.isEmpty() || existing.contains(hint)) return existingDraft
    return "$existing\n$hint"
}
