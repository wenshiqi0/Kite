package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.ProviderInfo
import io.github.wenshiqi0.kite.core.SessionHandoffOriginInfo
import io.github.wenshiqi0.kite.core.WorkflowStageSummaryInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class WorkflowAndHandoffPresentationTest {
    private fun provider(id: String) = ProviderInfo(
        id = id,
        managedChat = true,
        models = true,
        attachments = true,
        skills = true,
        usage = true,
        pause = true,
        terminal = false,
        release = false,
    )

    @Test
    fun delegationPermissionBadgesReflectInheritedTurboAndOtherPolicies() {
        assertEquals(
            PermissionBadgePresentation(R.string.permission_policy_inherited_turbo, PermissionPolicyTone.ACCENT),
            delegationPermissionBadge("auto", inheritedFromParent = true),
        )
        assertEquals(
            PermissionBadgePresentation(R.string.permission_policy_auto, PermissionPolicyTone.ACCENT),
            delegationPermissionBadge("auto", inheritedFromParent = false),
        )
        assertEquals(
            PermissionBadgePresentation(R.string.permission_policy_isolated_auto, PermissionPolicyTone.ACCENT),
            delegationPermissionBadge("isolated_auto", inheritedFromParent = false),
        )
        assertEquals(
            PermissionBadgePresentation(R.string.permission_policy_human, PermissionPolicyTone.WARNING),
            delegationPermissionBadge("human_in_the_loop", inheritedFromParent = false),
        )
        assertEquals(
            PermissionBadgePresentation(R.string.permission_policy_strict, PermissionPolicyTone.MUTED),
            delegationPermissionBadge("strict", inheritedFromParent = false),
        )
        assertNull(delegationPermissionBadge(null, inheritedFromParent = false))
        assertNull(delegationPermissionBadge("unknown", inheritedFromParent = true))
    }

    @Test
    fun workflowStagePillsMapOnlyNonZeroCountsInConsistentOrder() {
        assertTrue(workflowStagePills(null).isEmpty())

        val summary = WorkflowStageSummaryInfo(
            total = 7u,
            running = 2u,
            waitingApproval = 1u,
            waitingQuestion = 0u,
            completed = 3u,
            failed = 1u,
        )
        assertEquals(
            listOf(
                WorkflowStagePill(R.string.workflow_stage_running, 2, WorkflowStageTone.ACCENT),
                WorkflowStagePill(R.string.workflow_stage_waiting_approval, 1, WorkflowStageTone.WARNING),
                WorkflowStagePill(R.string.workflow_stage_completed, 3, WorkflowStageTone.SUCCESS),
                WorkflowStagePill(R.string.workflow_stage_failed, 1, WorkflowStageTone.ERROR),
            ),
            workflowStagePills(summary),
        )

        val questionOnly = WorkflowStageSummaryInfo(
            total = 1u,
            running = 0u,
            waitingApproval = 0u,
            waitingQuestion = 1u,
            completed = 0u,
            failed = 0u,
        )
        assertEquals(
            listOf(WorkflowStagePill(R.string.workflow_stage_waiting_question, 1, WorkflowStageTone.WARNING)),
            workflowStagePills(questionOnly),
        )
    }

    @Test
    fun roleLabelAndHandoffOriginSummaryFormatCleanly() {
        assertEquals("verifier · security-audit", subagentRoleLabel("verifier", "security-audit"))
        assertEquals("worker", subagentRoleLabel("worker", "WORKER"))
        assertEquals("worker", subagentRoleLabel("worker", null))
        assertEquals("audit", subagentRoleLabel(" ", "audit"))
        assertNull(subagentRoleLabel(null, "  "))

        val withMachine = SessionHandoffOriginInfo(
            fromHostId = "h1",
            fromMachine = "wen-h255",
            fromSessionId = "s1",
            fromProvider = "codex",
            fromTitle = "Wave 3",
            handedOffAtMs = 1000L,
        )
        assertEquals("wen-h255/Codex", handoffOriginSummary(withMachine, "Codex"))

        val withoutMachine = withMachine.copy(fromMachine = null)
        assertEquals("Claude", handoffOriginSummary(withoutMachine, "Claude"))
    }

    @Test
    fun handoffTargetDefaultsAndExecutionGuardRespectConnectedProvidersAndDraft() {
        assertEquals(
            "h2",
            defaultHandoffTargetHost("h2", listOf("h1", "h2"), sourceHostId = "h1"),
        )
        assertEquals(
            "h1",
            defaultHandoffTargetHost("h-offline", listOf("h1", "h2"), sourceHostId = "h1"),
        )
        assertEquals(
            "h2",
            defaultHandoffTargetHost(null, listOf("h2"), sourceHostId = "h-offline"),
        )

        val providers = listOf(provider("codex"), provider("antigravity"))
        assertEquals("antigravity", defaultHandoffTargetProvider(providers, "antigravity"))
        assertEquals("codex", defaultHandoffTargetProvider(providers, "claude"))
        assertEquals("claude", defaultHandoffTargetProvider(listOf(provider("claude")), "codex"))

        assertTrue(canExecuteSessionHandoff("h2", "codex", providers, "Continue Wave 3", busy = false))
        assertFalse(canExecuteSessionHandoff("h2", "codex", providers, "Continue Wave 3", busy = true))
        assertFalse(canExecuteSessionHandoff("", "codex", providers, "Continue Wave 3", busy = false))
        assertFalse(canExecuteSessionHandoff("h2", "claude", providers, "Continue Wave 3", busy = false))
        assertFalse(canExecuteSessionHandoff("h2", "codex", providers, "   ", busy = false))
    }
}
