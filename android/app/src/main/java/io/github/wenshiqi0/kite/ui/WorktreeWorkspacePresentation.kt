package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.GitWorkspaceInfo
import io.github.wenshiqi0.kite.core.WorktreeInfo

/** The request key changes on first expansion or explicit inventory invalidation. */
internal data class WorktreeDisclosure(
    val expanded: Boolean = false,
    val request: Int = if (expanded) 1 else 0,
) {
    fun toggle() = copy(expanded = !expanded, request = request.coerceAtLeast(1))
    fun refresh() = copy(request = request + 1)
}

/** Pure presentation helpers for Git worktree badges, project session grouping, and safe removal gates. */
internal data class ProjectSessionGroup<T>(
    val key: String,
    val repoName: String?,
    val items: List<T>,
)

internal fun gitWorkspaceBadgeText(workspace: GitWorkspaceInfo): String {
    val repo = workspace.repoName.trim()
    val branch = workspace.branch.trim()
    return when {
        repo.isNotEmpty() && branch.isNotEmpty() -> "$repo@$branch"
        repo.isNotEmpty() -> repo
        else -> branch
    }
}

/**
 * Groups already-ordered session rows by Git repository while preserving Core's ordering
 * within each group and placing non-Git sessions in a trailing ungrouped section.
 */
internal fun <T> groupSessionsByProject(
    items: List<T>,
    workspaceOf: (T) -> GitWorkspaceInfo?,
): List<ProjectSessionGroup<T>> {
    if (items.isEmpty()) return emptyList()
    val grouped = linkedMapOf<String, MutableList<T>>()
    val labels = mutableMapOf<String, String>()
    val ungrouped = mutableListOf<T>()
    for (item in items) {
        val ws = workspaceOf(item)
        val key = ws?.repoRoot?.trim()?.ifEmpty { ws.repoName.trim() }.orEmpty()
        if (ws == null || key.isEmpty()) {
            ungrouped.add(item)
        } else {
            grouped.getOrPut(key) { mutableListOf() }.add(item)
            labels.putIfAbsent(key, ws.repoName.trim().ifEmpty { key })
        }
    }
    return buildList {
        for ((key, members) in grouped) {
            add(ProjectSessionGroup(key = "repo:$key", repoName = labels[key], items = members))
        }
        if (ungrouped.isNotEmpty()) {
            add(ProjectSessionGroup(key = "ungrouped", repoName = null, items = ungrouped))
        }
    }
}

/** Only unused linked worktrees may be offered for removal; main and active-session worktrees stay protected. */
internal fun canRemoveWorktreeSafely(worktree: WorktreeInfo): Boolean =
    worktree.linked && worktree.activeSessionIds.isEmpty()

/** Dirty linked worktrees require an explicit force confirmation step before calling removeWorktree(force = true). */
internal fun worktreeRequiresForceRemoval(worktree: WorktreeInfo): Boolean =
    canRemoveWorktreeSafely(worktree) && worktree.dirty

internal fun formatWorktreeDisplayPath(path: String, repoRoot: String): String {
    val clean = path.trimEnd('/')
    val root = repoRoot.trimEnd('/')
    if (clean == root) return clean.substringAfterLast('/').ifEmpty { clean }
    val parent = root.substringBeforeLast('/', "")
    if (parent.isNotEmpty() && clean.startsWith("$parent/")) {
        return clean.removePrefix("$parent/")
    }
    return clean.substringAfterLast('/').ifEmpty { clean }
}
