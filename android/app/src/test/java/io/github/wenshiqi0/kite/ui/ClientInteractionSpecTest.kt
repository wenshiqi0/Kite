package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.GitWorkspaceInfo
import io.github.wenshiqi0.kite.core.HostRecord
import io.github.wenshiqi0.kite.core.ResponsePhase
import io.github.wenshiqi0.kite.core.SessionHandoffOriginInfo
import io.github.wenshiqi0.kite.core.SessionInfo
import io.github.wenshiqi0.kite.core.SubagentInfo
import io.github.wenshiqi0.kite.core.WorktreeInfo
import io.github.wenshiqi0.kite.core.WorktreeRepoInfo
import org.junit.Assert.*
import org.junit.Test

/** Unit tests enforcing docs/spec/client-interaction.md §1.4, §2, §3, §4.3/4.5, §5. */
class ClientInteractionSpecTest {
    private fun richSession(
        status: String = "saved",
        archived: Boolean = false,
        title: String = "Fix turn rail overlap",
        preview: String = "Updated trailing gutter geometry",
    ): SessionInfo = SessionInfo(
        id = "sess-9f8e7d6c",
        provider = "codex",
        title = title,
        preview = preview,
        cwd = "/home/wenshiqi/workspace/Kite-wt",
        archived = archived,
        updatedMs = 1_700_000_000_000L,
        agentId = "agent-1234",
        status = status,
        recorded = true,
        subagents = listOf(
            SubagentInfo("sub-1", "sess-9f8e7d6c", "Verifier", "Check layout", "working", 1_700_000_000_000L),
        ),
        subagentsError = false,
        delegatedChild = false,
        gitWorkspace = GitWorkspaceInfo(
            repoName = "Kite",
            repoRoot = "/home/wenshiqi/workspace/Kite",
            branch = "feat/ui-polish",
            linked = true,
            writeLocked = true,
        ),
        delegationPolicy = "auto",
        inheritedFromParent = true,
        role = "worker",
        label = "ui-polish",
        handoffOrigin = SessionHandoffOriginInfo(
            fromHostId = "h1",
            fromMachine = "wen-h255",
            fromSessionId = "origin-sess",
            fromProvider = "antigravity",
            fromTitle = "Audit",
            handedOffAtMs = 1_699_999_000_000L,
        ),
        workflowSummary = null,
    )

    @Test
    fun sessionRowPresentationEmitsNoBannedMetadata() {
        val session = richSession(status = "done")
        val row = buildSessionRowPresentation(session, SessionStatus.Completed, unreadDot = false)
        assertEquals("codex", row.provider)
        assertEquals("Fix turn rail overlap", row.title)
        assertEquals("Updated trailing gutter geometry", row.preview)
        assertNull(row.status.dotTone)
        assertNull(row.status.labelRes)
        assertFalse(row.status.offlineDimmed)

        // Verify the rendered textual fields contain none of §2.2's banned fields.
        val visibleText = listOfNotNull(row.title, row.preview).joinToString(" ")
        for (banned in listOf(
            "wen-h255",
            "Kite@feat/ui-polish",
            "feat/ui-polish",
            "Worktree",
            "写锁",
            "继承 Turbo",
            "全自动",
            "交接自",
            "sess-9f8e7d6c",
            "agent-1234",
            "Codex",
            "Antigravity",
            "已归档",
            "已保存",
            "已完成",
            "等待消息",
            "Verifier",
        )) {
            assertFalse("Session row must not emit banned token '$banned'", visibleText.contains(banned))
        }
    }

