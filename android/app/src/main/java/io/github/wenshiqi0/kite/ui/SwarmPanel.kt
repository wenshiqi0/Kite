package io.github.wenshiqi0.kite.ui

import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.SubagentInspectionInfo
import io.github.wenshiqi0.kite.core.SwarmAlertInfo
import io.github.wenshiqi0.kite.core.SwarmMemberInfo
import io.github.wenshiqi0.kite.core.SwarmMessageInfo
import io.github.wenshiqi0.kite.core.SwarmSnapshotInfo
import io.github.wenshiqi0.kite.core.SwarmStatusInfo
import io.github.wenshiqi0.kite.core.SwarmTaskInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.abs

internal enum class SwarmTab { Overview, Board, Members }

private val SEQ_CITATION_RE = Regex("""(?:^|[\s(\[，。；：])#(\d{1,6})(?=\b|$)""")

internal fun extractSeqCitations(text: String, maxSeq: Int): List<Int> {
    if (maxSeq <= 0) return emptyList()
    val out = LinkedHashSet<Int>()
    for (match in SEQ_CITATION_RE.findAll(text)) {
        val seq = match.groupValues[1].toIntOrNull() ?: continue
        if (seq in 1..maxSeq) out.add(seq)
        if (out.size >= 8) break
    }
    return out.toList()
}

internal fun filterSwarmMessages(
    messages: List<SwarmMessageInfo>,
    query: String,
    memberFilter: String?,
    channelFilter: String?,
): List<SwarmMessageInfo> {
    val q = query.trim().lowercase()
    return messages.filter { msg ->
        if (channelFilter != null && msg.channel != channelFilter) return@filter false
        if (memberFilter != null && msg.agent != memberFilter && memberFilter !in msg.mentions && !msg.isBroadcast) {
            return@filter false
        }
        if (q.isNotEmpty()) {
            val hay = "${msg.agent} ${msg.text} #${msg.seq} ${msg.mentions.joinToString(" ")}".lowercase()
            if (!hay.contains(q)) return@filter false
        }
        true
    }
}

internal fun shouldGroupBoardMessages(prev: SwarmMessageInfo?, cur: SwarmMessageInfo): Boolean {
    if (prev == null || prev.isControl || cur.isControl) return false
    if (prev.agent != cur.agent || prev.channel != cur.channel) return false
    if (prev.mentions != cur.mentions || prev.isBroadcast != cur.isBroadcast) return false
    if (prev.timeMs <= 0L || cur.timeMs <= 0L) return false
    return abs(cur.timeMs - prev.timeMs) <= 10 * 60 * 1000L
}

internal fun mergeEarlierSwarmMessages(
    current: SwarmSnapshotInfo,
    olderPage: SwarmSnapshotInfo,
): SwarmSnapshotInfo {
    if (olderPage.messages.isEmpty() || current.messages.isEmpty()) return current
    val currentOffset = current.messagesOffset.toLong()
    val olderOffset = olderPage.messagesOffset.toLong()
    if (olderOffset >= currentOffset) return current
    val olderEnd = olderOffset + olderPage.messages.size.toLong()
    // Disjoint windows (e.g., a burst larger than one page between polls) must not be
    // stitched together across a missing middle range; keep the contiguous tail so
    // "Load earlier" paginates through every intermediate message without loss.
    if (olderEnd < currentOffset) return current

    val prefixCount = (currentOffset - olderOffset).toInt()
    val prefix = olderPage.messages.take(prefixCount)
    if (prefix.isEmpty()) return current

    if (prefix.last().seq < current.messages.first().seq) {
        val merged = ArrayList<SwarmMessageInfo>(prefix.size + current.messages.size)
        merged.addAll(prefix)
        merged.addAll(current.messages)
        val mergedEnd = olderPage.messagesOffset + merged.size.toUInt()
        return current.copy(
            messages = merged,
            messagesOffset = olderPage.messagesOffset,
            totalMessages = maxOf(current.totalMessages, mergedEnd),
        )
    }

    val bySeq = LinkedHashMap<UInt, SwarmMessageInfo>(olderPage.messages.size + current.messages.size)
    for (m in olderPage.messages) bySeq[m.seq] = m
    for (m in current.messages) bySeq[m.seq] = m
    val merged = bySeq.values.sortedBy { it.seq }
    val expectedSize = (currentOffset + current.messages.size.toLong() - olderOffset).toInt()
    if (merged.size != expectedSize) return current
    val mergedEnd = olderPage.messagesOffset + merged.size.toUInt()
    return current.copy(
        messages = merged,
        messagesOffset = olderPage.messagesOffset,
        totalMessages = maxOf(current.totalMessages, mergedEnd),
    )
}

