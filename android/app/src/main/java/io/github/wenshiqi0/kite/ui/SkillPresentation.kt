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

data class SlashSkillTrigger(
    val start: Int,
    val end: Int,
    val query: String,
)

data class SlashRemovalResult(
    val text: String,
    val cursor: Int,
)

internal fun findSlashSkillTrigger(
    text: String,
    selectionStart: Int,
    selectionEnd: Int,
): SlashSkillTrigger? {
    if (selectionStart != selectionEnd) return null
    val cursor = selectionStart.coerceIn(0, text.length)
    if (cursor == 0) return null
    if (cursor < text.length && !text[cursor].isWhitespace()) return null
    var tokenStart = cursor
    while (tokenStart > 0 && !text[tokenStart - 1].isWhitespace()) {
        tokenStart--
    }
    if (tokenStart == cursor || text[tokenStart] != '/') return null
    val query = text.substring(tokenStart + 1, cursor)
    if (query.contains('/')) return null
    return SlashSkillTrigger(start = tokenStart, end = cursor, query = query)
}

internal fun removeSlashSkillTrigger(
    text: String,
    trigger: SlashSkillTrigger,
): SlashRemovalResult {
    val start = trigger.start.coerceIn(0, text.length)
    val end = trigger.end.coerceIn(start, text.length)
    val before = text.substring(0, start)
    var after = text.substring(end)
    if (before.isEmpty() && after.startsWith(' ')) {
        after = after.substring(1)
    } else if (before.endsWith(' ') && after.startsWith(' ')) {
        after = after.substring(1)
    }
    return SlashRemovalResult(text = before + after, cursor = before.length)
}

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

internal fun stepHighlightIndex(current: Int, count: Int, delta: Int): Int {
    if (count <= 0) return -1
    val base = if (current in 0 until count) current else 0
    return Math.floorMod(base + delta, count)
}

internal fun isDismissedSlashStillPresent(text: String, dismissedStart: Int): Boolean {
    if (dismissedStart < 0 || dismissedStart >= text.length) return false
    if (text[dismissedStart] != '/') return false
    return dismissedStart == 0 || text[dismissedStart - 1].isWhitespace()
}

private fun regionsEqual(a: String, aStart: Int, b: String, bStart: Int, length: Int): Boolean {
    if (length <= 0) return true
    return a.regionMatches(aStart, b, bStart, length)
}

internal fun reconcileDismissedSlashStarts(
    dismissedStarts: Set<Int>,
    previousText: String,
    previousSelectionStart: Int,
    previousSelectionEnd: Int,
    newText: String,
    newSelectionStart: Int,
    newSelectionEnd: Int,
): Set<Int> {
    if (dismissedStarts.isEmpty()) return emptySet()
    if (newText == previousText) return dismissedStarts
    val oldLen = previousText.length
    val newLen = newText.length
    val prevMin = minOf(previousSelectionStart, previousSelectionEnd).coerceIn(0, oldLen)
    val prevMax = maxOf(previousSelectionStart, previousSelectionEnd).coerceIn(prevMin, oldLen)
    val newMin = minOf(newSelectionStart, newSelectionEnd).coerceIn(0, newLen)
    val newMax = maxOf(newSelectionStart, newSelectionEnd).coerceIn(newMin, newLen)

    val oldEditStart: Int
    val oldEditEnd: Int
    when {
        newMin == newMax && newMax >= prevMin &&
            oldLen - prevMax == newLen - newMax &&
            regionsEqual(previousText, 0, newText, 0, prevMin) &&
            regionsEqual(previousText, prevMax, newText, newMax, oldLen - prevMax) -> {
            oldEditStart = prevMin
            oldEditEnd = prevMax
        }
        prevMin == prevMax && newMin == newMax && newMax < prevMin &&
            oldLen - prevMax == newLen - newMax &&
            regionsEqual(previousText, 0, newText, 0, newMax) &&
            regionsEqual(previousText, prevMax, newText, newMax, oldLen - prevMax) -> {
            oldEditStart = newMax
            oldEditEnd = prevMax
        }
        prevMin == prevMax && newMin == newMax && newMax == prevMin && newLen < oldLen &&
            regionsEqual(previousText, 0, newText, 0, prevMin) &&
            regionsEqual(previousText, prevMin + (oldLen - newLen), newText, prevMin, newLen - prevMin) -> {
            oldEditStart = prevMin
            oldEditEnd = prevMin + (oldLen - newLen)
        }
        else -> {
            var prefix = 0
            val minLen = minOf(oldLen, newLen)
            while (prefix < minLen && previousText[prefix] == newText[prefix]) {
                prefix++
            }
            var suffix = 0
            val maxSuffix = minOf(oldLen - prefix, newLen - prefix)
            while (suffix < maxSuffix && previousText[oldLen - 1 - suffix] == newText[newLen - 1 - suffix]) {
                suffix++
            }
            oldEditStart = prefix
            oldEditEnd = oldLen - suffix
        }
    }

    val delta = newLen - oldLen
    val next = LinkedHashSet<Int>(dismissedStarts.size)
    for (dismissedStart in dismissedStarts) {
        val mapped = when {
            dismissedStart < oldEditStart -> dismissedStart
            dismissedStart >= oldEditEnd -> dismissedStart + delta
            else -> continue
        }
        if (isDismissedSlashStillPresent(newText, mapped)) {
            next.add(mapped)
        }
    }
    return next
}
