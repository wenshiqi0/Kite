package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.ChatSkillInfo

internal val ChatSkillInfo.presentationName: String
    get() = displayName?.takeIf { it.isNotBlank() } ?: name

internal val ChatSkillInfo.presentationDescription: String
    get() = shortDescription?.takeIf { it.isNotBlank() } ?: description

internal fun ChatSkillInfo.matchesSearch(query: String): Boolean =
    listOfNotNull(displayName, shortDescription, name, description).any {
        it.contains(query, ignoreCase = true)
    }

/** Shared ranking across desktop and mobile: name prefix, name contains, then description match. */
internal fun filterSkills(available: List<ChatSkillInfo>, query: String): List<ChatSkillInfo> {
    val search = query.trim()
    if (search.isEmpty()) return available
    val prefixMatches = mutableListOf<ChatSkillInfo>()
    val nameMatches = mutableListOf<ChatSkillInfo>()
    val descriptionMatches = mutableListOf<ChatSkillInfo>()
    for (skill in available) {
        val names = listOfNotNull(skill.displayName?.takeIf { it.isNotBlank() }, skill.name)
        when {
            names.any { it.startsWith(search, ignoreCase = true) } -> prefixMatches.add(skill)
            names.any { it.contains(search, ignoreCase = true) } -> nameMatches.add(skill)
            skill.matchesSearch(search) -> descriptionMatches.add(skill)
        }
    }
    return prefixMatches + nameMatches + descriptionMatches
}

internal data class SkillPickerSections(
    val selected: List<ChatSkillInfo>,
    val remaining: List<ChatSkillInfo>,
) {
    val isEmpty: Boolean get() = selected.isEmpty() && remaining.isEmpty()
}

/**
 * Partitions filtered skills into the pinned "已选" (selected) section and remaining choices (§5.6).
 * Preserves [filterSkills] ranking within each section.
 */
internal fun partitionSkillPickerSections(
    available: List<ChatSkillInfo>,
    selected: List<ChatSkillInfo>,
    query: String,
): SkillPickerSections {
    val selectedPaths = selected.mapTo(HashSet(selected.size)) { it.path }
    val pool = buildList {
        val seen = HashSet<String>(available.size + selected.size)
        for (skill in available) {
            if (seen.add(skill.path)) add(skill)
        }
        for (skill in selected) {
            if (seen.add(skill.path)) add(skill)
        }
    }
    val filtered = filterSkills(pool, query)
    val chosen = mutableListOf<ChatSkillInfo>()
    val rest = mutableListOf<ChatSkillInfo>()
    for (skill in filtered) {
        if (skill.path in selectedPaths) chosen.add(skill) else rest.add(skill)
    }
    return SkillPickerSections(selected = chosen, remaining = rest)
}

/**
 * Pure reducer for the mobile Skill Search+List sheet (§5.6).
 * Typing `/` in the chat composer is strictly plain text and never opens the sheet.
 */
data class SkillPickerSheetUiState(
    val open: Boolean = false,
    val query: String = "",
    val searchFocused: Boolean = false,
    val restoreImeOnClose: Boolean = false,
)

sealed interface SkillPickerAction {
    data class Open(val imeWasVisible: Boolean) : SkillPickerAction
    data object Dismiss : SkillPickerAction
    data class QueryChanged(val query: String) : SkillPickerAction
    data object ClearQuery : SkillPickerAction
    data class SearchFocusChanged(val focused: Boolean) : SkillPickerAction
    data class Selected(val skill: ChatSkillInfo) : SkillPickerAction
}

fun reduceSkillPickerSheet(
    state: SkillPickerSheetUiState,
    action: SkillPickerAction,
): SkillPickerSheetUiState = when (action) {
    is SkillPickerAction.Open -> SkillPickerSheetUiState(
        open = true,
        query = "",
        searchFocused = false,
        restoreImeOnClose = action.imeWasVisible,
    )
    SkillPickerAction.Dismiss -> state.copy(open = false, searchFocused = false)
    is SkillPickerAction.QueryChanged -> state.copy(query = action.query)
    SkillPickerAction.ClearQuery -> state.copy(query = "")
    is SkillPickerAction.SearchFocusChanged -> state.copy(searchFocused = action.focused)
    is SkillPickerAction.Selected -> state.copy(open = false, searchFocused = false)
}

/** §5.6: On mobile, typing `/` or `/abc` or `a/b` is always plain text and never triggers a popup. */
internal fun shouldTriggerSlashSkillOnMobile(@Suppress("UNUSED_PARAMETER") draft: String): Boolean = false
