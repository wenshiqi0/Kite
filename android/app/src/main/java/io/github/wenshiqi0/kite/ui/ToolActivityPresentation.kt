package io.github.wenshiqi0.kite.ui

import androidx.annotation.StringRes
import androidx.compose.runtime.Composable
import androidx.compose.ui.res.stringResource
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.ActivityKind
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ToolActivityInfo
import io.github.wenshiqi0.kite.core.ToolDetailInfo
import io.github.wenshiqi0.kite.core.ToolInfo
import io.github.wenshiqi0.kite.core.ToolPhase

/**
 * Resolves Android string resources for semantic tool activity presentation (§5.2).
 * Abstracted so pure JVM unit tests can assert canonical zh-Hans copy parity directly
 * against `res/values/strings.xml` without Robolectric.
 */
internal fun interface ToolStringResolver {
    fun get(@StringRes resId: Int, vararg args: Any): String
}

@Composable
internal fun rememberToolStringResolver(): ToolStringResolver {
    val resources = androidx.compose.ui.platform.LocalContext.current.resources
    return androidx.compose.runtime.remember(resources) {
        ToolStringResolver { resId, args ->
            if (args.isEmpty()) resources.getString(resId) else resources.getString(resId, *args)
        }
    }
}

/** Normalized semantic activity fields shared by [ToolInfo] and [ToolActivityInfo]. */
internal data class SemanticToolActivity(
    val kind: ActivityKind,
    val intent: String?,
    val target: String?,
    val extraTarget: String? = null,
    val targetTotal: UInt = 0u,
    val detail: ToolDetailInfo? = null,
    val phase: ToolPhase,
    val waitsFor: String? = null,
    val originKind: ActivityKind? = null,
    val stepTotal: UInt = 0u,
    val hidden: Boolean = false,
)

internal fun ToolInfo.toSemanticActivity(): SemanticToolActivity = SemanticToolActivity(
    kind = kind,
    intent = intent,
    target = target,
    extraTarget = extraTarget,
    targetTotal = targetTotal,
    detail = detail,
    phase = phase,
    waitsFor = waitsFor,
    originKind = originKind,
    stepTotal = stepTotal,
    hidden = hidden,
)

internal fun ToolActivityInfo.toSemanticActivity(): SemanticToolActivity = SemanticToolActivity(
    kind = kind,
    intent = intent,
    target = target,
    extraTarget = extraTarget,
    targetTotal = targetTotal,
    detail = detail,
    phase = phase,
    waitsFor = waitsFor,
    originKind = originKind,
    stepTotal = stepTotal,
    hidden = hidden,
)

/** Canonical significance order for completed tool-group aggregate summaries (§5.2 / #125). */
internal val TOOL_KIND_SIGNIFICANCE: List<ActivityKind> = listOf(
    ActivityKind.DELETE_CLEAN,   // 30
    ActivityKind.GIT_WRITE,      // 29
    ActivityKind.TEST,           // 28
    ActivityKind.BUILD,          // 27
    ActivityKind.INSTALL,        // 26
    ActivityKind.CREATE,         // 25
    ActivityKind.EDIT,           // 24
    ActivityKind.SUBAGENT_SPAWN, // 23
    ActivityKind.LOGS,           // 22
    ActivityKind.REQUEST,        // 21
    ActivityKind.BROWSER,        // 20
    ActivityKind.DESKTOP,        // 19
    ActivityKind.SCREENSHOT,     // 18
    ActivityKind.PROCESS,        // 17
    ActivityKind.WEB_SEARCH,     // 16
    ActivityKind.WEB_READ,       // 15
    ActivityKind.SEARCH,         // 14
    ActivityKind.READ,           // 13
    ActivityKind.IMAGE,          // 12
    ActivityKind.LIST,           // 11
    ActivityKind.GIT_INSPECT,    // 10
    ActivityKind.PLAN,           // 9
    ActivityKind.MCP,            // 8
    ActivityKind.RUN,            // 7
    ActivityKind.SEND_INPUT,     // 6
    ActivityKind.SCRIPT,         // 5
    ActivityKind.OTHER,          // 4
    ActivityKind.SUBAGENT_WAIT,  // 3
    ActivityKind.WAIT_COMMAND,   // 2
    ActivityKind.SWITCH_MODE,    // 1
)

