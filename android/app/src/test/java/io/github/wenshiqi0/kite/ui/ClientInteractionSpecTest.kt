package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.AccountUsageInfo
import io.github.wenshiqi0.kite.core.AgentNoticeInfo
import io.github.wenshiqi0.kite.core.AgentNoticeKind
import io.github.wenshiqi0.kite.core.AgentPauseStatus
import io.github.wenshiqi0.kite.core.ComposerInfo
import io.github.wenshiqi0.kite.core.ConnectionStatus
import io.github.wenshiqi0.kite.core.ConnectionStep
import io.github.wenshiqi0.kite.core.ControlRoomSummaryInfo
import io.github.wenshiqi0.kite.core.CoreSnapshot
import io.github.wenshiqi0.kite.core.DesktopInfo
import io.github.wenshiqi0.kite.core.DesktopStatus
import io.github.wenshiqi0.kite.core.GitWorkspaceInfo
import io.github.wenshiqi0.kite.core.HistoryInfo
import io.github.wenshiqi0.kite.core.HostConnectionInfo
import io.github.wenshiqi0.kite.core.HostRecord
import io.github.wenshiqi0.kite.core.ResponsePhase
import io.github.wenshiqi0.kite.core.SessionHandoffOriginInfo
import io.github.wenshiqi0.kite.core.SessionInfo
import io.github.wenshiqi0.kite.core.SessionSortOrder
import io.github.wenshiqi0.kite.core.SkillDraftInfo
import io.github.wenshiqi0.kite.core.SubagentInfo
import io.github.wenshiqi0.kite.core.TerminalBackendKind
import io.github.wenshiqi0.kite.core.UsageStatus
import io.github.wenshiqi0.kite.core.UsageUnavailable
import io.github.wenshiqi0.kite.core.WorktreeInfo
import io.github.wenshiqi0.kite.core.WorktreeRepoInfo
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

