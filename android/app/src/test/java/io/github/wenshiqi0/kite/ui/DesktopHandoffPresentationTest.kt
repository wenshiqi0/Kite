package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AgentPauseStatus
import io.github.wenshiqi0.kite.core.ResponsePhase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DesktopHandoffPresentationTest {
    @Test
    fun capsuleStatePrioritizesPauseApprovalAndQuestionBeforeWorkingOrCompleted() {
        assertEquals(
            CapsuleAgentState.Paused,
            capsuleAgentState("working", ResponsePhase.THINKING, AgentPauseStatus.PAUSED, hasApproval = true, hasQuestion = true),
        )
        assertEquals(
            CapsuleAgentState.WaitingApproval,
            capsuleAgentState("working", ResponsePhase.WAITING, AgentPauseStatus.RUNNING, hasApproval = true, hasQuestion = true),
        )
        assertEquals(
            CapsuleAgentState.WaitingAnswer,
            capsuleAgentState("blocked", ResponsePhase.WAITING, AgentPauseStatus.RUNNING, hasApproval = false, hasQuestion = true),
        )
        assertEquals(
            CapsuleAgentState.Working,
            capsuleAgentState("idle", ResponsePhase.TOOL, AgentPauseStatus.RUNNING, hasApproval = false, hasQuestion = false),
        )
        assertEquals(
            CapsuleAgentState.Working,
            capsuleAgentState("working", ResponsePhase.IDLE, AgentPauseStatus.RUNNING, hasApproval = false, hasQuestion = false),
        )
        assertEquals(
            CapsuleAgentState.Completed,
            capsuleAgentState("done", ResponsePhase.IDLE, AgentPauseStatus.RUNNING, hasApproval = false, hasQuestion = false),
        )
        assertEquals(
            CapsuleAgentState.Idle,
            capsuleAgentState("idle", ResponsePhase.IDLE, AgentPauseStatus.RUNNING, hasApproval = false, hasQuestion = false),
        )
        assertEquals(R.string.capsule_status_working, CapsuleAgentState.Working.label)
        assertEquals(R.string.capsule_status_waiting_approval, CapsuleAgentState.WaitingApproval.label)
        assertEquals(R.string.capsule_status_waiting_answer, CapsuleAgentState.WaitingAnswer.label)
        assertEquals(R.string.capsule_status_completed, CapsuleAgentState.Completed.label)
    }

    @Test
    fun handoffDraftPrefillsWindowTitleAndPreservesExistingUserDraftWithoutDuplicates() {
        val withWindow: (String) -> String = { title -> "我已完成桌面操作（当前窗口：$title），请基于附带的桌面截图继续。" }
        val generic = "我已完成桌面操作，请基于附带的桌面截图继续。"

        assertEquals(
            "我已完成桌面操作（当前窗口：Chrome - Login），请基于附带的桌面截图继续。",
            buildHandoffDraft("", "  Chrome - Login  ", withWindow, generic),
        )
        assertEquals(
            generic,
            buildHandoffDraft("   ", "   ", withWindow, generic),
        )
        assertEquals(
            "请帮我检查表单\n$generic",
            buildHandoffDraft("请帮我检查表单", null, withWindow, generic),
        )
        val alreadyPresent = "请帮我检查表单\n$generic"
        assertEquals(
            alreadyPresent,
            buildHandoffDraft(alreadyPresent, null, withWindow, generic),
        )
    }

    @Test
    fun takeoverChipsOnlyAppearWhenDesktopEnabledAndGuiContextApplies() {
        assertTrue(shouldShowDesktopTakeoverChip(hasComputerTool = true, desktopEnabled = true))
        assertFalse(shouldShowDesktopTakeoverChip(hasComputerTool = false, desktopEnabled = true))
        assertFalse(shouldShowDesktopTakeoverChip(hasComputerTool = true, desktopEnabled = false))

        assertTrue(
            shouldShowBlockedGuiTakeoverChip(
                agentStatus = "blocked",
                hasApproval = false,
                hasQuestion = false,
                responseInProgress = false,
                desktopEnabled = true,
            ),
        )
        assertFalse(
            shouldShowBlockedGuiTakeoverChip(
                agentStatus = "blocked",
                hasApproval = true,
                hasQuestion = false,
                responseInProgress = false,
                desktopEnabled = true,
            ),
        )
        assertTrue(
            shouldShowAssistantDesktopChip(
                isLatestAssistant = true,
                hasRecentComputerTool = true,
                waitingOnUser = true,
                desktopEnabled = true,
            ),
        )
        assertFalse(
            shouldShowAssistantDesktopChip(
                isLatestAssistant = false,
                hasRecentComputerTool = true,
                waitingOnUser = true,
                desktopEnabled = true,
            ),
        )
    }
}