private val TOOL_KIND_RANK: Map<ActivityKind, Int> =
    TOOL_KIND_SIGNIFICANCE.withIndex().associate { (index, kind) -> kind to index }

internal fun isWaitActivityKind(kind: ActivityKind): Boolean =
    kind == ActivityKind.WAIT_COMMAND || kind == ActivityKind.SUBAGENT_WAIT

@StringRes
internal fun toolKindTemplateWithTargetRes(kind: ActivityKind): Int? = when (kind) {
    ActivityKind.READ -> R.string.tool_kind_read_target
    ActivityKind.EDIT -> R.string.tool_kind_edit_target
    ActivityKind.CREATE -> R.string.tool_kind_create_target
    ActivityKind.DELETE_CLEAN -> R.string.tool_kind_delete_clean_target
    ActivityKind.SEARCH -> R.string.tool_kind_search_target
    ActivityKind.LIST -> R.string.tool_kind_list_target
    ActivityKind.TEST -> R.string.tool_kind_test_target
    ActivityKind.BUILD -> R.string.tool_kind_build_target
    ActivityKind.RUN -> R.string.tool_kind_run_target
    ActivityKind.SEND_INPUT -> R.string.tool_kind_send_input_target
    ActivityKind.LOGS -> R.string.tool_kind_logs_target
    ActivityKind.GIT_INSPECT -> R.string.tool_kind_git_inspect_target
    ActivityKind.GIT_WRITE -> R.string.tool_kind_git_write_target
    ActivityKind.INSTALL -> R.string.tool_kind_install_target
    ActivityKind.PROCESS -> R.string.tool_kind_process_target
    ActivityKind.REQUEST -> R.string.tool_kind_request_target
    ActivityKind.WEB_SEARCH -> R.string.tool_kind_web_search_target
    ActivityKind.WEB_READ -> R.string.tool_kind_web_read_target
    ActivityKind.BROWSER -> R.string.tool_kind_browser_target
    ActivityKind.DESKTOP -> R.string.tool_kind_desktop_target
    ActivityKind.SCREENSHOT -> null
    ActivityKind.IMAGE -> R.string.tool_kind_image_target
    ActivityKind.PLAN -> R.string.tool_kind_plan_target
    ActivityKind.SUBAGENT_SPAWN -> R.string.tool_kind_subagent_spawn_target
    ActivityKind.SUBAGENT_WAIT -> R.string.tool_kind_subagent_wait_target
    ActivityKind.WAIT_COMMAND -> R.string.tool_kind_wait_command_target
    ActivityKind.MCP -> R.string.tool_kind_mcp_target
    ActivityKind.SCRIPT -> null
    ActivityKind.OTHER -> R.string.tool_kind_other_target
    ActivityKind.SWITCH_MODE -> R.string.tool_kind_switch_mode_target
}

@StringRes
internal fun toolKindTemplateNoTargetRes(kind: ActivityKind): Int = when (kind) {
    ActivityKind.READ -> R.string.tool_kind_read
    ActivityKind.EDIT -> R.string.tool_kind_edit
    ActivityKind.CREATE -> R.string.tool_kind_create
    ActivityKind.DELETE_CLEAN -> R.string.tool_kind_delete_clean
    ActivityKind.SEARCH -> R.string.tool_kind_search
    ActivityKind.LIST -> R.string.tool_kind_list
    ActivityKind.TEST -> R.string.tool_kind_test
    ActivityKind.BUILD -> R.string.tool_kind_build
    ActivityKind.RUN -> R.string.tool_kind_run
    ActivityKind.SEND_INPUT -> R.string.tool_kind_send_input
    ActivityKind.LOGS -> R.string.tool_kind_logs
    ActivityKind.GIT_INSPECT -> R.string.tool_kind_git_inspect
    ActivityKind.GIT_WRITE -> R.string.tool_kind_git_write
    ActivityKind.INSTALL -> R.string.tool_kind_install
    ActivityKind.PROCESS -> R.string.tool_kind_process
    ActivityKind.REQUEST -> R.string.tool_kind_request
    ActivityKind.WEB_SEARCH -> R.string.tool_kind_web_search
    ActivityKind.WEB_READ -> R.string.tool_kind_web_read
    ActivityKind.BROWSER -> R.string.tool_kind_browser
    ActivityKind.DESKTOP -> R.string.tool_kind_desktop
    ActivityKind.SCREENSHOT -> R.string.tool_kind_screenshot
    ActivityKind.IMAGE -> R.string.tool_kind_image
    ActivityKind.PLAN -> R.string.tool_kind_plan
    ActivityKind.SUBAGENT_SPAWN -> R.string.tool_kind_subagent_spawn
    ActivityKind.SUBAGENT_WAIT -> R.string.tool_kind_subagent_wait
    ActivityKind.WAIT_COMMAND -> R.string.tool_kind_wait_command
    ActivityKind.MCP -> R.string.tool_kind_mcp
    ActivityKind.SCRIPT -> R.string.tool_kind_script
    ActivityKind.OTHER -> R.string.tool_kind_other
    ActivityKind.SWITCH_MODE -> R.string.tool_kind_switch_mode
}