    @Test
    fun statusIndicatorsMatchSpecSection14Exactly() {
        // Running/Starting -> Running dot only, no text label, a11y "运行中"
        for (status in listOf(SessionStatus.Running, SessionStatus.Starting)) {
            val ind = sessionStatusIndicator(status)
            assertEquals(SessionDotTone.RUNNING, ind.dotTone)
            assertNull(ind.labelRes)
            assertEquals(R.string.session_running, ind.dotA11yRes)
            assertFalse(ind.offlineDimmed)
        }
        // Question / Attention / Paused -> Warning dot + text label
        assertEquals(
            SessionStatusIndicator(SessionDotTone.WARNING, R.string.session_question, R.string.session_question, false),
            sessionStatusIndicator(SessionStatus.Question),
        )
        assertEquals(
            SessionStatusIndicator(SessionDotTone.WARNING, R.string.session_status_approval, R.string.session_status_approval, false),
            sessionStatusIndicator(SessionStatus.Attention),
        )
        assertEquals(
            SessionStatusIndicator(SessionDotTone.WARNING, R.string.agent_paused, R.string.agent_paused, false),
            sessionStatusIndicator(SessionStatus.Paused),
        )
        // Failed -> Error dot + "失败"
        assertEquals(
            SessionStatusIndicator(SessionDotTone.ERROR, R.string.session_status_failed, R.string.session_status_failed, false),
            sessionStatusIndicator(SessionStatus.Failed),
        )
        // Disconnected -> no dot, 40% dimmed icon, "离线"
        assertEquals(
            SessionStatusIndicator(null, R.string.session_status_offline, null, true),
            sessionStatusIndicator(SessionStatus.Disconnected),
        )
        // Normal states -> NO dot, NO label, NOT dimmed
        for (normal in listOf(
            SessionStatus.Completed,
            SessionStatus.Idle,
            SessionStatus.Saved,
            SessionStatus.Released,
            SessionStatus.Stopped,
            SessionStatus.Unknown,
        )) {
            val ind = sessionStatusIndicator(normal)
            assertNull("Normal state $normal must have no dot", ind.dotTone)
            assertNull("Normal state $normal must have no text label", ind.labelRes)
            assertFalse("Normal state $normal must not be dimmed", ind.offlineDimmed)
        }
    }

    @Test
    fun sessionFiltersAndRowMenuFollowSpecSection23And24() {
        assertTrue(sessionMatchesFilter(SessionStatus.Running, SessionListFilter.RUNNING))
        assertTrue(sessionMatchesFilter(SessionStatus.Starting, SessionListFilter.RUNNING))
        assertFalse(sessionMatchesFilter(SessionStatus.Completed, SessionListFilter.RUNNING))

        for (pending in listOf(SessionStatus.Question, SessionStatus.Attention, SessionStatus.Paused, SessionStatus.Failed)) {
            assertTrue("$pending belongs in PENDING", sessionMatchesFilter(pending, SessionListFilter.PENDING))
        }
        assertFalse(sessionMatchesFilter(SessionStatus.Running, SessionListFilter.PENDING))
        assertFalse(sessionMatchesFilter(SessionStatus.Idle, SessionListFilter.PENDING))

        val items = buildSessionRowMenuItems(includeHandoff = true, archived = false)
        assertEquals(
            listOf(SessionRowMenuAction.HANDOFF, SessionRowMenuAction.ARCHIVE_OR_RESTORE, SessionRowMenuAction.DELETE),
            items.map { it.action },
        )
        assertEquals(0, items[0].groupIndex)
        assertEquals(1, items[1].groupIndex)
        assertEquals(1, items[2].groupIndex)
        assertTrue(items.last().destructive)
    }

    @Test
    fun topBarIconBudgetAndOrderHoldAt360_412_600_840dp() {
        val widths = listOf(360f, 412f, 600f, 840f)
        for (width in widths) {
            for (inbox in listOf(false, true)) {
                for (tasks in listOf(false, true)) {
                    for (swarm in listOf(false, true)) {
                        val layout = computeChatTopBarActionLayout(width, inbox, tasks, swarm)
                        val expectedWide = width >= 600f
                        assertEquals(expectedWide, layout.wide)
                        assertTrue(
                            "width=$width inbox=$inbox tasks=$tasks swarm=$swarm exceeded budget ${layout.maxBudget}: ${layout.inlineSlots}",
                            layout.inlineSlots.size <= layout.maxBudget,
                        )
                        assertEquals("More must always be rightmost", TopBarSlot.MORE, layout.inlineSlots.last())
                        if (!inbox) {
                            assertFalse("Inbox must stay hidden when count==0", TopBarSlot.INBOX in layout.inlineSlots)
                            assertFalse(layout.overflowInbox)
                        }
                        if (expectedWide) {
                            assertTrue("Tablet must show desktop button", TopBarSlot.DESKTOP in layout.inlineSlots)
                            assertFalse("Tablet fits all 5 slots without overflow", layout.overflowInbox)
                            assertEquals(TopBarSlot.DESKTOP, layout.inlineSlots[layout.inlineSlots.size - 2])
                        } else {
                            assertFalse("Phone must not show inline desktop button", TopBarSlot.DESKTOP in layout.inlineSlots)
                            if (inbox && tasks && swarm) {
                                assertTrue("Phone overflows Inbox into More when Tasks+Swarm present", layout.overflowInbox)
                                assertEquals(listOf(TopBarSlot.TASKS, TopBarSlot.SWARM, TopBarSlot.MORE), layout.inlineSlots)
                            } else if (inbox) {
                                assertFalse(layout.overflowInbox)
                                assertEquals(TopBarSlot.INBOX, layout.inlineSlots.first())
                            }
                        }
                    }
                }
            }
        }
    }