@Composable
internal fun AntigravitySwarmPanel(
    snapshot: SwarmSnapshotInfo?,
    connected: Boolean,
    loading: Boolean,
    loadingEarlier: Boolean,
    error: String?,
    splitMode: Boolean,
    onClose: () -> Unit,
    onRefresh: () -> Unit,
    onLoadEarlier: () -> Unit,
    onInspectMember: (SwarmMemberInfo) -> Unit,
    modifier: Modifier = Modifier,
) {
    var selectedTab by remember(snapshot?.swarmId) { mutableStateOf(SwarmTab.Overview) }
    var jumpToSeq by remember { mutableStateOf<Int?>(null) }
    val memberByName = remember(snapshot) { snapshot?.members?.associateBy { it.name }.orEmpty() }

    Column(
        modifier = modifier
            .fillMaxSize()
            .background(KiteColors.Surface)
            .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Bottom)),
    ) {
        SwarmPanelHeader(
            snapshot = snapshot,
            loading = loading,
            error = error,
            splitMode = splitMode,
            onClose = onClose,
            onRefresh = onRefresh,
        )

        if (!connected) {
            SwarmCenteredState(
                title = stringResource(R.string.swarm_panel_title),
                body = stringResource(R.string.swarm_disconnected_hint),
                watching = false,
                splitMode = splitMode,
                onBack = onClose,
            )
            return@Column
        }

        if (snapshot == null) {
            if (error != null) {
                SwarmCenteredState(
                    title = stringResource(R.string.swarm_load_failed_title),
                    body = error,
                    watching = false,
                    splitMode = splitMode,
                    onBack = onClose,
                    primaryActionLabel = stringResource(R.string.retry),
                    onPrimaryAction = onRefresh,
                    primaryActionEnabled = !loading,
                )
            } else if (loading) {
                Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        SwarmBeeSprite("coordinator", BeeVisualState.Working, width = 48.dp)
                        CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp, color = KiteColors.Running)
                    }
                }
            } else {
                SwarmCenteredState(
                    title = stringResource(R.string.swarm_panel_title),
                    body = stringResource(R.string.swarm_empty_watching),
                    watching = false,
                    splitMode = splitMode,
                    onBack = onClose,
                    primaryActionLabel = stringResource(R.string.retry),
                    onPrimaryAction = onRefresh,
                    primaryActionEnabled = true,
                )
            }
            return@Column
        }

        when (snapshot.status) {
            SwarmStatusInfo.UNAVAILABLE -> {
                SwarmCenteredState(
                    title = stringResource(R.string.swarm_unavailable_title),
                    body = stringResource(R.string.swarm_unavailable_body),
                    watching = false,
                    splitMode = splitMode,
                    onBack = onClose,
                )
                return@Column
            }
            SwarmStatusInfo.EMPTY -> {
                if (error != null) {
                    Text(
                        text = error,
                        color = KiteColors.Warning,
                        fontSize = 11.sp,
                        modifier = Modifier
                            .fillMaxWidth()
                            .background(KiteColors.WarningSurface)
                            .padding(horizontal = 12.dp, vertical = 6.dp),
                    )
                }
                SwarmCenteredState(
                    title = stringResource(R.string.swarm_empty_title),
                    body = stringResource(R.string.swarm_empty_body),
                    watching = error == null,
                    splitMode = splitMode,
                    onBack = onClose,
                )
                return@Column
            }
            SwarmStatusInfo.READY, SwarmStatusInfo.UNCHANGED -> {
                if (error != null) {
                    Text(
                        text = error,
                        color = KiteColors.Warning,
                        fontSize = 11.sp,
                        modifier = Modifier
                            .fillMaxWidth()
                            .background(KiteColors.WarningSurface)
                            .padding(horizontal = 12.dp, vertical = 6.dp),
                    )
                }
                SwarmTabRow(
                    selected = selectedTab,
                    alertCount = snapshot.alerts.size,
                    messageCount = snapshot.totalMessages.toInt(),
                    memberCount = snapshot.members.count { !it.systemRole && !it.killed },
                    onSelect = { selectedTab = it },
                )
                when (selectedTab) {
                    SwarmTab.Overview -> SwarmOverviewTab(
                        snapshot = snapshot,
                        onInspectMember = { name -> memberByName[name]?.let(onInspectMember) },
                        onJumpToPost = { seq ->
                            jumpToSeq = seq
                            selectedTab = SwarmTab.Board
                        },
                        modifier = Modifier.weight(1f),
                    )
                    SwarmTab.Board -> SwarmBoardTab(
                        snapshot = snapshot,
                        loadingEarlier = loadingEarlier,
                        jumpToSeq = jumpToSeq,
                        onJumpHandled = { jumpToSeq = null },
                        onLoadEarlier = onLoadEarlier,
                        onInspectMember = { name -> memberByName[name]?.let(onInspectMember) },
                        modifier = Modifier.weight(1f),
                    )
                    SwarmTab.Members -> SwarmMembersTab(
                        snapshot = snapshot,
                        onInspectMember = onInspectMember,
                        modifier = Modifier.weight(1f),
                    )
                }
            }
        }
    }
}

@Composable
private fun SwarmPanelHeader(
    snapshot: SwarmSnapshotInfo?,
    loading: Boolean,
    error: String?,
    splitMode: Boolean,
    onClose: () -> Unit,
    onRefresh: () -> Unit,
) {
    val readySnap = snapshot?.takeIf { it.status == SwarmStatusInfo.READY }
    val ready = readySnap != null
    val active = readySnap?.counts?.active?.toInt() ?: 0
    val waiting = readySnap?.counts?.waiting?.toInt() ?: 0
    val killed = readySnap?.counts?.killed?.toInt() ?: 0
    val finished = readySnap?.finished == true

    val meta = if (readySnap != null) {
        val countsText = if (killed > 0) {
            stringResource(R.string.swarm_meta_counts_with_killed, active, waiting, killed)
        } else {
            stringResource(R.string.swarm_meta_counts, active, waiting)
        }
        buildString {
            append(countsText)
            if (readySnap.currentMember.isNotBlank()) {
                append(" · ")
                append(stringResource(R.string.swarm_meta_you, readySnap.currentMember))
            }
        }
    } else null
    SwarmHeader(
        title = readySnap?.title?.takeIf { it.isNotBlank() } ?: stringResource(R.string.swarm_panel_title),
        meta = meta,
        working = ready && active > 0 && !finished,
        splitMode = splitMode,
        onClose = onClose,
        loading = loading,
        onRefresh = onRefresh,
    ) {
        SwarmLiveBadge(ready = ready, finished = finished, failed = snapshot == null && error != null)
    }
}