@StringRes
internal fun toolKindCountedRes(kind: ActivityKind): Int = when (kind) {
    ActivityKind.READ -> R.string.tool_kind_read_count
    ActivityKind.EDIT -> R.string.tool_kind_edit_count
    ActivityKind.CREATE -> R.string.tool_kind_create_count
    ActivityKind.DELETE_CLEAN -> R.string.tool_kind_delete_clean_count
    ActivityKind.SEARCH -> R.string.tool_kind_search_count
    ActivityKind.LIST -> R.string.tool_kind_list_count
    ActivityKind.TEST -> R.string.tool_kind_test_count
    ActivityKind.BUILD -> R.string.tool_kind_build_count
    ActivityKind.RUN -> R.string.tool_kind_run_count
    ActivityKind.SEND_INPUT -> R.string.tool_kind_send_input_count
    ActivityKind.LOGS -> R.string.tool_kind_logs_count
    ActivityKind.GIT_INSPECT -> R.string.tool_kind_git_inspect_count
    ActivityKind.GIT_WRITE -> R.string.tool_kind_git_write_count
    ActivityKind.INSTALL -> R.string.tool_kind_install_count
    ActivityKind.PROCESS -> R.string.tool_kind_process_count
    ActivityKind.REQUEST -> R.string.tool_kind_request_count
    ActivityKind.WEB_SEARCH -> R.string.tool_kind_web_search_count
    ActivityKind.WEB_READ -> R.string.tool_kind_web_read_count
    ActivityKind.BROWSER -> R.string.tool_kind_browser_count
    ActivityKind.DESKTOP -> R.string.tool_kind_desktop_count
    ActivityKind.SCREENSHOT -> R.string.tool_kind_screenshot_count
    ActivityKind.IMAGE -> R.string.tool_kind_image_count
    ActivityKind.PLAN -> R.string.tool_kind_plan_count
    ActivityKind.SUBAGENT_SPAWN -> R.string.tool_kind_subagent_spawn_count
    ActivityKind.SUBAGENT_WAIT -> R.string.tool_kind_subagent_wait_count
    ActivityKind.WAIT_COMMAND -> R.string.tool_kind_wait_command_count
    ActivityKind.MCP -> R.string.tool_kind_mcp_count
    ActivityKind.SCRIPT -> R.string.tool_kind_script_count
    ActivityKind.OTHER -> R.string.tool_kind_other_count
    ActivityKind.SWITCH_MODE -> R.string.tool_kind_switch_mode_count
}

private fun formatKindTemplate(
    kind: ActivityKind,
    displayTarget: String?,
    strings: ToolStringResolver,
): String {
    val targetRes = if (displayTarget != null) toolKindTemplateWithTargetRes(kind) else null
    return if (targetRes != null && displayTarget != null) {
        strings.get(targetRes, displayTarget)
    } else {
        strings.get(toolKindTemplateNoTargetRes(kind))
    }
}