    @Test
    fun moreMenuRespectsCapGroupsOrderingAndPrunedActionBanlist() {
        val forbiddenLabels = setOf(
            R.string.new_session,
            R.string.open_desktop,
            R.string.mode_split,
            R.string.desktop_disconnect,
            R.string.desktop_audio_mute,
            R.string.desktop_audio_enable,
            R.string.control_room_title,
            R.string.host_settings,
            R.string.connection_diagnostics,
            R.string.chat_perf_toggle,
        )

        for (wide in listOf(false, true)) {
            for (overflowInbox in listOf(false, true)) {
                for (desktopConnected in listOf(false, true)) {
                    for (desktopVisible in listOf(false, true)) {
                        for (stopTakeover in listOf(false, true)) {
                            for (hasSession in listOf(false, true)) {
                                for (archived in listOf(false, true)) {
                                    for (canPause in listOf(false, true)) {
                                        for (hasTerminal in listOf(false, true)) {
                                            val spec = buildChatMoreMenuSpec(
                                                wide = wide,
                                                overflowInbox = overflowInbox,
                                                desktopConnected = desktopConnected,
                                                desktopVisible = desktopVisible,
                                                stopTakeover = stopTakeover,
                                                hasSession = hasSession,
                                                sessionArchived = archived,
                                                sessionBusy = false,
                                                connected = desktopConnected,
                                                canPause = canPause,
                                                agentPaused = false,
                                                hasTerminal = hasTerminal,
                                            )
                                            assertTrue("More menu <= 8 executable items", spec.executableItemCount <= CHAT_MORE_MENU_MAX_ITEMS)
                                            assertTrue("More menu <= 3 groups", spec.groups.size <= CHAT_MORE_MENU_MAX_GROUPS)
                                            assertEquals(overflowInbox, spec.overflowInboxItem != null)

                                            // Group 1 always starts with Find, Turns
                                            assertEquals(
                                                listOf(ChatMoreMenuAction.FIND, ChatMoreMenuAction.TURNS_AND_BOOKMARKS),
                                                spec.groups.first().map { it.action },
                                            )

                                            // Desktop appears ONLY on phone when connected
                                            val hasDesktopAction = spec.allCoreItems.any { it.action == ChatMoreMenuAction.REMOTE_DESKTOP }
                                            assertEquals(!wide && desktopConnected, hasDesktopAction)

                                            // Delete is ALWAYS last and destructive when a session exists
                                            if (hasSession) {
                                                val last = spec.allCoreItems.last()
                                                assertEquals(ChatMoreMenuAction.DELETE, last.action)
                                                assertTrue(last.destructive)
                                            } else {
                                                assertFalse(spec.allCoreItems.any { it.action == ChatMoreMenuAction.DELETE })
                                            }

                                            // Zero §3.4 forbidden items
                                            for (item in spec.allCoreItems) {
                                                assertFalse(
                                                    "Forbidden §3.4 item appeared in More menu: ${item.action}",
                                                    item.labelRes in forbiddenLabels,
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @Test
    fun resolveCurrentTurnKeyFollowsViewportUpperThirdRule() {
        val turns = listOf(
            TurnStop("m1", "Q1", "A1"),
            TurnStop("m3", "Q2", "A2"),
            TurnStop("m5", "Q3", "A3"),
        )
        val rowMap = mapOf("m1" to 0, "m3" to 2, "m5" to 4)
        // Viewport 0..900 -> top third edge is 300.
        // m1 is scrolled above viewport (index 0 < firstVisible 1), m3 is at offset 220 (<= 300), m5 is at offset 550 (> 300).
        val visible = listOf(
            VisibleChatItem(index = 1, key = "a1", offset = -50, size = 250),
            VisibleChatItem(index = 2, key = "m3", offset = 220, size = 100),
            VisibleChatItem(index = 4, key = "m5", offset = 550, size = 120),
        )
        assertEquals(
            "m3",
            resolveCurrentTurnKey(turns, visible, rowMap::get, leadingRows = 0, viewportStartOffset = 0, viewportEndOffset = 900),
        )
        // If m3 is below upper third (offset 360), m1 (scrolled above) stays current.
        val visibleLower = listOf(
            VisibleChatItem(index = 1, key = "a1", offset = 0, size = 340),
            VisibleChatItem(index = 2, key = "m3", offset = 360, size = 100),
        )
        assertEquals(
            "m1",
            resolveCurrentTurnKey(turns, visibleLower, rowMap::get, leadingRows = 0, viewportStartOffset = 0, viewportEndOffset = 900),
        )
    }

    @Test
    fun bubbleMaxWidthsAndRelativeTimeThresholdMatchSpec() {
        assertEquals(340, USER_BUBBLE_MAX_WIDTH_DP)
        assertEquals(640, ASSISTANT_BUBBLE_MAX_WIDTH_DP)
        assertEquals(2, MOBILE_FIND_BAR_MAX_ROWS)
        assertEquals(64, SESSION_ROW_HEIGHT_DP)
        assertTrue(isJustNow(100_000L, 144_999L))
        assertFalse(isJustNow(100_000L, 145_000L))
        assertFalse(isJustNow(0L, 10_000L))
        assertEquals(RelativeTimeBucket.Empty, classifyRelativeTime(0L, 100_000L))
        assertEquals(RelativeTimeBucket.JustNow, classifyRelativeTime(100_000L, 140_000L))
        assertEquals(RelativeTimeBucket.Minutes(5), classifyRelativeTime(100_000L, 400_000L))
        assertEquals(RelativeTimeBucket.Hours(2), classifyRelativeTime(100_000L, 100_000L + 2 * 3_600_000L))
        assertEquals(RelativeTimeBucket.Days(3), classifyRelativeTime(100_000L, 100_000L + 3 * 86_400_000L))
    }

    @Test
    fun selectedLiveStatusUnifiesHeaderAndDrawerFilterCountsAcrossHosts() {
        val respondingPhase = responsePresentationPhase(
            phase = ResponsePhase.RESPONDING,
            sending = false,
            hasQuestion = false,
            hasApproval = false,
        )
        assertTrue(isResponseInProgress(respondingPhase))

        val selectedLive = SelectedSessionLiveStatus(
            hostId = "h1",
            sessionId = "s1",
            hasQuestion = false,
            hasApproval = false,
            paused = false,
            responseInProgress = isResponseInProgress(respondingPhase),
        )

        // Exact B-5 case: connected & selected (h1, s1) with idle session.status + RESPONDING phase
        // resolves to Running for header dot, drawer dot, RUNNING filter, and running count.
        val selectedStatus = resolveEffectiveSessionStatus("h1", "s1", "idle", connected = true, selectedLive = selectedLive)
        assertEquals(SessionStatus.Running, selectedStatus)
        assertEquals(SessionDotTone.RUNNING, sessionStatusIndicator(selectedStatus).dotTone)
        assertTrue(sessionMatchesFilter(selectedStatus, SessionListFilter.RUNNING))
        assertFalse(sessionMatchesFilter(selectedStatus, SessionListFilter.PENDING))

        // Keyed strictly by (hostId, sessionId): same sessionId on another host or other session on h1 stays Idle.
        val sameIdOtherHost = resolveEffectiveSessionStatus("h2", "s1", "idle", connected = true, selectedLive = selectedLive)
        val otherSessionSameHost = resolveEffectiveSessionStatus("h1", "s2", "idle", connected = true, selectedLive = selectedLive)
        assertEquals(SessionStatus.Idle, sameIdOtherHost)
        assertEquals(SessionStatus.Idle, otherSessionSameHost)
        val runningCount = listOf(selectedStatus, sameIdOtherHost, otherSessionSameHost)
            .count { sessionMatchesFilter(it, SessionListFilter.RUNNING) }
        assertEquals(1, runningCount)

        // Disconnected host always resolves to Disconnected even when responseInProgress is true.
        assertEquals(
            SessionStatus.Disconnected,
            resolveEffectiveSessionStatus("h1", "s1", "idle", connected = false, selectedLive = selectedLive),
        )

        // Question / Approval / Paused take priority over responseInProgress.
        assertEquals(
            SessionStatus.Question,
            resolveEffectiveSessionStatus("h1", "s1", "idle", connected = true, selectedLive = selectedLive.copy(hasQuestion = true)),
        )
        assertEquals(
            SessionStatus.Attention,
            resolveEffectiveSessionStatus("h1", "s1", "idle", connected = true, selectedLive = selectedLive.copy(hasApproval = true)),
        )
        assertEquals(
            SessionStatus.Paused,
            resolveEffectiveSessionStatus("h1", "s1", "working", connected = true, selectedLive = selectedLive.copy(paused = true)),
        )
    }

    @Test
    fun hostAndWorktreePickerFiltersRankPrimaryMatchesFirst() {
        assertEquals(8, RADIO_LIST_MAX_INLINE_ITEMS)

        val hosts = listOf(
            HostRecord("h1", "build-box", 22u, "wen-admin", null, null, 47989u),
            HostRecord("h2", "wen-mini", 22u, "dev", null, null, 47989u),
            HostRecord("h3", "gpu-node", 22u, "ml", null, null, 47989u),
        )
        assertEquals(listOf("h2", "h1"), filterHosts(hosts, "wen").map { it.id })
        assertEquals(hosts.map { it.id }, filterHosts(hosts, "   ").map { it.id })

        val repos = listOf(
            WorktreeRepoInfo(
                repoRoot = "/home/dev/Kite",
                repoName = "Kite",
                worktrees = listOf(
                    WorktreeInfo("/home/dev/Kite", "main", "1111111", linked = false, dirty = false, activeSessionIds = emptyList(), writeLockedBy = null),
                    WorktreeInfo("/home/dev/Kite-ui-audit", "feat/ui-audit", "2222222", linked = true, dirty = false, activeSessionIds = emptyList(), writeLockedBy = null),
                ),
            ),
            WorktreeRepoInfo(
                repoRoot = "/home/dev/audit-archive",
                repoName = "OtherRepo",
                worktrees = listOf(
                    WorktreeInfo("/home/dev/audit-archive", "release", "3333333", linked = false, dirty = false, activeSessionIds = emptyList(), writeLockedBy = null),
                ),
            ),
        )
        val filtered = filterWorktreeEntries(repos, "audit")
        assertEquals(listOf("feat/ui-audit", "release"), filtered.map { it.worktree.branch })
        assertEquals(listOf("OtherRepo"), filterWorktreeRepos(repos, "other").map { it.repoName })

        // §6 single-modal sub-view back stack: inner confirmations pop to their parent sub-view,
        // sub-views pop to Main, and Main pops to null (dismisses the single sheet).
        val confirmRemove = SessionFormSubView.ConfirmRemoveWorktree(
            repo = repos[0],
            worktree = repos[0].worktrees[1],
            returnTo = SessionFormSubView.WorktreePicker,
        )
        assertEquals(SessionFormSubView.WorktreePicker, popSessionFormSubView(confirmRemove))
        assertEquals(SessionFormSubView.Main, popSessionFormSubView(SessionFormSubView.WorktreePicker))
        assertEquals(SessionFormSubView.Main, popSessionFormSubView(SessionFormSubView.HostPicker))
        assertEquals(SessionFormSubView.Main, popSessionFormSubView(SessionFormSubView.RepoPicker))
        assertEquals(SessionFormSubView.Main, popSessionFormSubView(SessionFormSubView.ConfirmImmediateSend))
        assertNull(popSessionFormSubView(SessionFormSubView.Main))
    }
}