@Composable
internal fun SwarmHeader(
    title: String,
    meta: String?,
    working: Boolean,
    splitMode: Boolean,
    onClose: () -> Unit,
    loading: Boolean = false,
    onRefresh: (() -> Unit)? = null,
    collapseLabel: Int = R.string.swarm_collapse_panel,
    icon: @Composable () -> Unit = {
        SwarmBeeSprite(
            name = "coordinator",
            state = if (working) BeeVisualState.Working else BeeVisualState.Waiting,
            width = 28.dp,
        )
    },
    badge: @Composable () -> Unit = {},
) {
    val closeDesc = stringResource(if (splitMode) collapseLabel else R.string.swarm_close_panel)
    val refreshDesc = stringResource(R.string.swarm_refresh)
    Column(Modifier.fillMaxWidth().background(KiteColors.Surface)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .height(48.dp)
                .padding(horizontal = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            IconButton(
                onClick = onClose,
                modifier = Modifier.semantics { contentDescription = closeDesc },
            ) {
                ProductIcon(if (splitMode) Mark.Close else Mark.Back, KiteColors.Muted)
            }
            icon()
            Spacer(Modifier.width(8.dp))
            Column(Modifier.weight(1f)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(
                        text = title,
                        fontSize = 15.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = KiteColors.Text,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    badge()
                }
                if (meta != null) {
                    Text(
                        text = meta,
                        fontSize = 11.sp,
                        color = KiteColors.Muted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            if (loading) {
                CircularProgressIndicator(
                    modifier = Modifier.padding(horizontal = 12.dp).size(16.dp),
                    strokeWidth = 1.8.dp,
                    color = KiteColors.Running,
                )
            } else if (onRefresh != null) {
                IconButton(
                    onClick = onRefresh,
                    modifier = Modifier.semantics { contentDescription = refreshDesc },
                ) {
                    ProductIcon(Mark.Rotate, KiteColors.Muted, Modifier.size(18.dp))
                }
            }
        }
        HorizontalDivider(color = KiteColors.Line, thickness = 0.5.dp)
    }
}

@Composable
private fun SwarmLiveBadge(ready: Boolean, finished: Boolean, failed: Boolean = false) {
    val (dotColor, textRes) = when {
        failed -> KiteColors.Error to R.string.swarm_member_status_issue
        !ready -> KiteColors.Accent to R.string.swarm_watching
        finished -> KiteColors.Muted to R.string.swarm_finished
        else -> KiteColors.Success to R.string.swarm_live
    }
    Row(
        modifier = Modifier
            .clip(RoundedCornerShape(10.dp))
            .background(KiteColors.Raised)
            .padding(horizontal = 6.dp, vertical = 2.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Box(Modifier.size(6.dp).clip(CircleShape).background(dotColor))
        Text(stringResource(textRes), fontSize = 10.sp, color = KiteColors.Muted, fontWeight = FontWeight.Medium)
    }
}

@Composable
internal fun SwarmCenteredState(
    title: String,
    body: String,
    watching: Boolean,
    splitMode: Boolean,
    onBack: () -> Unit,
    primaryActionLabel: String? = null,
    onPrimaryAction: (() -> Unit)? = null,
    primaryActionEnabled: Boolean = true,
) {
    Box(Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.Center) {
        Surface(
            color = KiteColors.Raised,
            shape = RoundedCornerShape(16.dp),
            modifier = Modifier.fillMaxWidth().border(1.dp, KiteColors.Line, RoundedCornerShape(16.dp)),
        ) {
            Column(
                modifier = Modifier.padding(24.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                SwarmBeeSprite(
                    name = "coordinator",
                    state = if (watching) BeeVisualState.Working else BeeVisualState.Parked,
                    width = 56.dp,
                )
                Text(title, fontSize = 16.sp, fontWeight = FontWeight.SemiBold, color = KiteColors.Text)
                Text(body, fontSize = 13.sp, color = KiteColors.Muted)
                if (watching) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        Box(Modifier.size(7.dp).clip(CircleShape).background(KiteColors.Success))
                        Text(stringResource(R.string.swarm_empty_watching), fontSize = 12.sp, color = KiteColors.Success)
                    }
                }
                if (primaryActionLabel != null && onPrimaryAction != null) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(onClick = onPrimaryAction, enabled = primaryActionEnabled) {
                            Text(primaryActionLabel)
                        }
                        if (!splitMode) {
                            TextButton(onClick = onBack) {
                                Text(stringResource(R.string.swarm_close_panel))
                            }
                        }
                    }
                } else if (!splitMode) {
                    Button(onClick = onBack) {
                        Text(stringResource(R.string.swarm_close_panel))
                    }
                }
            }
        }
    }
}

@Composable
internal fun SwarmTabRow(
    selected: SwarmTab,
    alertCount: Int,
    messageCount: Int?,
    memberCount: Int,
    onSelect: (SwarmTab) -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .background(KiteColors.Surface)
            .padding(horizontal = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        SwarmTabButton(
            label = stringResource(R.string.swarm_tab_overview),
            badge = if (alertCount > 0) alertCount.toString() else null,
            badgeWarn = alertCount > 0,
            selected = selected == SwarmTab.Overview,
            onClick = { onSelect(SwarmTab.Overview) },
            modifier = Modifier.weight(1f),
        )
        if (messageCount != null) SwarmTabButton(
            label = stringResource(R.string.swarm_tab_board),
            badge = if (messageCount > 0) messageCount.toString() else null,
            badgeWarn = false,
            selected = selected == SwarmTab.Board,
            onClick = { onSelect(SwarmTab.Board) },
            modifier = Modifier.weight(1f),
        )
        SwarmTabButton(
            label = stringResource(R.string.swarm_tab_members),
            badge = if (memberCount > 0) memberCount.toString() else null,
            badgeWarn = false,
            selected = selected == SwarmTab.Members,
            onClick = { onSelect(SwarmTab.Members) },
            modifier = Modifier.weight(1f),
        )
    }
    HorizontalDivider(color = KiteColors.Line, thickness = 0.5.dp)
}

@Composable
private fun SwarmTabButton(
    label: String,
    badge: String?,
    badgeWarn: Boolean,
    selected: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Column(
        modifier = modifier
            .clickable(onClick = onClick)
            .padding(top = 10.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
            Text(
                text = label,
                fontSize = 13.sp,
                fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
                color = if (selected) KiteColors.Text else KiteColors.Muted,
                maxLines = 1,
            )
            if (badge != null) {
                Text(
                    text = badge,
                    fontSize = 10.sp,
                    lineHeight = 13.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = if (badgeWarn) KiteColors.Warning else KiteColors.Muted,
                    modifier = Modifier
                        .clip(RoundedCornerShape(8.dp))
                        .background(if (badgeWarn) KiteColors.WarningSurface else KiteColors.Raised)
                        .padding(horizontal = 5.dp, vertical = 1.dp),
                )
            }
        }
        Spacer(Modifier.height(8.dp))
        Box(
            Modifier
                .fillMaxWidth(0.75f)
                .height(2.dp)
                .background(if (selected) KiteColors.Accent else Color.Transparent, RoundedCornerShape(2.dp)),
        )
    }
}

@Composable
private fun SwarmOverviewTab(
    snapshot: SwarmSnapshotInfo,
    onInspectMember: (String) -> Unit,
    onJumpToPost: (Int) -> Unit,
    modifier: Modifier = Modifier,
) {
    val memberByName = remember(snapshot) { snapshot.members.associateBy { it.name } }
    val allTasks = remember(snapshot.threads) { snapshot.threads.flatMap { it.tasks } }
    val runningTasks = remember(allTasks) { allTasks.filter { it.state == "running" || it.state == "blocked" } }
    val doneTasks = remember(allTasks) { allTasks.filter { it.state == "done" } }
    val queuedTasks = remember(allTasks) { allTasks.filter { it.state == "queued" } }
    var showDone by remember(snapshot.swarmId) { mutableStateOf(runningTasks.isEmpty() && doneTasks.isNotEmpty()) }

    LazyColumn(
        modifier = modifier.fillMaxWidth(),
        contentPadding = PaddingValues(12.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (snapshot.alerts.isNotEmpty()) {
            item(key = "alerts") {
                SwarmAlertsCard(
                    alerts = snapshot.alerts,
                    onInspectMember = onInspectMember,
                    onJumpToPost = onJumpToPost,
                )
            }
        }

        item(key = "goal-progress") {
            SwarmGoalProgressCard(snapshot = snapshot)
        }

        item(key = "hive-map") {
            SwarmHiveMap(snapshot = snapshot, onInspectMember = onInspectMember)
        }

        if (runningTasks.isNotEmpty() && !snapshot.finished) {
            item(key = "running-tasks") {
                SwarmTaskListCard(
                    title = stringResource(R.string.swarm_running_tasks, runningTasks.size),
                    tasks = runningTasks,
                    memberByName = memberByName,
                    onInspectMember = onInspectMember,
                )
            }
        }

        if (doneTasks.isNotEmpty() || queuedTasks.isNotEmpty()) {
            item(key = "done-queued") {
                Surface(
                    color = KiteColors.Raised,
                    shape = RoundedCornerShape(14.dp),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable { showDone = !showDone },
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            SwarmProgressRing(
                                done = snapshot.counts.doneTasks.toInt(),
                                total = snapshot.counts.totalTasks.toInt(),
                                running = runningTasks.size,
                            )
                            Spacer(Modifier.width(10.dp))
                            Text(
                                text = stringResource(
                                    R.string.swarm_progress_tasks,
                                    snapshot.counts.doneTasks.toInt(),
                                    snapshot.counts.totalTasks.toInt().coerceAtLeast(doneTasks.size),
                                ),
                                fontSize = 13.sp,
                                fontWeight = FontWeight.Medium,
                                color = KiteColors.Text,
                                modifier = Modifier.weight(1f),
                            )
                            Text(
                                text = if (showDone) "▾" else "▸",
                                color = KiteColors.Muted,
                                fontSize = 14.sp,
                            )
                        }
                        if (showDone) {
                            if (doneTasks.isNotEmpty()) {
                                Text(
                                    stringResource(R.string.swarm_done_tasks, doneTasks.size),
                                    fontSize = 11.sp,
                                    color = KiteColors.Success,
                                    fontWeight = FontWeight.Medium,
                                )
                                doneTasks.forEach { task ->
                                    SwarmTaskRow(task, memberByName[task.owner], onInspectMember)
                                }
                            }
                            if (queuedTasks.isNotEmpty()) {
                                Text(
                                    stringResource(R.string.swarm_queued_tasks, queuedTasks.size),
                                    fontSize = 11.sp,
                                    color = KiteColors.Muted,
                                    fontWeight = FontWeight.Medium,
                                )
                                queuedTasks.forEach { task ->
                                    SwarmTaskRow(task, memberByName[task.owner], onInspectMember)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SwarmAlertsCard(
    alerts: List<SwarmAlertInfo>,
    onInspectMember: (String) -> Unit,
    onJumpToPost: (Int) -> Unit,
) {
    Surface(
        color = KiteColors.WarningSurface,
        shape = RoundedCornerShape(14.dp),
        modifier = Modifier
            .fillMaxWidth()
            .border(1.dp, KiteColors.Warning.copy(alpha = 0.55f), RoundedCornerShape(14.dp)),
    ) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(
                text = stringResource(R.string.swarm_alerts_title),
                fontSize = 12.sp,
                fontWeight = FontWeight.SemiBold,
                color = KiteColors.Warning,
            )
            alerts.forEach { alert ->
                val kindLabel = when (alert.kind) {
                    "needs_you" -> stringResource(R.string.swarm_alert_needs_you)
                    "stall" -> stringResource(R.string.swarm_alert_stall)
                    "quota" -> stringResource(R.string.swarm_alert_quota)
                    "error" -> stringResource(R.string.swarm_alert_error)
                    "stuck" -> stringResource(R.string.swarm_alert_stuck)
                    else -> alert.kind
                }
                val alertSeq = alert.seq
                val alertMember = alert.member?.takeIf { it.isNotBlank() }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(10.dp))
                        .background(KiteColors.Surface.copy(alpha = 0.72f))
                        .clickable {
                            when {
                                alertSeq != null && alertSeq > 0u -> onJumpToPost(alertSeq.toInt())
                                alertMember != null -> onInspectMember(alertMember)
                            }
                        }
                        .padding(10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    if (alertMember != null) {
                        SwarmBeeSprite(alertMember, BeeVisualState.Waiting, width = 26.dp)
                    }
                    Column(Modifier.weight(1f)) {
                        Text(kindLabel, fontSize = 10.sp, color = KiteColors.Warning, fontWeight = FontWeight.SemiBold)
                        Text(alert.title, fontSize = 12.sp, color = KiteColors.Text, maxLines = 2, overflow = TextOverflow.Ellipsis)
                        if (alert.detail.isNotBlank()) {
                            Text(alert.detail, fontSize = 11.sp, color = KiteColors.Muted, maxLines = 2, overflow = TextOverflow.Ellipsis)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SwarmGoalProgressCard(snapshot: SwarmSnapshotInfo) {
    Surface(
        color = KiteColors.Raised,
        shape = RoundedCornerShape(14.dp),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier.padding(12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            SwarmProgressRing(
                done = snapshot.counts.doneTasks.toInt(),
                total = snapshot.counts.totalTasks.toInt(),
                running = snapshot.counts.active.toInt(),
            )
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(stringResource(R.string.swarm_goal_label), fontSize = 10.sp, color = KiteColors.Muted)
                    snapshot.phase?.let { phase ->
                        Text(
                            text = "${phase.label} · ${phase.index}/${phase.total}",
                            fontSize = 10.sp,
                            color = KiteColors.Accent,
                            modifier = Modifier
                                .clip(RoundedCornerShape(6.dp))
                                .background(KiteColors.AccentSurface)
                                .padding(horizontal = 5.dp, vertical = 1.dp),
                        )
                    }
                }
                Text(
                    text = snapshot.goal?.title?.takeIf { it.isNotBlank() } ?: snapshot.title,
                    fontSize = 14.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = KiteColors.Text,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
                val line = snapshot.goal?.line?.takeIf { it.isNotBlank() } ?: snapshot.headline
                if (line.isNotBlank()) {
                    Text(line, fontSize = 12.sp, color = KiteColors.Muted, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
            }
        }
    }
}

@Composable
internal fun SwarmProgressRing(done: Int, total: Int, running: Int) {
    val safeTotal = total.coerceAtLeast(1)
    val doneFrac = (done.toFloat() / safeTotal).coerceIn(0f, 1f)
    val runFrac = (running.toFloat() / safeTotal).coerceIn(0f, 1f - doneFrac)
    Box(Modifier.size(34.dp), contentAlignment = Alignment.Center) {
        Canvas(Modifier.fillMaxSize()) {
            val stroke = Stroke(width = 3.2.dp.toPx(), cap = StrokeCap.Round)
            drawArc(KiteColors.Line, startAngle = -90f, sweepAngle = 360f, useCenter = false, style = stroke)
            if (doneFrac > 0f) {
                drawArc(KiteColors.Success, startAngle = -90f, sweepAngle = 360f * doneFrac, useCenter = false, style = stroke)
            }
            if (runFrac > 0f) {
                drawArc(KiteColors.Running, startAngle = -90f + 360f * doneFrac, sweepAngle = 360f * runFrac, useCenter = false, style = stroke)
            }
        }
        Text(
            text = if (total > 0 && done >= total) "✓" else "$done/$total",
            fontSize = 9.sp,
            fontWeight = FontWeight.SemiBold,
            color = if (total > 0 && done >= total) KiteColors.Success else KiteColors.Text,
        )
    }
}

@Composable
private fun SwarmTaskListCard(
    title: String,
    tasks: List<SwarmTaskInfo>,
    memberByName: Map<String, SwarmMemberInfo>,
    onInspectMember: (String) -> Unit,
) {
    Surface(
        color = KiteColors.Raised,
        shape = RoundedCornerShape(14.dp),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Box(Modifier.size(8.dp).clip(CircleShape).background(KiteColors.Running))
                Text(title, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = KiteColors.Text)
            }
            tasks.forEach { task ->
                SwarmTaskRow(task, memberByName[task.owner], onInspectMember)
            }
        }
    }
}

@Composable
private fun SwarmTaskRow(
    task: SwarmTaskInfo,
    owner: SwarmMemberInfo?,
    onInspectMember: (String) -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .background(KiteColors.Surface)
            .clickable(enabled = owner != null) { if (owner != null) onInspectMember(owner.name) }
            .padding(horizontal = 10.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        if (owner != null) {
            SwarmBeeSprite(
                name = owner.name,
                state = beeVisualState(owner.status, owner.killed, owner.parked),
                width = 28.dp,
            )
        } else {
            Box(Modifier.size(8.dp).clip(CircleShape).background(taskStateColor(task.state)))
        }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(
                    text = task.title,
                    fontSize = 12.sp,
                    fontWeight = FontWeight.Medium,
                    color = KiteColors.Text,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false),
                )
                if (task.owner.isNotBlank()) {
                    Text(
                        text = "@${task.owner}",
                        fontSize = 11.sp,
                        color = swarmBeeAccentColor(task.owner),
                    )
                }
            }
            val line = task.liveActivity?.takeIf { it.isNotBlank() } ?: task.note
            if (line.isNotBlank()) {
                Text(
                    text = line,
                    fontSize = 11.sp,
                    color = if (!task.liveActivity.isNullOrBlank()) KiteColors.Running else KiteColors.Muted,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        Box(Modifier.size(8.dp).clip(CircleShape).background(taskStateColor(task.state)))
    }
}

@OptIn(ExperimentalLayoutApi::class, ExperimentalFoundationApi::class)
@Composable
private fun SwarmBoardTab(
    snapshot: SwarmSnapshotInfo,
    loadingEarlier: Boolean,
    jumpToSeq: Int?,
    onJumpHandled: () -> Unit,
    onLoadEarlier: () -> Unit,
    onInspectMember: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    var query by remember(snapshot.swarmId) { mutableStateOf("") }
    var selectedMember by remember(snapshot.swarmId) { mutableStateOf<String?>(null) }
    var selectedChannel by remember(snapshot.swarmId) { mutableStateOf<String?>(null) }
    var showFilters by remember(snapshot.swarmId) { mutableStateOf(false) }
    var highlightedSeq by remember { mutableStateOf<Int?>(null) }
    val expandedPosts = remember(snapshot.swarmId) { mutableStateMapOf<Int, Boolean>() }

    val filtered = remember(snapshot.messages, query, selectedMember, selectedChannel) {
        filterSwarmMessages(snapshot.messages, query, selectedMember, selectedChannel)
    }
    val listState = rememberLazyListState(cacheWindow = ChatHistoryCacheWindow)
    val scope = rememberCoroutineScope()
    var initializedScroll by remember(snapshot.swarmId) { mutableStateOf(false) }

    LaunchedEffect(filtered.size, snapshot.swarmId) {
        if (!initializedScroll && filtered.isNotEmpty()) {
            listState.scrollToItem(filtered.lastIndex)
            initializedScroll = true
        }
    }

    LaunchedEffect(jumpToSeq, filtered) {
        val target = jumpToSeq ?: return@LaunchedEffect
        val idx = filtered.indexOfFirst { it.seq.toInt() == target }
        if (idx >= 0) {
            listState.animateScrollToItem(idx)
            highlightedSeq = target
            onJumpHandled()
            delay(1800)
            if (highlightedSeq == target) highlightedSeq = null
        } else {
            // Clear active filters if the cited post was filtered out.
            if (query.isNotEmpty() || selectedMember != null || selectedChannel != null) {
                query = ""
                selectedMember = null
                selectedChannel = null
            } else {
                onJumpHandled()
            }
        }
    }

    val firstUnreadSeq = remember(filtered, snapshot.unreadAfterSeq, snapshot.currentMember) {
        if (snapshot.unreadAfterSeq == 0u) null
        else filtered.firstOrNull {
            !it.isControl && it.seq > snapshot.unreadAfterSeq && it.agent != snapshot.currentMember
        }?.seq?.toInt()
    }

    Column(modifier.fillMaxWidth()) {
        // Search & filter bar
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .background(KiteColors.Surface)
                .padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(
                    modifier = Modifier
                        .weight(1f)
                        .clip(RoundedCornerShape(10.dp))
                        .background(KiteColors.Raised)
                        .border(1.dp, KiteColors.Line, RoundedCornerShape(10.dp))
                        .padding(horizontal = 10.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    ProductIcon(Mark.Search, KiteColors.Muted, Modifier.size(16.dp))
                    Box(Modifier.weight(1f)) {
                        if (query.isEmpty()) {
                            Text(stringResource(R.string.swarm_board_search), color = KiteColors.Muted, fontSize = 13.sp)
                        }
                        BasicTextField(
                            value = query,
                            onValueChange = { query = it },
                            singleLine = true,
                            textStyle = TextStyle(color = KiteColors.Text, fontSize = 13.sp),
                            cursorBrush = SolidColor(KiteColors.Focus),
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                    if (query.isNotEmpty()) {
                        Text(
                            "×",
                            color = KiteColors.Muted,
                            fontSize = 15.sp,
                            modifier = Modifier.clickable { query = "" }.padding(horizontal = 4.dp),
                        )
                    }
                }
                val hasActiveFilter = selectedMember != null || selectedChannel != null
                Surface(
                    onClick = { showFilters = !showFilters },
                    color = if (showFilters || hasActiveFilter) KiteColors.AccentSurface else KiteColors.Raised,
                    shape = RoundedCornerShape(10.dp),
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 10.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        ProductIcon(Mark.Sort, if (showFilters || hasActiveFilter) KiteColors.Accent else KiteColors.Muted, Modifier.size(16.dp))
                        if (hasActiveFilter) {
                            Box(Modifier.size(6.dp).clip(CircleShape).background(KiteColors.Accent))
                        }
                    }
                }
            }

            if (snapshot.channels.size > 1) {
                Row(
                    modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    SwarmFilterChip(
                        label = stringResource(R.string.swarm_board_all_channels),
                        selected = selectedChannel == null,
                        onClick = { selectedChannel = null },
                    )
                    snapshot.channels.forEach { ch ->
                        SwarmFilterChip(
                            label = "#${ch.name} (${ch.messageCount})",
                            selected = selectedChannel == ch.name,
                            onClick = { selectedChannel = if (selectedChannel == ch.name) null else ch.name },
                        )
                    }
                }
            }

            if (showFilters) {
                Row(
                    modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    SwarmFilterChip(
                        label = stringResource(R.string.swarm_board_all_members),
                        selected = selectedMember == null,
                        onClick = { selectedMember = null },
                    )
                    snapshot.members.forEach { member ->
                        SwarmMemberFilterChip(
                            member = member,
                            selected = selectedMember == member.name,
                            onClick = { selectedMember = if (selectedMember == member.name) null else member.name },
                        )
                    }
                }
            }
        }
        HorizontalDivider(color = KiteColors.Line, thickness = 0.5.dp)

        ChatViewport(
            state = listState,
            context = snapshot.swarmId,
            following = { initializedScroll && !listState.canScrollForward && filtered.isNotEmpty() },
            modifier = Modifier.weight(1f).fillMaxWidth(),
        ) {
            if (filtered.isEmpty()) {
                Column(
                    modifier = Modifier.align(Alignment.Center).padding(24.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(stringResource(R.string.swarm_board_empty), color = KiteColors.Muted, fontSize = 13.sp)
                    if (query.isNotEmpty() || selectedMember != null || selectedChannel != null) {
                        TextButton(onClick = { query = ""; selectedMember = null; selectedChannel = null }) {
                            Text(stringResource(R.string.swarm_board_clear_filters))
                        }
                    }
                }
            } else {
                LazyColumn(
                    state = listState,
                    modifier = Modifier.fillMaxSize(),
                    contentPadding = PaddingValues(12.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    if (snapshot.messagesOffset > 0u) {
                        item(key = "load-earlier") {
                            Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                                TextButton(onClick = onLoadEarlier, enabled = !loadingEarlier) {
                                    if (loadingEarlier) {
                                        CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 1.5.dp, color = KiteColors.Running)
                                        Spacer(Modifier.width(6.dp))
                                    }
                                    Text(stringResource(R.string.swarm_board_load_earlier, snapshot.messagesOffset.toInt()), fontSize = 12.sp)
                                }
                            }
                        }
                    }

                    itemsIndexed(
                        filtered,
                        key = { _, msg -> msg.seq.toLong() },
                        contentType = { _, msg -> if (msg.isControl) "control" else "message" },
                    ) { index, msg ->
                        val prev = filtered.getOrNull(index - 1)
                        val grouped = shouldGroupBoardMessages(prev, msg)
                        val isUnreadStart = firstUnreadSeq != null && msg.seq.toInt() == firstUnreadSeq
                        val isDirectToMe = snapshot.currentMember.isNotBlank() && snapshot.currentMember in msg.mentions
                        val highlighted = highlightedSeq == msg.seq.toInt()

                        if (isUnreadStart) {
                            Row(
                                modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                HorizontalDivider(Modifier.weight(1f), color = KiteColors.Accent.copy(alpha = 0.6f))
                                Text(stringResource(R.string.swarm_board_new_divider), fontSize = 10.sp, color = KiteColors.Accent)
                                HorizontalDivider(Modifier.weight(1f), color = KiteColors.Accent.copy(alpha = 0.6f))
                            }
                        }

                        SwarmBoardMessageCard(
                            msg = msg,
                            grouped = grouped,
                            directToMe = isDirectToMe,
                            highlighted = highlighted,
                            headSeq = snapshot.headSeq.toInt(),
                            expanded = expandedPosts[msg.seq.toInt()] == true,
                            onToggleExpand = {
                                val k = msg.seq.toInt()
                                expandedPosts[k] = !(expandedPosts[k] ?: false)
                            },
                            onInspectMember = onInspectMember,
                            onCiteSeq = { cited ->
                                scope.launch {
                                    val idx = filtered.indexOfFirst { it.seq.toInt() == cited }
                                    if (idx >= 0) {
                                        listState.animateScrollToItem(idx)
                                        highlightedSeq = cited
                                        delay(1800)
                                        if (highlightedSeq == cited) highlightedSeq = null
                                    }
                                }
                            },
                        )
                    }
                }

                if (listState.canScrollForward) {
                    Surface(
                        onClick = { scope.launch { listState.animateScrollToItem(filtered.lastIndex) } },
                        color = KiteColors.AccentSurface,
                        shape = RoundedCornerShape(18.dp),
                        modifier = Modifier
                            .align(Alignment.BottomEnd)
                            .padding(12.dp)
                            .border(1.dp, KiteColors.Accent.copy(alpha = 0.5f), RoundedCornerShape(18.dp)),
                    ) {
                        Text(
                            text = stringResource(R.string.swarm_board_jump_latest),
                            color = KiteColors.Accent,
                            fontSize = 12.sp,
                            fontWeight = FontWeight.Medium,
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                        )
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun SwarmBoardMessageCard(
    msg: SwarmMessageInfo,
    grouped: Boolean,
    directToMe: Boolean,
    highlighted: Boolean,
    headSeq: Int,
    expanded: Boolean,
    onToggleExpand: () -> Unit,
    onInspectMember: (String) -> Unit,
    onCiteSeq: (Int) -> Unit,
) {
    val bg by animateColorAsState(
        targetValue = when {
            highlighted -> KiteColors.AccentSurface
            msg.isControl -> KiteColors.Background
            else -> KiteColors.Raised
        },
        animationSpec = tween(250),
        label = "board-msg-bg",
    )
    val borderColor = when {
        highlighted -> KiteColors.Accent
        directToMe -> KiteColors.Accent.copy(alpha = 0.7f)
        else -> Color.Transparent
    }
    val longPost = msg.text.length > 520
    val displayText = if (longPost && !expanded) "${msg.text.take(480).trimEnd()}…" else msg.text
    val citations = remember(msg.text, headSeq) { extractSeqCitations(msg.text, headSeq) }
    val shortTime = remember(msg.time) {
        val space = msg.time.indexOf(' ')
        if (space >= 0 && msg.time.length >= space + 6) msg.time.substring(space + 1, space + 6) else msg.time
    }

    Surface(
        color = bg,
        shape = RoundedCornerShape(12.dp),
        modifier = Modifier
            .fillMaxWidth()
            .then(if (borderColor != Color.Transparent) Modifier.border(1.dp, borderColor, RoundedCornerShape(12.dp)) else Modifier),
    ) {
        Column(Modifier.padding(10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            if (!grouped) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    if (msg.agent.isNotBlank()) {
                        Box(Modifier.clickable { onInspectMember(msg.agent) }) {
                            SwarmBeeSprite(msg.agent, BeeVisualState.Waiting, width = 24.dp)
                        }
                        Text(
                            text = msg.agent,
                            fontSize = 12.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = swarmBeeAccentColor(msg.agent),
                            modifier = Modifier.clickable { onInspectMember(msg.agent) },
                        )
                    }
                    if (msg.channel.isNotBlank() && msg.channel != "main") {
                        Text(
                            text = "#${msg.channel}",
                            fontSize = 10.sp,
                            color = KiteColors.Muted,
                            modifier = Modifier
                                .clip(RoundedCornerShape(6.dp))
                                .background(KiteColors.Surface)
                                .padding(horizontal = 5.dp, vertical = 1.dp),
                        )
                    }
                    if (msg.isDone) {
                        Text(
                            text = "done",
                            fontSize = 10.sp,
                            color = KiteColors.Success,
                            fontWeight = FontWeight.SemiBold,
                            modifier = Modifier
                                .clip(RoundedCornerShape(6.dp))
                                .background(KiteColors.SuccessSurface)
                                .padding(horizontal = 5.dp, vertical = 1.dp),
                        )
                    }
                    Spacer(Modifier.weight(1f))
                    Text(
                        text = "#${msg.seq}",
                        fontSize = 10.sp,
                        fontFamily = FontFamily.Monospace,
                        color = KiteColors.Muted,
                    )
                    if (shortTime.isNotBlank()) {
                        Text(shortTime, fontSize = 10.sp, color = KiteColors.Muted)
                    }
                }
            }

            if (!grouped && (msg.mentions.isNotEmpty() || msg.isBroadcast)) {
                FlowRow(
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Text("→", fontSize = 11.sp, color = KiteColors.Muted)
                    if (msg.isBroadcast) {
                        Text(
                            text = "@all · ${stringResource(R.string.swarm_board_to_all)}",
                            fontSize = 10.sp,
                            color = KiteColors.Warning,
                            modifier = Modifier
                                .clip(RoundedCornerShape(6.dp))
                                .background(KiteColors.WarningSurface)
                                .padding(horizontal = 5.dp, vertical = 1.dp),
                        )
                    }
                    msg.mentions.take(8).forEach { target ->
                        Text(
                            text = "@$target",
                            fontSize = 10.sp,
                            color = swarmBeeAccentColor(target),
                            modifier = Modifier
                                .clip(RoundedCornerShape(6.dp))
                                .background(KiteColors.Surface)
                                .clickable { onInspectMember(target) }
                                .padding(horizontal = 5.dp, vertical = 1.dp),
                        )
                    }
                }
            }

            if (msg.isControl) {
                Text(msg.text, fontSize = 11.sp, color = KiteColors.Muted, fontFamily = FontFamily.Monospace)
            } else {
                MarkdownMessage(text = displayText, color = KiteColors.Text, size = 13.5f, modifier = Modifier.fillMaxWidth())
            }

            if (longPost || citations.isNotEmpty()) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    citations.forEach { seq ->
                        Text(
                            text = "#$seq",
                            fontSize = 10.sp,
                            fontFamily = FontFamily.Monospace,
                            color = KiteColors.Accent,
                            modifier = Modifier
                                .clip(RoundedCornerShape(6.dp))
                                .background(KiteColors.AccentSurface)
                                .clickable { onCiteSeq(seq) }
                                .padding(horizontal = 6.dp, vertical = 2.dp),
                        )
                    }
                    Spacer(Modifier.weight(1f))
                    if (longPost) {
                        Text(
                            text = stringResource(if (expanded) R.string.swarm_board_show_less else R.string.swarm_board_show_more),
                            fontSize = 11.sp,
                            color = KiteColors.Accent,
                            modifier = Modifier.clickable(onClick = onToggleExpand).padding(4.dp),
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun SwarmFilterChip(label: String, selected: Boolean, onClick: () -> Unit) {
    Surface(
        onClick = onClick,
        color = if (selected) KiteColors.AccentSurface else KiteColors.Raised,
        shape = RoundedCornerShape(14.dp),
    ) {
        Text(
            text = label,
            fontSize = 11.sp,
            color = if (selected) KiteColors.Accent else KiteColors.Muted,
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
        )
    }
}

@Composable
private fun SwarmMemberFilterChip(member: SwarmMemberInfo, selected: Boolean, onClick: () -> Unit) {
    Surface(
        onClick = onClick,
        color = if (selected) KiteColors.AccentSurface else KiteColors.Raised,
        shape = RoundedCornerShape(14.dp),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            SwarmBeeSprite(member.name, beeVisualState(member.status, member.killed, member.parked), width = 18.dp)
            Text(
                text = member.name,
                fontSize = 11.sp,
                color = if (selected) KiteColors.Accent else KiteColors.Text,
            )
        }
    }
}

@Composable
private fun SwarmMembersTab(
    snapshot: SwarmSnapshotInfo,
    onInspectMember: (SwarmMemberInfo) -> Unit,
    modifier: Modifier = Modifier,
) {
    val killedCount = remember(snapshot.members) { snapshot.members.count { it.killed } }
    var showKilled by remember(snapshot.swarmId) { mutableStateOf(false) }
    val visibleMembers = remember(snapshot.members, showKilled) {
        if (showKilled) snapshot.members else snapshot.members.filter { !it.killed }
    }

    Column(modifier.fillMaxWidth()) {
        if (killedCount > 0) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(KiteColors.Surface)
                    .padding(horizontal = 12.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.swarm_members_show_killed, killedCount),
                    fontSize = 12.sp,
                    color = KiteColors.Muted,
                    modifier = Modifier.weight(1f),
                )
                Switch(checked = showKilled, onCheckedChange = { showKilled = it })
            }
            HorizontalDivider(color = KiteColors.Line, thickness = 0.5.dp)
        }

        if (visibleMembers.isEmpty()) {
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                Text(stringResource(R.string.swarm_members_empty), color = KiteColors.Muted, fontSize = 13.sp)
            }
        } else {
            LazyColumn(
                modifier = Modifier.fillMaxSize(),
                contentPadding = PaddingValues(12.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                items(visibleMembers, key = { it.name }) { member ->
                    SwarmMemberCard(
                        member = member,
                        isCurrent = member.name == snapshot.currentMember,
                        onClick = { onInspectMember(member) },
                    )
                }
            }
        }
    }
}

@Composable
private fun SwarmMemberCard(
    member: SwarmMemberInfo,
    isCurrent: Boolean,
    onClick: () -> Unit,
) {
    val visual = beeVisualState(member.status, member.killed, member.parked)
    val (statusText, statusColor) = when (member.status) {
        "working" -> stringResource(R.string.swarm_member_status_working) to KiteColors.Running
        "waiting_on" -> stringResource(R.string.swarm_member_status_waiting_on, member.waitingOn ?: "coordinator") to KiteColors.Warning
        "needs_you" -> stringResource(R.string.swarm_member_status_needs_you) to KiteColors.Warning
        "issue" -> stringResource(R.string.swarm_member_status_issue) to KiteColors.Error
        "killed" -> stringResource(R.string.swarm_member_status_killed) to KiteColors.Muted
        else -> stringResource(R.string.swarm_member_status_waiting) to KiteColors.Muted
    }
    val roleLabel = when (member.role) {
        "coordinator" -> stringResource(R.string.swarm_member_role_coordinator)
        "narrator" -> stringResource(R.string.swarm_member_role_narrator)
        "monitor" -> stringResource(R.string.swarm_member_role_monitor)
        else -> stringResource(R.string.swarm_member_role_worker)
    }

    Surface(
        onClick = onClick,
        color = KiteColors.Raised,
        shape = RoundedCornerShape(12.dp),
        modifier = Modifier
            .fillMaxWidth()
            .alpha(if (member.killed) 0.62f else 1f)
            .border(
                width = 1.dp,
                color = if (isCurrent) KiteColors.Accent.copy(alpha = 0.5f) else KiteColors.Line.copy(alpha = 0.5f),
                shape = RoundedCornerShape(12.dp),
            ),
    ) {
        Row(
            modifier = Modifier.padding(12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            SwarmBeeSprite(name = member.name, state = visual, width = 40.dp)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(
                        text = member.name,
                        fontSize = 14.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = swarmBeeAccentColor(member.name),
                        textDecoration = if (member.killed) TextDecoration.LineThrough else TextDecoration.None,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        text = roleLabel,
                        fontSize = 10.sp,
                        color = KiteColors.Muted,
                        modifier = Modifier
                            .clip(RoundedCornerShape(6.dp))
                            .background(KiteColors.Surface)
                            .padding(horizontal = 5.dp, vertical = 1.dp),
                    )
                    if (isCurrent) {
                        Text(
                            text = stringResource(R.string.swarm_member_you),
                            fontSize = 10.sp,
                            color = KiteColors.Accent,
                            modifier = Modifier
                                .clip(RoundedCornerShape(6.dp))
                                .background(KiteColors.AccentSurface)
                                .padding(horizontal = 5.dp, vertical = 1.dp),
                        )
                    }
                }
                if (member.taskTitle.isNotBlank()) {
                    Text(
                        text = member.taskTitle,
                        fontSize = 12.sp,
                        color = KiteColors.Text,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                        Box(Modifier.size(7.dp).clip(CircleShape).background(statusColor))
                        Text(statusText, fontSize = 11.sp, color = statusColor, fontWeight = FontWeight.Medium)
                    }
                    Text(
                        text = stringResource(R.string.swarm_member_stats, member.steps.toInt(), member.posts.toInt()),
                        fontSize = 11.sp,
                        color = KiteColors.Muted,
                    )
                    if (member.unread > 0u && !member.killed) {
                        Text(
                            text = stringResource(R.string.swarm_member_unread, member.unread.toInt()),
                            fontSize = 10.sp,
                            color = KiteColors.Accent,
                        )
                    }
                }
                if (member.model.isNotBlank()) {
                    Text(
                        text = member.model + if (member.workspaceMode != "inherit" && member.workspaceMode.isNotBlank()) " · ${member.workspaceMode}" else "",
                        fontSize = 10.sp,
                        fontFamily = FontFamily.Monospace,
                        color = KiteColors.Muted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                val issueText = member.issueDetail?.takeIf { it.isNotBlank() }
                val activityLine = member.activityTool
                    ?.takeIf { !it.hidden }
                    ?.let { formatToolSingleLine(it) }
                    ?.takeIf { it.isNotBlank() }
                    ?: member.activity
                if (activityLine.isNotBlank() && !member.killed) {
                    Text(
                        text = activityLine,
                        fontSize = 11.sp,
                        color = KiteColors.Running,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                } else if (issueText != null) {
                    Text(
                        text = issueText,
                        fontSize = 11.sp,
                        color = KiteColors.Error,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            ProductIcon(Mark.Chevron, KiteColors.Muted, Modifier.size(16.dp))
        }
    }
}

/**
 * Read-only transcript inspector bottom sheet for an Antigravity Swarm member.
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
internal fun SwarmMemberInspector(
    member: SwarmMemberInfo,
    connected: Boolean,
    load: suspend () -> SubagentInspectionInfo,
    dismiss: () -> Unit,
    onListState: ((LazyListState) -> Unit)? = null,
) {
    var history by remember { mutableStateOf<SubagentInspectionInfo?>(null) }
    var loading by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var refresh by remember { mutableIntStateOf(0) }
    val latestLoad by rememberUpdatedState(load)

    LaunchedEffect(connected, refresh) {
        if (!connected) {
            failed = true
            loading = false
            return@LaunchedEffect
        }
        loading = true
        failed = false
        try {
            history = latestLoad()
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            failed = true
        } finally {
            loading = false
        }
    }

    val entries = remember(history) { chatEntries(history?.items.orEmpty()) }
    val scroll = rememberLazyListState(cacheWindow = ChatHistoryCacheWindow)
    if (onListState != null) {
        SideEffect { onListState(scroll) }
    }
    var positioned by remember { mutableStateOf(false) }
    LaunchedEffect(history) {
        if (!positioned && entries.isNotEmpty()) {
            scroll.scrollToItem(entries.lastIndex)
            positioned = true
        }
    }

    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val flingBoundary = remember(sheetState) {
        object : NestedScrollConnection {
            override suspend fun onPostFling(consumed: Velocity, available: Velocity): Velocity =
                if (available.y < 0 && sheetState.currentValue == SheetValue.Expanded && sheetState.targetValue == SheetValue.Expanded) {
                    Velocity(0f, available.y)
                } else {
                    Velocity.Zero
                }
        }
    }

    BoxWithConstraints(Modifier.fillMaxSize()) {
        val sheetHeight = (maxHeight * 0.72f).coerceIn(minOf(340.dp, maxHeight), minOf(600.dp, maxHeight))
        ModalBottomSheet(
            onDismissRequest = dismiss,
            sheetState = sheetState,
            contentWindowInsets = { WindowInsets(0, 0, 0, 0) },
        ) {
            Column(
                Modifier
                    .fillMaxWidth()
                    .height(sheetHeight - 48.dp)
                    .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom))
                    .nestedScroll(flingBoundary)
                    .padding(horizontal = 16.dp),
            ) {
                Row(
                    Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    SwarmBeeSprite(
                        name = member.name,
                        state = beeVisualState(member.status, member.killed, member.parked),
                        width = 36.dp,
                    )
                    Column(Modifier.weight(1f)) {
                        Text(stringResource(R.string.swarm_member_inspect_title), fontSize = 11.sp, color = KiteColors.Muted)
                        Text(
                            text = "@${member.name}",
                            style = MaterialTheme.typography.titleMedium,
                            color = swarmBeeAccentColor(member.name),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    val closeLabel = stringResource(R.string.dismiss)
                    IconButton(onClick = dismiss, modifier = Modifier.semantics { contentDescription = closeLabel }) {
                        ProductIcon(Mark.Close)
                    }
                }
                if (member.taskTitle.isNotBlank()) {
                    Text(member.taskTitle, fontSize = 12.sp, color = KiteColors.Text, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
                if (member.model.isNotBlank()) {
                    Text(member.model, fontSize = 11.sp, color = KiteColors.Muted, fontFamily = FontFamily.Monospace)
                }
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        text = stringResource(if (history?.hasOlder == true) R.string.associated_task_recent_history else R.string.associated_task_readonly_history),
                        modifier = Modifier.weight(1f),
                        fontSize = 12.sp,
                        color = KiteColors.Muted,
                    )
                    if (loading) CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 1.5.dp, color = KiteColors.Running)
                    TextButton(onClick = { refresh++ }, enabled = connected && !loading) {
                        Text(stringResource(R.string.associated_task_refresh))
                    }
                }
                if (failed) {
                    Text(
                        text = stringResource(if (history == null) R.string.swarm_member_inspect_unavailable else R.string.associated_task_refresh_failed),
                        color = KiteColors.Warning,
                        fontSize = 12.sp,
                    )
                }
                if (!loading && !failed && entries.isEmpty()) {
                    Text(stringResource(R.string.associated_task_history_empty), color = KiteColors.Muted, fontSize = 13.sp)
                }
                val historyDesc = stringResource(R.string.swarm_member_inspect_title)
                ChatViewport(
                    state = scroll,
                    context = member.conversationId.ifBlank { member.name },
                    following = { positioned && !scroll.canScrollForward && entries.isNotEmpty() },
                    modifier = Modifier.weight(1f).fillMaxWidth(),
                ) {
                    CompositionLocalProvider(
                        LocalConversationContext provides member.conversationId.ifBlank { member.name },
                    ) {
                    LazyColumn(
                        modifier = Modifier
                            .fillMaxSize()
                            .background(KiteColors.Background)
                            .semantics { contentDescription = historyDesc },
                        state = scroll,
                        contentPadding = PaddingValues(vertical = 8.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        items(
                            entries,
                            key = { it.key },
                            contentType = { if (it is ChatEntry.Work) "work" else "item" },
                        ) { entry ->
                            ChatEntryContent(entry, desktopEnabled = false) { files, markdown ->
                                if (markdown != null) MarkdownMessage(markdown)
                                else files.forEach { file -> Text(file.name, fontSize = 13.sp) }
                            }
                        }
                    }
                    }
                }
            }
        }
    }
}