/** Localized display target built from raw `target`, `extraTarget`, `targetTotal`, and `originKind` (#107). */
internal fun formatToolTargetDisplay(
    activity: SemanticToolActivity,
    strings: ToolStringResolver,
): String? {
    val cleanTarget = activity.target?.trim()?.takeIf { it.isNotEmpty() }
    val cleanExtra = activity.extraTarget?.trim()?.takeIf { it.isNotEmpty() }
    val originKind = activity.originKind
    if ((activity.kind == ActivityKind.WAIT_COMMAND || activity.kind == ActivityKind.SEND_INPUT) && originKind != null) {
        return formatKindTemplate(originKind, cleanTarget, strings)
    }
    if (cleanTarget == null) return null
    val total = activity.targetTotal.toInt()
    if (total < 2) return cleanTarget
    return when {
        activity.kind == ActivityKind.READ ||
            activity.kind == ActivityKind.EDIT ||
            activity.kind == ActivityKind.CREATE ->
            strings.get(R.string.tool_target_files_more, cleanTarget, total)
        total == 2 && cleanExtra != null ->
            strings.get(R.string.tool_target_pair, cleanTarget, cleanExtra)
        total > 2 && cleanExtra != null ->
            strings.get(R.string.tool_target_pair_more, cleanTarget, cleanExtra, total)
        else ->
            strings.get(R.string.tool_target_items_more, cleanTarget, total)
    }
}

/** Localized structured [ToolDetailInfo] segment (#107). */
internal fun formatToolDetail(
    detail: ToolDetailInfo?,
    strings: ToolStringResolver,
): String? = when (detail) {
    null -> null
    is ToolDetailInfo.DiffStat -> when {
        detail.added == 0u && detail.removed == 0u -> null
        detail.removed == 0u -> strings.get(R.string.tool_detail_diff_added, detail.added.toInt())
        detail.added == 0u -> strings.get(R.string.tool_detail_diff_removed, detail.removed.toInt())
        else -> strings.get(R.string.tool_detail_diff_both, detail.added.toInt(), detail.removed.toInt())
    }
    is ToolDetailInfo.Directory -> detail.path.trim().takeIf { it.isNotEmpty() }?.let {
        strings.get(R.string.tool_detail_directory, it)
    }
    is ToolDetailInfo.Filter -> detail.pattern.trim().takeIf { it.isNotEmpty() }?.let {
        strings.get(R.string.tool_detail_filter, it)
    }
}

/** Localized template text for `(kind, target, extraTarget, targetTotal, originKind)` ignoring `intent`. */
internal fun formatToolTemplate(
    activity: SemanticToolActivity,
    strings: ToolStringResolver,
): String {
    val displayTarget = formatToolTargetDisplay(activity, strings)
    val total = activity.targetTotal.toInt()
    if (displayTarget == null && total >= 2) {
        return strings.get(toolKindCountedRes(activity.kind), total)
    }
    return formatKindTemplate(activity.kind, displayTarget, strings)
}

/** Call title = `intent` if present, else localized template (§5.2). */
internal fun formatToolCallTitle(
    activity: SemanticToolActivity,
    strings: ToolStringResolver,
): String {
    if (activity.hidden) return ""
    val cleanIntent = activity.intent?.trim()?.takeIf { it.isNotEmpty() }
    return cleanIntent ?: formatToolTemplate(activity, strings)
}

/** Single-line activity with optional ` · detail` and ` · 共 N 步` (e.g. Swarm member line, #107). */
internal fun formatToolSingleLine(
    activity: SemanticToolActivity,
    strings: ToolStringResolver,
): String {
    if (activity.hidden) return ""
    val parts = buildList {
        add(formatToolCallTitle(activity, strings))
        formatToolDetail(activity.detail, strings)?.let(this::add)
        val steps = activity.stepTotal.toInt()
        if (steps >= 2) add(strings.get(R.string.tool_steps_total, steps))
    }
    return parts.joinToString(" · ")
}

/**
 * Expanded row secondary muted line (only when adding information beyond line 1):
 * order = `template · detail · 共 N 步` (#107).
 */
