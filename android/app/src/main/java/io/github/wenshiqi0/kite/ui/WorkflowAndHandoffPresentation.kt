package io.github.wenshiqi0.kite.ui

import androidx.annotation.StringRes
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.ProviderInfo
import io.github.wenshiqi0.kite.core.SessionHandoffOriginInfo
import io.github.wenshiqi0.kite.core.WorkflowStageSummaryInfo
import java.util.Locale

/** Pure snapshot-to-UI presentation helpers for multi-agent workflow lineage, permissions, and handoff. */
internal enum class PermissionPolicyTone { ACCENT, WARNING, MUTED }

internal data class PermissionBadgePresentation(
    @param:StringRes val labelRes: Int,
    val tone: PermissionPolicyTone,
)

internal enum class WorkflowStageTone { ACCENT, WARNING, SUCCESS, ERROR }

internal data class WorkflowStagePill(
    @param:StringRes val labelRes: Int,
    val count: Int,
    val tone: WorkflowStageTone,
)

internal fun delegationPermissionBadge(
    policy: String?,
    inheritedFromParent: Boolean,
): PermissionBadgePresentation? = when (policy?.trim()?.lowercase(Locale.ROOT)) {
    "auto" -> PermissionBadgePresentation(
        labelRes = if (inheritedFromParent) {
            R.string.permission_policy_inherited_turbo
        } else {
            R.string.permission_policy_auto
        },
        tone = PermissionPolicyTone.ACCENT,
    )
    "isolated_auto" -> PermissionBadgePresentation(
        labelRes = R.string.permission_policy_isolated_auto,
        tone = PermissionPolicyTone.ACCENT,
    )
    "human_in_the_loop" -> PermissionBadgePresentation(
        labelRes = R.string.permission_policy_human,
        tone = PermissionPolicyTone.WARNING,
    )
    "strict" -> PermissionBadgePresentation(
        labelRes = R.string.permission_policy_strict,
        tone = PermissionPolicyTone.MUTED,
    )
    else -> null
}

internal fun workflowStagePills(summary: WorkflowStageSummaryInfo?): List<WorkflowStagePill> {
    if (summary == null) return emptyList()
    return buildList {
        if (summary.running > 0u) {
            add(WorkflowStagePill(R.string.workflow_stage_running, summary.running.toInt(), WorkflowStageTone.ACCENT))
        }
        if (summary.waitingApproval > 0u) {
            add(WorkflowStagePill(R.string.workflow_stage_waiting_approval, summary.waitingApproval.toInt(), WorkflowStageTone.WARNING))
        }
        if (summary.waitingQuestion > 0u) {
            add(WorkflowStagePill(R.string.workflow_stage_waiting_question, summary.waitingQuestion.toInt(), WorkflowStageTone.WARNING))
        }
        if (summary.completed > 0u) {
            add(WorkflowStagePill(R.string.workflow_stage_completed, summary.completed.toInt(), WorkflowStageTone.SUCCESS))
        }
        if (summary.failed > 0u) {
            add(WorkflowStagePill(R.string.workflow_stage_failed, summary.failed.toInt(), WorkflowStageTone.ERROR))
        }
    }
}

internal fun subagentRoleLabel(role: String?, label: String?): String? {
    val cleanRole = role?.trim().orEmpty()
    val cleanLabel = label?.trim().orEmpty()
    return when {
        cleanRole.isNotEmpty() && cleanLabel.isNotEmpty() ->
            if (cleanRole.equals(cleanLabel, ignoreCase = true)) cleanRole else "$cleanRole · $cleanLabel"
        cleanRole.isNotEmpty() -> cleanRole
        cleanLabel.isNotEmpty() -> cleanLabel
        else -> null
    }
}

internal fun handoffOriginSummary(
    origin: SessionHandoffOriginInfo,
    providerDisplayName: String,
): String {
    val machine = origin.fromMachine?.trim().orEmpty()
    val provider = providerDisplayName.trim().ifEmpty { origin.fromProvider }
    return if (machine.isNotEmpty()) "$machine/$provider" else provider
}

internal fun defaultHandoffTargetHost(
    recommendedHostId: String?,
    connectedHostIds: List<String>,
    sourceHostId: String,
): String = when {
    !recommendedHostId.isNullOrBlank() && recommendedHostId in connectedHostIds -> recommendedHostId
    sourceHostId.isNotBlank() && sourceHostId in connectedHostIds -> sourceHostId
    else -> connectedHostIds.firstOrNull().orEmpty()
}

internal fun defaultHandoffTargetProvider(
    providers: List<ProviderInfo>,
    sourceProvider: String,
): String = when {
    providers.any { it.id == sourceProvider } -> sourceProvider
    providers.any { it.id == "codex" } -> "codex"
    else -> providers.firstOrNull()?.id.orEmpty()
}

internal fun canExecuteSessionHandoff(
    targetHostId: String,
    targetProvider: String,
    availableProviders: List<ProviderInfo>,
    prompt: String,
    busy: Boolean,
): Boolean = !busy &&
    targetHostId.isNotBlank() &&
    availableProviders.any { it.id == targetProvider } &&
    prompt.isNotBlank()
