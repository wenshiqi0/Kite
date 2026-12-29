package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ChatSkillInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import org.junit.Assert.*
import org.junit.Test

class SkillPresentationTest {
    private val photos = ChatSkillInfo(
        name = "app-69312da8e4dc81919370cb86fd172b6c:adobe-batch-edit-photos",
        description = "Use this skill whenever the user wants visual cohesion",
        path = "/skills/photos/SKILL.md",
        displayName = "Batch edit photos",
        shortDescription = "Apply a consistent look across photos",
    )

    @Test fun friendlyMetadataIsShownAndSearchable() {
        assertEquals("Batch edit photos", photos.presentationName)
        assertEquals("Apply a consistent look across photos", photos.presentationDescription)
        assertTrue(photos.matchesSearch("BATCH EDIT"))
        assertTrue(photos.matchesSearch("consistent look"))
        assertTrue(photos.matchesSearch("app-69312"))
        assertTrue(photos.matchesSearch("visual cohesion"))
        assertFalse(photos.matchesSearch("mockups"))
    }

    @Test fun absentOrBlankMetadataFallsBackToOriginalFields() {
        for (empty in listOf(null, "", " \n\t")) {
            val legacy = photos.copy(displayName = empty, shortDescription = empty)
            assertEquals(photos.name, legacy.presentationName)
            assertEquals(photos.description, legacy.presentationDescription)
        }
    }

    @Test fun slashInputNeverTriggersPopupOnMobile() {
        for (draft in listOf("/", "/abc", "/medeo", "帮我用 /med", "a/b", "https://example.com", "/home/user")) {
            assertFalse("Mobile must treat '$draft' as plain text", shouldTriggerSlashSkillOnMobile(draft))
        }
    }

    @Test fun filterSkillsPrioritizesNamePrefixThenNameContainsThenDescription() {
        val aws = ChatSkillInfo("aws-sso-login", "Used by medeo-dev workflows", "/skills/aws/SKILL.md", null, null)
        val helper = ChatSkillInfo("my-medeo-helper", "Helper utility", "/skills/helper/SKILL.md", null, null)
        val medeo = ChatSkillInfo("medeo-dev", "Operate infrastructure", "/skills/medeo/SKILL.md", null, null)
        val ordered = filterSkills(listOf(aws, helper, medeo), "medeo")
        assertEquals(listOf("medeo-dev", "my-medeo-helper", "aws-sso-login"), ordered.map { it.name })
        assertEquals(listOf("aws-sso-login", "my-medeo-helper", "medeo-dev"), filterSkills(listOf(aws, helper, medeo), "").map { it.name })
    }

    @Test fun partitionSkillPickerSectionsPinsSelectedSkillsAndPreservesRanking() {
        val report = ChatSkillInfo("report", "Weekly summary", "/skills/report/SKILL.md", "项目进展报告", "汇总本周进展")
        val review = ChatSkillInfo("review", "Code review", "/skills/review/SKILL.md", null, null)
        val release = ChatSkillInfo("release", "Prepare release", "/skills/release/SKILL.md", null, null)
        val sections = partitionSkillPickerSections(
            available = listOf(report, review, release),
            selected = listOf(review),
            query = "",
        )
        assertEquals(listOf(review), sections.selected)
        assertEquals(listOf(report, release), sections.remaining)

        val filtered = partitionSkillPickerSections(
            available = listOf(report, review, release),
            selected = listOf(review),
            query = "re",
        )
        assertEquals(listOf(review), filtered.selected)
        assertEquals(listOf(report, release), filtered.remaining)

        val unmatched = partitionSkillPickerSections(
            available = listOf(report, review, release),
            selected = listOf(review),
            query = "zzz",
        )
        assertTrue(unmatched.isEmpty)
    }

    @Test fun skillPickerSheetReducerHandlesOpenSearchSelectAndDismiss() {
        var state = SkillPickerSheetUiState()
        assertFalse(state.open)

        // Open records prior IME visibility and never autofocuses search.
        state = reduceSkillPickerSheet(state, SkillPickerAction.Open(imeWasVisible = true))
        assertTrue(state.open)
        assertEquals("", state.query)
        assertFalse(state.searchFocused)
        assertTrue(state.restoreImeOnClose)

        // Focus & search update cleanly.
        state = reduceSkillPickerSheet(state, SkillPickerAction.SearchFocusChanged(true))
        assertTrue(state.searchFocused)
        state = reduceSkillPickerSheet(state, SkillPickerAction.QueryChanged("photo"))
        assertEquals("photo", state.query)
        state = reduceSkillPickerSheet(state, SkillPickerAction.ClearQuery)
        assertEquals("", state.query)

        // Selecting a skill closes the sheet and clears search focus while preserving restoreImeOnClose.
        state = reduceSkillPickerSheet(state, SkillPickerAction.Selected(photos))
        assertFalse(state.open)
        assertFalse(state.searchFocused)
        assertTrue(state.restoreImeOnClose)

        // Opening when IME was hidden does not ask to restore IME on close.
        state = reduceSkillPickerSheet(state, SkillPickerAction.Open(imeWasVisible = false))
        assertTrue(state.open)
        assertFalse(state.restoreImeOnClose)
        state = reduceSkillPickerSheet(state, SkillPickerAction.Dismiss)
        assertFalse(state.open)
    }

    @Test fun onlyPureSkillContextLeavesTheUserBubbleAndOrdinaryTextStaysUnchanged() {
        val skill = BlockInfo.SkillContext("report", "/skills/report/SKILL.md", "# Report")
        val item = ItemInfo("context", ItemRole.USER, listOf(skill), false, null)
        assertTrue(item.isSkillContextOnly)
        assertFalse(item.copy(blocks = emptyList()).isSkillContextOnly)
        val ordinary = BlockInfo.Text("\$report\n\nPlease check the tests.")
        val mixed = item.copy(blocks = listOf(skill, ordinary))
        assertFalse(mixed.isSkillContextOnly)
        assertEquals(ordinary.text, mixed.text)
        assertEquals(ordinary.text, item.copy(blocks = listOf(ordinary)).text)
    }
}