internal fun formatToolSecondaryLine(
    activity: SemanticToolActivity,
    strings: ToolStringResolver,
): String? {
    if (activity.hidden) return null
    val cleanIntent = activity.intent?.trim()?.takeIf { it.isNotEmpty() }
    val template = formatToolTemplate(activity, strings)
    val detailText = formatToolDetail(activity.detail, strings)
    val steps = activity.stepTotal.toInt()
    val parts = buildList {
        if (cleanIntent != null && template.isNotEmpty() && template != cleanIntent) {
            add(template)
        }
        if (detailText != null) {
            add(detailText)
        }
        if (steps >= 2) {
            add(strings.get(R.string.tool_steps_total, steps))
        }
    }
    return parts.takeIf { it.isNotEmpty() }?.joinToString(" · ")
}

/**
 * Live title for collapsed running header, bottom response status, and fullscreen capsule (§5.2 / #32 / #107):
 * - `intent` shown as-is (no `"正在"` prefix)
 * - `Mcp` with target -> `"正在调用 {target}"`
 * - `Other` with target -> `"正在执行 {target}"`
 * - otherwise -> `"正在{template}"`
 */
internal fun formatToolLiveTitle(
    activity: SemanticToolActivity,
    strings: ToolStringResolver,
): String {
    if (activity.hidden) return ""
    val cleanIntent = activity.intent?.trim()?.takeIf { it.isNotEmpty() }
    if (cleanIntent != null) return cleanIntent
    val displayTarget = formatToolTargetDisplay(activity, strings)
    if (displayTarget != null) {
        when (activity.kind) {
            ActivityKind.MCP -> return strings.get(R.string.tool_live_mcp_target, displayTarget)
            ActivityKind.OTHER -> return strings.get(R.string.tool_live_other_target, displayTarget)
            else -> Unit
        }
    }
    return strings.get(R.string.tool_live_prefix, formatToolTemplate(activity, strings))
}

internal enum class ToolGroupState { RUNNING, COMPLETED, FAILED, INTERRUPTED }

/** One visible row inside an expanded tool group, with disambiguated Compose key and folded wait phase. */
internal sealed interface ToolGroupExpandedRow {
    val key: String

    data class Progress(
        override val key: String,
        val message: ItemInfo,
    ) : ToolGroupExpandedRow

    data class Call(
        override val key: String,
        val message: ItemInfo,
        val tool: ToolInfo,
        val effectivePhase: ToolPhase,
        val title: String,
        val secondaryLine: String?,
    ) : ToolGroupExpandedRow
}

internal data class ToolGroupPresentation(
    val state: ToolGroupState,
    val primaryText: String,
    val mutedSuffix: String?,
    val statusText: String?,
    val callCount: Int,
    val hasComputerTool: Boolean,
    val expandedRows: List<ToolGroupExpandedRow>,
) {
    val isEmpty: Boolean get() = callCount == 0 && expandedRows.isEmpty()
}

private data class VisibleCallSlot(
    val key: String,
    val message: ItemInfo,
    val tool: ToolInfo,
    var effectivePhase: ToolPhase,
)

private fun foldWaitPhaseIntoOrigin(originPhase: ToolPhase, waitPhase: ToolPhase): ToolPhase = when {
    waitPhase == ToolPhase.RUNNING -> ToolPhase.RUNNING
    waitPhase == ToolPhase.FAILED || originPhase == ToolPhase.FAILED -> ToolPhase.FAILED
    waitPhase == ToolPhase.INTERRUPTED -> ToolPhase.INTERRUPTED
    waitPhase == ToolPhase.COMPLETED && originPhase == ToolPhase.RUNNING -> ToolPhase.COMPLETED
    else -> originPhase
}

/** Disambiguates colliding item IDs by appending `#2`, `#3`, ... only when a collision occurs. */
internal fun disambiguateItemIds(items: List<ItemInfo>): List<Pair<String, ItemInfo>> {
    val used = HashSet<String>(items.size * 2)
    val counts = HashMap<String, Int>(items.size)
    return items.map { item ->
        val base = item.id
        val seen = (counts[base] ?: 0) + 1
        counts[base] = seen
        val key = if (seen == 1 && used.add(base)) {
            base
        } else {
            var suffix = maxOf(2, seen)
            var candidate = "$base#$suffix"
            while (!used.add(candidate)) {
                suffix++
                candidate = "$base#$suffix"
            }
            candidate
        }
        key to item
    }
}