/** Unit tests enforcing docs/spec/client-interaction.md §1.4, §2, §3, §4.3/4.5, §5. */
class ClientInteractionSpecTest {
    private fun richSession(
        id: String = "sess-9f8e7d6c",
        status: String = "saved",
        archived: Boolean = false,
        title: String = "Fix turn rail overlap",
        preview: String = "Updated trailing gutter geometry",
        delegatedChild: Boolean = false,
        unreadCount: UInt = 0u,
    ): SessionInfo = SessionInfo(
        id = id,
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
            SubagentInfo("sub-1", id, "Verifier", "Check layout", "working", 1_700_000_000_000L),
        ),
        subagentsError = false,
        delegatedChild = delegatedChild,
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
        unreadCount = unreadCount,
    )

    private fun minimalCoreSnapshot(
        hostConnections: List<HostConnectionInfo>,
        selectedHost: String? = null,
        selectedSession: String? = null,
        unreadTotal: UInt = 0u,
    ): CoreSnapshot = CoreSnapshot(
        notificationRevision = 1uL,
        notificationProblem = null,
        pendingActions = emptyList(),
        pendingActionCount = 0u,
        unreadTotal = unreadTotal,
        controlRoom = ControlRoomSummaryInfo(
            connectedHosts = hostConnections.count { it.connection == ConnectionStatus.CONNECTED }.toUInt(),
            totalHosts = hostConnections.size.toUInt(),
            workingSessions = 0u,
            blockedSessions = 0u,
            pendingActionCount = 0u,
            unreadCount = unreadTotal,
            recommendedHostId = null,
            hosts = emptyList(),
        ),
        revision = 1uL,
        initialized = true,
        deviceKey = null,
        deviceId = "dev-1",
        hosts = hostConnections.map { HostRecord(it.hostId, "${it.hostId}.local", 22u, "dev", null, null, 47989u) },
        hostConnections = hostConnections,
        workspaceSessionOrder = emptyList(),
        workspaceSessionSort = SessionSortOrder.NEWEST,
        sessionSort = SessionSortOrder.NEWEST,
        selectedHost = selectedHost,
        connection = ConnectionStatus.CONNECTED,
        connectionStep = ConnectionStep.READY,
        pendingHostKey = null,
        terminalBackend = TerminalBackendKind.HERDR_CORE,
        terminalVersion = null,
        terminalPath = null,
        capability = null,
        hostKeyFingerprint = null,
        hostResources = null,
        agents = emptyList(),
        providers = emptyList(),
        selectedAgent = null,
        sessions = hostConnections.firstOrNull { it.hostId == selectedHost }?.sessions.orEmpty(),
        selectedSession = selectedSession,
        agentOutput = "",
        conversationContext = "",
        conversationCount = 0uL,
        conversationRevision = 0uL,
        conversationAvailable = true,
        history = HistoryInfo(
            hasOlder = false,
            loading = false,
            complete = true,
            failed = false,
            waiting = false,
            details = "",
        ),
        composer = ComposerInfo(
            ready = true,
            loading = false,
            details = "",
            models = emptyList(),
            model = "",
            effort = "",
            uploads = emptyList(),
            usage = AccountUsageInfo(
                status = UsageStatus.NOT_LOADED,
                unavailable = UsageUnavailable.NONE,
                loading = false,
                stale = false,
                plan = null,
                buckets = emptyList(),
                ordinaryUsageAllowed = null,
                resetCredits = null,
                updatedMs = null,
            ),
            skills = SkillDraftInfo(
                available = emptyList(),
                selected = emptyList(),
                loaded = true,
                loading = false,
                details = "",
            ),
            settings = emptyList(),
        ),
        approval = null,
        question = null,
        responsePhase = ResponsePhase.IDLE,
        activeTool = null,
        turnIntent = null,
        agentPause = AgentPauseStatus.RUNNING,
        desktop = DesktopInfo(
            status = DesktopStatus.IDLE,
            pin = null,
            pairingName = null,
            stage = 0,
            receivedFrames = 0uL,
            renderedFrames = 0uL,
            takeover = false,
            width = 0u,
            height = 0u,
            sourceWidth = 0u,
            sourceHeight = 0u,
            fps = 0u,
        ),
        failure = null,
    )

    @Test
    fun sessionRowPresentationEmitsNoBannedMetadata() {
        val session = richSession(status = "done")
        val row = buildSessionRowPresentation(session, SessionStatus.Completed, unreadCount = 0)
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

        // U6: "待处理" = Approval (Attention) + Question only; Paused & Failed are status indicators only.
        for (pending in listOf(SessionStatus.Question, SessionStatus.Attention)) {
            assertTrue("$pending belongs in PENDING", sessionMatchesFilter(pending, SessionListFilter.PENDING))
        }
        for (notPending in listOf(SessionStatus.Paused, SessionStatus.Failed, SessionStatus.Running, SessionStatus.Idle, SessionStatus.Completed)) {
            assertFalse("$notPending must NOT belong in PENDING (U6)", sessionMatchesFilter(notPending, SessionListFilter.PENDING))
        }

        // §2.3 fixed row action order with unread > 0: 标为已读 / 重命名… / 交接到… | 归档, 删除…
        val unreadItems = buildSessionRowMenuItems(unreadCount = 3, includeHandoff = true, archived = false)
        assertEquals(
            listOf(
                SessionRowMenuAction.MARK_READ,
                SessionRowMenuAction.RENAME,
                SessionRowMenuAction.HANDOFF,
                SessionRowMenuAction.ARCHIVE_OR_RESTORE,
                SessionRowMenuAction.DELETE,
            ),
            unreadItems.map { it.action },
        )
        assertEquals(listOf(0, 0, 0, 1, 1), unreadItems.map { it.groupIndex })
        assertTrue(unreadItems.last().destructive)

        // When unread == 0, 标为已读 is omitted and order starts with 重命名…
        val readItems = buildSessionRowMenuItems(unreadCount = 0, includeHandoff = true, archived = false)
        assertEquals(
            listOf(
                SessionRowMenuAction.RENAME,
                SessionRowMenuAction.HANDOFF,
                SessionRowMenuAction.ARCHIVE_OR_RESTORE,
                SessionRowMenuAction.DELETE,
            ),
            readItems.map { it.action },
        )
        assertEquals(listOf(0, 0, 1, 1), readItems.map { it.groupIndex })

        // Archived row without handoff keeps MARK_READ (if unread > 0), RENAME, ARCHIVE_OR_RESTORE, DELETE.
        val archivedItems = buildSessionRowMenuItems(unreadCount = 1, includeHandoff = false, archived = true)
        assertEquals(
            listOf(
                SessionRowMenuAction.MARK_READ,
                SessionRowMenuAction.RENAME,
                SessionRowMenuAction.ARCHIVE_OR_RESTORE,
                SessionRowMenuAction.DELETE,
            ),
            archivedItems.map { it.action },
        )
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

    @Test
    fun sessionRowHostGateFormattingAndWidthCapMatchSpecSection22() {
        fun conn(hostId: String, sessions: List<SessionInfo>, connected: Boolean = true) = HostConnectionInfo(
            hostId = hostId,
            connection = if (connected) ConnectionStatus.CONNECTED else ConnectionStatus.DISCONNECTED,
            terminalBackend = TerminalBackendKind.HERDR_CORE,
            resources = null,
            sessions = sessions,
            selectedSession = null,
            providers = emptyList(),
            sessionSort = SessionSortOrder.NEWEST,
        )

        val activeA = richSession(status = "idle", archived = false)
        val activeB = richSession(status = "working", archived = false)
        val archivedB = richSession(status = "done", archived = true)

        // Gate < 2: empty, 1 host, or second host has ONLY archived sessions -> hidden.
        assertEquals(0, countHostsWithActiveSessions(emptyList()))
        assertFalse(shouldShowSessionRowHost(emptyList()))
        assertEquals(1, countHostsWithActiveSessions(listOf(conn("h1", listOf(activeA)))))
        assertFalse(shouldShowSessionRowHost(listOf(conn("h1", listOf(activeA)))))
        assertEquals(
            1,
            countHostsWithActiveSessions(listOf(conn("h1", listOf(activeA)), conn("h2", listOf(archivedB)))),
        )
        assertFalse(shouldShowSessionRowHost(listOf(conn("h1", listOf(activeA)), conn("h2", listOf(archivedB)))))

        // Gate >= 2: 2 distinct hosts with non-archived sessions (even if one is disconnected) -> shown.
        assertEquals(
            2,
            countHostsWithActiveSessions(listOf(conn("h1", listOf(activeA)), conn("h2", listOf(activeB), connected = false))),
        )
        assertTrue(shouldShowSessionRowHost(listOf(conn("h1", listOf(activeA)), conn("h2", listOf(activeB), connected = false))))

        // Formatting: alias first, domain suffix stripped, never IP / port / user / SSH target.
        assertEquals("Studio Mini", formatSessionRowHostLabel("wenshiqideMac-mini.local", alias = "Studio Mini"))
        assertEquals("GPU Box 2", formatSessionRowHostLabel("100.78.81.1", alias = "GPU Box 2"))
        assertEquals("wen-mini", formatSessionRowHostLabel("100.78.81.1", alias = "wen-mini.ts.net"))
        assertEquals("wenshiqideMac-mini", formatSessionRowHostLabel("wenshiqideMac-mini.local"))
        assertEquals("wen-h255", formatSessionRowHostLabel("wen-h255.tail1234.ts.net"))
        assertEquals("wen-mini", formatSessionRowHostLabel("dev@wen-mini.local:2222"))
        assertEquals("wen-mini", formatSessionRowHostLabel("ssh://dev@wen-mini.local:22"))

        // Multi-word aliases with embedded IPv4 (including quoted & full-width/CJK punctuation, B-5),
        // IPv6, ports, or forbidden target chars are rejected (falling back to hostname or null).
        assertEquals("Studio Box", formatSessionRowHostLabel("studio.local", alias = "Studio Box"))
        assertEquals("Mac Studio 2", formatSessionRowHostLabel("10.0.0.1", alias = "Mac Studio 2"))
        assertEquals("研发主机（主力）", formatSessionRowHostLabel("10.0.0.1", alias = "研发主机（主力）"))
        assertEquals("主机：北京", formatSessionRowHostLabel("10.0.0.1", alias = "主机：北京"))
        assertEquals("Work: Dev", formatSessionRowHostLabel("10.0.0.1", alias = "Work: Dev"))
        assertEquals("Build-Box v2.0", formatSessionRowHostLabel("10.0.0.1", alias = "Build-Box v2.0"))
        assertEquals("研发主机：2号", formatSessionRowHostLabel("10.0.0.1", alias = "研发主机：2号"))
        assertEquals("wen-h255", formatSessionRowHostLabel("wen-h255.local", alias = "Lab 192.168.1.42:2222"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "A （10.0.0.1）"))
        assertNull(formatSessionRowHostLabel("10.0.0.1", alias = "A （10.0.0.1）"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "A（10．0．0．1）"))
        assertNull(formatSessionRowHostLabel("10.0.0.1", alias = "A（10．0．0．1）"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "A（10.0．0.1）"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "A（１０．０．０．１）"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "服务器（IP：10.0.0.1:22）"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "IP:10.0.0.1:22"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "服务器（IP：2001:0db8:0000:0000:0000:ff00:0042:8329）"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "主机：192.168.1.2"))
        assertNull(formatSessionRowHostLabel("192.168.1.2", alias = "主机：192.168.1.2"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "节点（[fe80::1]）"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "节点（[fe80::1]:22）"))
        assertNull(formatSessionRowHostLabel("fe80::1", alias = "节点（[fe80::1]）"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "foo（user@10.0.0.1）"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "foo（user＠10.0.0.1）"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "prod-10.0.0.1"))
        assertNull(formatSessionRowHostLabel("10.0.0.1", alias = "foo（user@10.0.0.1）"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "主机【10.0.0.1】"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "节点「2001:db8::1」"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "主机、192.168.1.2"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "studio：2222"))
        assertEquals("studio", formatSessionRowHostLabel("studio.local", alias = "主机（ssh dev@box）"))
        assertNull(formatSessionRowHostLabel("192.168.1.42", alias = "Lab 192.168.1.42:2222"))
        assertNull(formatSessionRowHostLabel("192.168.1.42", alias = "Lab 192.168.1.42"))
        assertNull(formatSessionRowHostLabel("192.168.1.42", alias = "Lab \"192.168.1.42\""))
        assertNull(formatSessionRowHostLabel("192.168.1.42", alias = "Lab '192.168.1.42'"))
        assertNull(formatSessionRowHostLabel("192.168.1.42", alias = "Lab `192.168.1.42`"))
        assertNull(formatSessionRowHostLabel("192.168.1.42", alias = "dev@box host"))
        assertNull(formatSessionRowHostLabel("192.168.1.42", alias = "Box [fe80::1]"))
        assertNull(formatSessionRowHostLabel("192.168.1.42", alias = "host/path"))
        assertNull(formatSessionRowHostLabel("192.168.1.42", alias = "host\\share"))
        assertNull(formatSessionRowHostLabel("192.168.1.42", alias = "wen-mini:22"))

        // IP-only or SSH-command targets omit the label cleanly.
        assertNull(formatSessionRowHostLabel("100.78.81.1"))
        assertNull(formatSessionRowHostLabel("192.168.1.42:22"))
        assertNull(formatSessionRowHostLabel("dev@100.78.81.1:22"))
        assertNull(formatSessionRowHostLabel("2001:db8::1"))
        assertNull(formatSessionRowHostLabel("[fe80::1]:22"))
        assertNull(formatSessionRowHostLabel("fe80::1%en0"))
        assertNull(formatSessionRowHostLabel("100.78.81.1", alias = "100.78.81.1"))
        assertNull(formatSessionRowHostLabel("ssh -p 22 dev@100.78.81.1"))
        assertNull(formatSessionRowHostLabel("   "))

        // Width cap: min(96, 0.3 * textColumnWidth).
        assertEquals(67.8f, sessionRowHostMaxWidthDp(226f), 0.05f) // 310dp Android drawer -> 226dp text col
        assertEquals(96f, sessionRowHostMaxWidthDp(370f), 0.05f)   // wide sidebar capped at 96
        assertEquals(54.6f, sessionRowHostMaxWidthDp(182f), 0.05f) // narrow sidebar -> 0.3 * 182
        assertEquals(0f, sessionRowHostMaxWidthDp(0f), 0.001f)
    }

    @Test
    fun unreadSsotParityEnforcesTopBarEqualsSumOfRowBadgesAcrossVisibilityAndFilters() {
        assertEquals("", formatUnreadCountBadge(-1))
        assertEquals("", formatUnreadCountBadge(0))
        assertEquals("1", formatUnreadCountBadge(1))
        assertEquals("9", formatUnreadCountBadge(9))
        assertEquals("99", formatUnreadCountBadge(99))
        assertEquals("99+", formatUnreadCountBadge(100))
        assertEquals("99+", formatUnreadCountBadge(250))

        // Active visible sessions + archived + delegated child (Rust SSoT already excludes archived/child/deleted/removed hosts).
        val s1Selected = richSession(id = "s1", status = "working", unreadCount = 2u)
        val s2Other = richSession(id = "s2", status = "done", unreadCount = 3u)
        val s3Archived = richSession(id = "s3", status = "done", archived = true, unreadCount = 0u)
        val s4Child = richSession(id = "s4", status = "done", delegatedChild = true, unreadCount = 0u)
        val s5OtherHost = richSession(id = "s1", status = "failed", unreadCount = 1u)

        fun conn(hostId: String, sessions: List<SessionInfo>) = HostConnectionInfo(
            hostId = hostId,
            connection = ConnectionStatus.CONNECTED,
            terminalBackend = TerminalBackendKind.HERDR_CORE,
            resources = null,
            sessions = sessions,
            selectedSession = null,
            providers = emptyList(),
            sessionSort = SessionSortOrder.NEWEST,
        )

        val snapshot = minimalCoreSnapshot(
            hostConnections = listOf(
                conn("h1", listOf(s1Selected, s2Other, s3Archived, s4Child)),
                conn("h2", listOf(s5OtherHost)),
            ),
            selectedHost = "h1",
            selectedSession = "s1",
            unreadTotal = 6u, // 2 + 3 + 1
        )

        val defaultUnfilteredActive = listOf(
            "h1" to s1Selected,
            "h1" to s2Other,
            "h2" to s5OtherHost,
        )

        // Case 1: Actively viewing conversation (drawer closed, foreground) -> selected row suppressed (U4).
        val topBarWhileViewing = computeTopBarDrawerUnreadCount(snapshot, isViewingConversation = true)
        val rowSumWhileViewing = defaultUnfilteredActive.sumOf { (hostId, session) ->
            sessionRowUnreadCount(
                session = session,
                isSelected = hostId == snapshot.selectedHost && session.id == snapshot.selectedSession,
                isViewingConversation = true,
            )
        }
        assertEquals(4, topBarWhileViewing)
        assertEquals("Top-left badge MUST equal exact sum of row badges while viewing (U2/U3)", rowSumWhileViewing, topBarWhileViewing)
        assertEquals(0, sessionRowUnreadCount(s1Selected, isSelected = true, isViewingConversation = true))
        // Same session ID on h2 is NOT selected so keeps its badge.
        assertEquals(1, sessionRowUnreadCount(s5OtherHost, isSelected = false, isViewingConversation = true))

        // Case 2: Drawer open / Inbox open / app backgrounded (`isViewingConversation = false`) ->
        // selected row keeps its badge (U4) and top-left badge still equals exact row sum!
        val topBarWhileNotViewing = computeTopBarDrawerUnreadCount(snapshot, isViewingConversation = false)
        val rowSumWhileNotViewing = defaultUnfilteredActive.sumOf { (hostId, session) ->
            sessionRowUnreadCount(
                session = session,
                isSelected = hostId == snapshot.selectedHost && session.id == snapshot.selectedSession,
                isViewingConversation = false,
            )
        }
        assertEquals(6, topBarWhileNotViewing)
        assertEquals("Selected-but-not-visible session keeps badge so row sum == unreadTotal (U4)", rowSumWhileNotViewing, topBarWhileNotViewing)
        assertEquals(2, sessionRowUnreadCount(s1Selected, isSelected = true, isViewingConversation = false))

        // Case 3: Filters / search do not change computeTopBarDrawerUnreadCount (it depends only on snapshot & visibility).
        assertEquals(4, computeTopBarDrawerUnreadCount(snapshot, isViewingConversation = true))
        assertEquals(0, computeTopBarDrawerUnreadCount(null, isViewingConversation = true))

        // Case 4: Clamped >= 0 even if transient snapshot reports visible unread > unreadTotal.
        val transientSnapshot = snapshot.copy(unreadTotal = 1u)
        assertEquals(0, computeTopBarDrawerUnreadCount(transientSnapshot, isViewingConversation = true))

        // Presentation model formats unread count label cleanly.
        val row = buildSessionRowPresentation(richSession(status = "failed", unreadCount = 120u), SessionStatus.Failed, unreadCount = 120, hostLabel = "wen-mini")
        assertEquals(120, row.unreadCount)
        assertEquals("99+", row.unreadBadgeLabel)
        assertEquals(SessionDotTone.ERROR, row.status.dotTone)
        assertEquals("wen-mini", row.hostLabel)
    }

    @Test
    fun openMarkingReadFirstAndOptimisticRollbackPreventStuckUnreadOrStaleClears() = runBlocking {
        val nav = SessionOpenCoordinator()
        val events = mutableListOf<String>()

        // 1. Opening calls markReadAction BEFORE openAction and returns true when not superseded.
        val okToken = nav.beginNavigation()
        val ok = nav.openMarkingReadFirst(
            token = okToken,
            targetHostId = "h1",
            targetSessionId = "s1",
            markReadAction = { h, s -> events.add("markRead:$h/$s") },
            openAction = { events.add("open:h1/s1") },
        )
        assertTrue(ok)
        assertEquals(listOf("markRead:h1/s1", "open:h1/s1"), events)

        // 2. Failed open (e.g. deleted/orphaned session) STILL marked read first independently of open succeeding!
        events.clear()
        val failToken = nav.beginNavigation()
        var threw = false
        try {
            nav.openMarkingReadFirst(
                token = failToken,
                targetHostId = "h1",
                targetSessionId = "s-missing",
                markReadAction = { h, s -> events.add("markRead:$h/$s") },
                openAction = {
                    events.add("open-failed")
                    throw IllegalStateException("session not found")
                },
            )
        } catch (_: IllegalStateException) {
            threw = true
        }
        assertTrue(threw)
        assertEquals(listOf("markRead:h1/s-missing", "open-failed"), events)

        // 3. Transient mark-read error must not block opening the session.
        events.clear()
        val bestEffortToken = nav.beginNavigation()
        val opened = nav.openMarkingReadFirst(
            token = bestEffortToken,
            targetHostId = "h1",
            targetSessionId = "s2",
            markReadAction = { _, _ ->
                events.add("markRead-failed")
                throw RuntimeException("transient rpc error")
            },
            openAction = { events.add("open:h1/s2") },
        )
        assertTrue(opened)
        assertEquals(listOf("markRead-failed", "open:h1/s2"), events)

        // 4. Superseded token before starting does nothing; superseded during open returns false.
        events.clear()
        val staleToken = nav.beginNavigation()
        nav.beginNavigation()
        val skipped = nav.openMarkingReadFirst(
            token = staleToken,
            targetHostId = "h1",
            targetSessionId = "s-stale",
            markReadAction = { h, s -> events.add("markRead:$h/$s") },
            openAction = { events.add("open:h1/s-stale") },
        )
        assertFalse(skipped)
        assertTrue(events.isEmpty())

        val racingToken = nav.beginNavigation()
        val superseded = nav.openMarkingReadFirst(
            token = racingToken,
            targetHostId = "h1",
            targetSessionId = "s-race",
            markReadAction = { h, s -> events.add("markRead:$h/$s") },
            openAction = {
                events.add("open:h1/s-race")
                nav.beginNavigation()
            },
        )
        assertFalse(superseded)
        assertEquals(listOf("markRead:h1/s-race", "open:h1/s-race"), events)

        // Optimistic unread update rollback: restores Core truth on write failure, preserves newer live notices on cancellation.
        val initial = listOf(
            AgentNoticeInfo("n1", "h1", "s1", "Reply", AgentNoticeKind.COMPLETED, 100L, read = false, alerted = true),
        )
        var inbox = initial
        val resyncedFromCore = listOf(
            AgentNoticeInfo("n1", "h1", "s1", "Reply", AgentNoticeKind.COMPLETED, 100L, read = false, alerted = true),
            AgentNoticeInfo("n2", "h1", "s1", "Reply 2", AgentNoticeKind.COMPLETED, 110L, read = false, alerted = true),
        )
        var rollbackThrew = false
        try {
            applyOptimisticNoticeUpdateWithRollback(
                readCurrent = { inbox },
                writeCurrent = { inbox = it },
                optimisticTransform = { list -> list.map { it.copy(read = true) } },
                commitToCore = { throw RuntimeException("core write failed") },
                resyncFromCore = { resyncedFromCore },
            )
        } catch (_: RuntimeException) {
            rollbackThrew = true
        }
        assertTrue(rollbackThrew)
        assertEquals(resyncedFromCore, inbox)

        // Cancellation re-syncs from Core under NonCancellable instead of overwriting live notices with stale `previous`.
        inbox = initial
        var cancelThrew = false
        try {
            applyOptimisticNoticeUpdateWithRollback(
                readCurrent = { inbox },
                writeCurrent = { inbox = it },
                optimisticTransform = { list -> list.map { it.copy(read = true) } },
                commitToCore = { throw CancellationException("cancelled mid-write") },
                resyncFromCore = { resyncedFromCore },
            )
        } catch (_: CancellationException) {
            cancelThrew = true
        }
        assertTrue(cancelThrew)
        assertEquals("Cancellation must resync live notices from Core", resyncedFromCore, inbox)

        // If a newer live refresh updates inbox WHILE resyncFromCore() is suspended (even if resync succeeds),
        // the `readCurrent() == optimistic` guard prevents overwriting newer live state with stale resync data.
        inbox = initial
        val newerLive = listOf(
            AgentNoticeInfo("n1", "h1", "s1", "Reply", AgentNoticeKind.COMPLETED, 100L, read = true, alerted = true),
            AgentNoticeInfo("n3", "h2", "s2", "Fresh notice", AgentNoticeKind.COMPLETED, 150L, read = false, alerted = true),
        )
        cancelThrew = false
        try {
            applyOptimisticNoticeUpdateWithRollback(
                readCurrent = { inbox },
                writeCurrent = { inbox = it },
                optimisticTransform = { list -> list.map { it.copy(read = true) } },
                commitToCore = { throw CancellationException("cancelled mid-write") },
                resyncFromCore = {
                    inbox = newerLive // Newer live refresh arrived while resyncFromCore() was suspended
                    resyncedFromCore
                },
            )
        } catch (_: CancellationException) {
            cancelThrew = true
        }
        assertTrue(cancelThrew)
        assertEquals("Successful resync on cancellation must not overwrite newer live notices", newerLive, inbox)

        // When both Core write and Core resync fail and no newer refresh arrived, restores pre-mutation snapshot.
        inbox = initial
        var doubleFailThrew = false
        try {
            applyOptimisticNoticeUpdateWithRollback(
                readCurrent = { inbox },
                writeCurrent = { inbox = it },
                optimisticTransform = { list -> list.map { it.copy(read = true) } },
                commitToCore = { throw RuntimeException("core write failed") },
                resyncFromCore = { throw RuntimeException("core resync failed") },
            )
        } catch (_: RuntimeException) {
            doubleFailThrew = true
        }
        assertTrue(doubleFailThrew)
        assertEquals(initial, inbox)
        assertFalse(inbox.single().read)
    }

    @Test
    fun validateSessionRenameTitleRejectsBlankAndTrimsInput() {
        assertNull(validateSessionRenameTitle(""))
        assertNull(validateSessionRenameTitle("   \t\n  "))
        assertEquals("修复未读数统计", validateSessionRenameTitle("  修复未读数统计 \n "))
        assertEquals("Release v8", validateSessionRenameTitle("Release v8"))
    }
}
