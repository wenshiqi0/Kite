package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.GitWorkspaceInfo
import io.github.wenshiqi0.kite.core.WorktreeInfo
import org.junit.Assert.*
import org.junit.Test

class WorktreeWorkspacePresentationTest {
    private data class Row(val id: String, val workspace: GitWorkspaceInfo?)

    @Test
    fun newSessionOnlyRequestsInventoryOnFirstExpansionOrRefresh() {
        val initial = WorktreeDisclosure()
        assertFalse(initial.expanded)
        assertEquals(0, initial.request)
        val shown = initial.toggle()
        assertTrue(shown.expanded)
        assertEquals(1, shown.request)
        val folded = shown.toggle()
        assertFalse(folded.expanded)
        assertEquals(shown.request, folded.request)
        assertEquals(shown, folded.toggle())
        assertEquals(2, shown.refresh().request)
        assertEquals(1, WorktreeDisclosure(expanded = true).request)
    }

    @Test
    fun gitWorkspaceBadgeFormatsRepoAndBranchCleanly() {
        assertEquals(
            "Kite@feat/wave2",
            gitWorkspaceBadgeText(GitWorkspaceInfo("Kite", "/repo/Kite", "feat/wave2", linked = true, writeLocked = false)),
        )
        assertEquals(
            "Kite",
            gitWorkspaceBadgeText(GitWorkspaceInfo("Kite", "/repo/Kite", "", linked = false, writeLocked = false)),
        )
    }

    @Test
    fun projectGroupingPreservesCoreOrderAndPlacesNonGitSessionsLast() {
        val kiteMain = GitWorkspaceInfo("Kite", "/work/Kite", "main", linked = false, writeLocked = false)
        val kiteFeat = GitWorkspaceInfo("Kite", "/work/Kite", "feat/ui", linked = true, writeLocked = true)
        val api = GitWorkspaceInfo("api", "/work/api", "main", linked = false, writeLocked = false)
        val rows = listOf(
            Row("s1", kiteMain),
            Row("s2", null),
            Row("s3", api),
            Row("s4", kiteFeat),
            Row("s5", null),
        )

        val groups = groupSessionsByProject(rows) { it.workspace }
        assertEquals(listOf("Kite", "api", null), groups.map { it.repoName })
        assertEquals(listOf("s1", "s4"), groups[0].items.map { it.id })
        assertEquals(listOf("s3"), groups[1].items.map { it.id })
        assertEquals(listOf("s2", "s5"), groups[2].items.map { it.id })
    }

    @Test
    fun worktreeRemovalGuardsProtectMainAndActiveWorktreesAndFlagDirtyForForce() {
        val mainTree = WorktreeInfo("/work/Kite", "main", "abc1234", linked = false, dirty = false, activeSessionIds = emptyList(), writeLockedBy = null)
        val activeLinked = WorktreeInfo("/work/Kite-wt1", "feat/a", "def5678", linked = true, dirty = false, activeSessionIds = listOf("sess-1"), writeLockedBy = "sess-1")
        val cleanLinked = WorktreeInfo("/work/Kite-wt2", "feat/b", "1112223", linked = true, dirty = false, activeSessionIds = emptyList(), writeLockedBy = null)
        val dirtyLinked = WorktreeInfo("/work/Kite-wt3", "feat/c", "4445556", linked = true, dirty = true, activeSessionIds = emptyList(), writeLockedBy = null)

        assertFalse(canRemoveWorktreeSafely(mainTree))
        assertFalse(canRemoveWorktreeSafely(activeLinked))
        assertTrue(canRemoveWorktreeSafely(cleanLinked))
        assertFalse(worktreeRequiresForceRemoval(cleanLinked))
        assertTrue(canRemoveWorktreeSafely(dirtyLinked))
        assertTrue(worktreeRequiresForceRemoval(dirtyLinked))

        assertEquals("Kite", formatWorktreeDisplayPath("/work/Kite", "/work/Kite"))
        assertEquals("Kite-wt2", formatWorktreeDisplayPath("/work/Kite-wt2", "/work/Kite"))
    }
}