internal fun buildToolGroupPresentation(
    messages: List<ItemInfo>,
    turnIntent: String?,
    strings: ToolStringResolver,
): ToolGroupPresentation {
    val keyed = disambiguateItemIds(messages)

    // 1. Collect all non-hidden tool calls and index by original call item ID for wait folding.
    val visibleSlots = mutableListOf<VisibleCallSlot>()
    val originSlotById = HashMap<String, VisibleCallSlot>()
    for ((key, message) in keyed) {
        val tool = message.tool ?: continue
        if (tool.hidden) continue
        val slot = VisibleCallSlot(key, message, tool, effectivePhase = tool.phase)
        visibleSlots.add(slot)
        // First occurrence owns the origin ID if duplicates ever appear.
        originSlotById.putIfAbsent(message.id, slot)
    }

    // 2. Fold `waitsFor != null` calls into their origin row when the origin is in this group.
    val foldedWaitKeys = HashSet<String>()
    for (slot in visibleSlots) {
        val originId = slot.tool.waitsFor?.takeIf { it.isNotEmpty() } ?: continue
        val origin = originSlotById[originId] ?: continue
        if (origin.key == slot.key) continue
        origin.effectivePhase = foldWaitPhaseIntoOrigin(origin.effectivePhase, slot.tool.phase)
        foldedWaitKeys.add(slot.key)
    }
    val displayCalls = visibleSlots.filter { it.key !in foldedWaitKeys }

    // 3. Build expanded rows (progress text + visible non-folded calls).
    val slotByKey = displayCalls.associateBy { it.key }
    val expandedRows = buildList<ToolGroupExpandedRow> {
        for ((key, message) in keyed) {
            val tool = message.tool
            if (tool == null) {
                add(ToolGroupExpandedRow.Progress(key = key, message = message))
            } else {
                val slot = slotByKey[key] ?: continue
                val activity = slot.tool.toSemanticActivity()
                add(
                    ToolGroupExpandedRow.Call(
                        key = slot.key,
                        message = slot.message,
                        tool = slot.tool,
                        effectivePhase = slot.effectivePhase,
                        title = formatToolCallTitle(activity, strings),
                        secondaryLine = formatToolSecondaryLine(activity, strings),
                    ),
                )
            }
        }
    }

    if (displayCalls.isEmpty()) {
        return ToolGroupPresentation(
            state = ToolGroupState.COMPLETED,
            primaryText = "",
            mutedSuffix = null,
            statusText = null,
            callCount = 0,
            hasComputerTool = false,
            expandedRows = expandedRows,
        )
    }

    val runningCalls = displayCalls.filter { it.effectivePhase == ToolPhase.RUNNING }
    val failedCalls = displayCalls.filter { it.effectivePhase == ToolPhase.FAILED }
    val interruptedCalls = displayCalls.filter { it.effectivePhase == ToolPhase.INTERRUPTED }

    fun substantive(list: List<VisibleCallSlot>): List<VisibleCallSlot> =
        list.filter { !isWaitActivityKind(it.tool.kind) }.ifEmpty { list }

    fun buildCompletedAggregate(calls: List<VisibleCallSlot>, preferTemplatesOnly: Boolean = false): String {
        val summaryCalls = substantive(calls)
        if (summaryCalls.size == 1 && !preferTemplatesOnly) {
            return formatToolCallTitle(summaryCalls[0].tool.toSemanticActivity(), strings)
        }
        val grouped = LinkedHashMap<ActivityKind, MutableList<VisibleCallSlot>>()
        for (slot in summaryCalls) {
            grouped.getOrPut(slot.tool.kind) { mutableListOf() }.add(slot)
        }
        val ordered = grouped.entries.sortedBy { (kind, _) -> TOOL_KIND_RANK[kind] ?: Int.MAX_VALUE }
        val shown = ordered.take(3)
        val segments = shown.map { (kind, kindCalls) ->
            if (kindCalls.size == 1) {
                val activity = kindCalls[0].tool.toSemanticActivity()
                if (preferTemplatesOnly) formatToolTemplate(activity, strings)
                else formatToolCallTitle(activity, strings)
            } else {
                strings.get(toolKindCountedRes(kind), kindCalls.size)
            }
        }
        val joined = segments.joinToString(" · ")
        return if (ordered.size > 3) {
            strings.get(R.string.tool_group_summary_more, joined, ordered.size)
        } else {
            joined
        }
    }

    fun buildCompletedHeadline(calls: List<VisibleCallSlot>): Pair<String, String?> {
        val summaryCalls = substantive(calls)
        if (summaryCalls.size == 1) {
            return formatToolCallTitle(summaryCalls[0].tool.toSemanticActivity(), strings) to null
        }
        val intents = summaryCalls.mapNotNull { it.tool.intent?.trim()?.takeIf(String::isNotEmpty) }
        if (intents.size == 1) {
            val leadIntent = intents[0]
            val aggregate = buildCompletedAggregate(summaryCalls, preferTemplatesOnly = true)
            val suffix = aggregate.takeIf { it.isNotEmpty() && it != leadIntent }
            return leadIntent to suffix
        }
        return buildCompletedAggregate(summaryCalls, preferTemplatesOnly = false) to null
    }

    val state: ToolGroupState
    val primaryText: String
    val mutedSuffix: String?
    val statusText: String?
    when {
        runningCalls.isNotEmpty() -> {
            state = ToolGroupState.RUNNING
            val active = substantive(runningCalls).last()
            val allNoIntent = displayCalls.all { it.tool.intent.isNullOrBlank() }
            val cleanTurnIntent = turnIntent?.trim()?.takeIf { it.isNotEmpty() }
            primaryText = if (allNoIntent && cleanTurnIntent != null) {
                cleanTurnIntent
            } else {
                formatToolLiveTitle(active.tool.toSemanticActivity(), strings)
            }
            mutedSuffix = null
            statusText = strings.get(R.string.tool_group_running)
        }
        failedCalls.isNotEmpty() -> {
            state = ToolGroupState.FAILED
            val lastFailed = substantive(failedCalls).last()
            primaryText = formatToolCallTitle(lastFailed.tool.toSemanticActivity(), strings)
            mutedSuffix = null
            statusText = strings.get(R.string.tool_group_failed, failedCalls.size)
        }
        interruptedCalls.isNotEmpty() -> {
            state = ToolGroupState.INTERRUPTED
            val (headline, suffix) = buildCompletedHeadline(displayCalls)
            primaryText = headline
            mutedSuffix = suffix
            statusText = strings.get(R.string.tool_group_interrupted)
        }
        else -> {
            state = ToolGroupState.COMPLETED
            val (headline, suffix) = buildCompletedHeadline(displayCalls)
            primaryText = headline
            mutedSuffix = suffix
            statusText = null
        }
    }

    return ToolGroupPresentation(
        state = state,
        primaryText = primaryText,
        mutedSuffix = mutedSuffix,
        statusText = statusText,
        callCount = displayCalls.size,
        hasComputerTool = displayCalls.any { it.tool.computer },
        expandedRows = expandedRows,
    )
}

/** Bottom ResponseFeedback live text during TOOL phase (§5.2 / board #32). */
internal fun formatResponseToolFeedbackLabel(
    activeTool: ToolActivityInfo?,
    turnIntent: String?,
    strings: ToolStringResolver,
): String {
    val visibleActive = activeTool?.takeIf { !it.hidden }
    if (visibleActive != null) {
        val live = formatToolLiveTitle(visibleActive.toSemanticActivity(), strings)
        if (live.isNotEmpty()) return live
    }
    val intent = turnIntent?.trim()?.takeIf { it.isNotEmpty() }
    if (intent != null) return intent
    return strings.get(R.string.response_working)
}

@Composable
internal fun formatToolLiveTitle(activity: ToolActivityInfo): String {
    val strings = rememberToolStringResolver()
    return formatToolLiveTitle(activity.toSemanticActivity(), strings)
}

@Composable
internal fun formatToolSingleLine(activity: ToolActivityInfo): String {
    val strings = rememberToolStringResolver()
    return formatToolSingleLine(activity.toSemanticActivity(), strings)
}
