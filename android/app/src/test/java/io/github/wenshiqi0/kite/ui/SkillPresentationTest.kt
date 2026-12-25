package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ChatSkillInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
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

    @Test fun slashTriggerDetectsStartAndWhitespaceBoundariesWithoutFalsePositives() {
        assertEquals(SlashSkillTrigger(0, 1, ""), findSlashSkillTrigger("/", 1, 1))
        assertEquals(SlashSkillTrigger(0, 4, "med"), findSlashSkillTrigger("/med", 4, 4))
        assertEquals(SlashSkillTrigger(4, 8, "med"), findSlashSkillTrigger("帮我用 /med", 8, 8))
        assertEquals(SlashSkillTrigger(6, 10, "med"), findSlashSkillTrigger("line1\n/med", 10, 10))
        assertEquals(SlashSkillTrigger(0, 4, "med"), findSlashSkillTrigger("/med world", 4, 4))
        assertEquals(SlashSkillTrigger(6, 10, "med"), findSlashSkillTrigger("hello /med world", 10, 10))

        // Reject active selections, inline punctuation/paths/URLs, trailing non-whitespace, and whitespace after query
        assertNull(findSlashSkillTrigger("/med", 1, 4))
        assertNull(findSlashSkillTrigger("", 0, 0))
        assertNull(findSlashSkillTrigger("打开/关闭", 5, 5))
        assertNull(findSlashSkillTrigger("A/B", 3, 3))
        assertNull(findSlashSkillTrigger("https://example.com", 19, 19))
        assertNull(findSlashSkillTrigger("/home/wenshiqi", 14, 14))
        assertNull(findSlashSkillTrigger("/home/wenshiqi", 5, 5))
        assertNull(findSlashSkillTrigger("/med ", 5, 5))
        assertNull(findSlashSkillTrigger("/med\n", 5, 5))
    }

    @Test fun slashTriggerRemovalPreservesSurroundingTextAndCursor() {
        assertEquals(SlashRemovalResult("", 0), removeSlashSkillTrigger("/", SlashSkillTrigger(0, 1, "")))
        assertEquals(SlashRemovalResult("", 0), removeSlashSkillTrigger("/med", SlashSkillTrigger(0, 4, "med")))
        assertEquals(SlashRemovalResult("hello ", 6), removeSlashSkillTrigger("hello /med", SlashSkillTrigger(6, 10, "med")))
        assertEquals(SlashRemovalResult("world", 0), removeSlashSkillTrigger("/med world", SlashSkillTrigger(0, 4, "med")))
        assertEquals(SlashRemovalResult("hello world", 6), removeSlashSkillTrigger("hello /med world", SlashSkillTrigger(6, 10, "med")))
        assertEquals(SlashRemovalResult("a\n", 2), removeSlashSkillTrigger("a\n/med", SlashSkillTrigger(2, 6, "med")))
        assertEquals(SlashRemovalResult("a\n\nb", 2), removeSlashSkillTrigger("a\n/med\nb", SlashSkillTrigger(2, 6, "med")))
    }

    @Test fun filterSkillsPrioritizesNamePrefixThenNameContainsThenDescription() {
        val aws = ChatSkillInfo("aws-sso-login", "Used by medeo-dev workflows", "/skills/aws/SKILL.md", null, null)
        val helper = ChatSkillInfo("my-medeo-helper", "Helper utility", "/skills/helper/SKILL.md", null, null)
        val medeo = ChatSkillInfo("medeo-dev", "Operate infrastructure", "/skills/medeo/SKILL.md", null, null)
        val ordered = filterSkills(listOf(aws, helper, medeo), "medeo")
        assertEquals(listOf("medeo-dev", "my-medeo-helper", "aws-sso-login"), ordered.map { it.name })
        assertEquals(listOf("aws-sso-login", "my-medeo-helper", "medeo-dev"), filterSkills(listOf(aws, helper, medeo), "").map { it.name })
    }

    @Test fun stepHighlightIndexWrapsCleanly() {
        assertEquals(-1, stepHighlightIndex(0, 0, 1))
        assertEquals(1, stepHighlightIndex(0, 3, 1))
        assertEquals(0, stepHighlightIndex(2, 3, 1))
        assertEquals(2, stepHighlightIndex(0, 3, -1))
        assertEquals(1, stepHighlightIndex(2, 3, -1))
    }

    @Test fun escDismissalSurvivesCursorMovementAndClearsWhenSlashDeletedOrReplaced() {
        val state = ComposerSkillSlashState()
        val slashMed = TextFieldValue("/med", TextRange(4))
        state.syncDraft(slashMed)
        assertTrue(state.isOpen(slashMed, canUseSkills = true))

        // B-1: Esc followed by Left then Right cursor moves on unchanged text must keep menu closed.
        state.dismiss(slashMed)
        assertFalse(state.isOpen(slashMed, canUseSkills = true))
        val movedLeft = TextFieldValue("/med", TextRange(3))
        state.syncDraft(movedLeft)
        assertFalse(state.isOpen(movedLeft, canUseSkills = true))
        val movedRight = TextFieldValue("/med", TextRange(4))
        state.syncDraft(movedRight)
        assertFalse(state.isOpen(movedRight, canUseSkills = true))

        // Deleting '/' clears dismissal; typing a fresh '/' reopens the menu.
        val cleared = TextFieldValue("", TextRange(0))
        state.syncDraft(cleared)
        assertTrue(state.dismissedSlashStarts.isEmpty())
        val freshSlash = TextFieldValue("/", TextRange(1))
        state.syncDraft(freshSlash)
        assertTrue(state.isOpen(freshSlash, canUseSkills = true))

        // Replacing a selection spanning the dismissed '/' also reopens the menu.
        state.dismiss(freshSlash)
        assertFalse(state.isOpen(freshSlash, canUseSkills = true))
        val selectedAll = TextFieldValue("/", TextRange(0, 1))
        state.syncDraft(selectedAll)
        val replaced = TextFieldValue("/r", TextRange(2))
        state.syncDraft(replaced)
        assertTrue(state.isOpen(replaced, canUseSkills = true))

        // B-1 (shift): Inserting/deleting text before a dismissed slash shifts dismissal without reopening.
        val prefixSlash = TextFieldValue("a /med", TextRange(6))
        state.syncDraft(prefixSlash)
        state.dismiss(prefixSlash)
        assertEquals(setOf(2), state.dismissedSlashStarts)
        state.syncDraft(TextFieldValue("a /med", TextRange(0)))
        state.syncDraft(TextFieldValue("xa /med", TextRange(1)))
        assertEquals(setOf(3), state.dismissedSlashStarts)
        val backAtEnd = TextFieldValue("xa /med", TextRange(7))
        state.syncDraft(backAtEnd)
        assertFalse(state.isOpen(backAtEnd, canUseSkills = true))

        // Deleting prefix text before the dismissed slash shifts dismissal back cleanly.
        state.syncDraft(TextFieldValue("xa /med", TextRange(1)))
        state.syncDraft(TextFieldValue("a /med", TextRange(0)))
        assertEquals(setOf(2), state.dismissedSlashStarts)
        state.syncDraft(TextFieldValue("a /med", TextRange(6)))
        assertFalse(state.isOpen(TextFieldValue("a /med", TextRange(6)), canUseSkills = true))

        // Breaking the whitespace boundary before the dismissed slash invalidates dismissal.
        state.syncDraft(TextFieldValue("a /med", TextRange(2)))
        state.syncDraft(TextFieldValue("a/med", TextRange(1)))
        assertTrue(state.dismissedSlashStarts.isEmpty())

        // Pasting '/new ' at offset 0 before dismissed '/med' shifts dismissal to '/med' and allows '/new' to open;
        // dismissing '/new' preserves '/med' dismissal across cursor bounces and only reopens a deleted+retyped slash.
        val soleSlash = TextFieldValue("/med", TextRange(4))
        state.syncDraft(soleSlash)
        state.dismiss(soleSlash)
        assertEquals(setOf(0), state.dismissedSlashStarts)
        state.syncDraft(TextFieldValue("/med", TextRange(0)))
        state.syncDraft(TextFieldValue("/new /med", TextRange(5)))
        assertEquals(setOf(5), state.dismissedSlashStarts)
        val atNewSlash = TextFieldValue("/new /med", TextRange(4))
        state.syncDraft(atNewSlash)
        assertTrue(state.isOpen(atNewSlash, canUseSkills = true))
        assertEquals("new", state.activeSlashTrigger(atNewSlash, canUseSkills = true)?.query)
        state.dismiss(atNewSlash)
        assertEquals(setOf(0, 5), state.dismissedSlashStarts)
        assertFalse(state.isOpen(atNewSlash, canUseSkills = true))
        val atOldSlash = TextFieldValue("/new /med", TextRange(9))
        state.syncDraft(atOldSlash)
        assertFalse(state.isOpen(atOldSlash, canUseSkills = true))
        state.syncDraft(atNewSlash)
        assertFalse(state.isOpen(atNewSlash, canUseSkills = true))

        // Deleting and retyping '/new' clears only its dismissal while keeping '/med' dismissed.
        state.syncDraft(TextFieldValue("/new /med", TextRange(1)))
        state.syncDraft(TextFieldValue("new /med", TextRange(0)))
        assertEquals(setOf(4), state.dismissedSlashStarts)
        state.syncDraft(TextFieldValue("/new /med", TextRange(1)))
        assertEquals(setOf(5), state.dismissedSlashStarts)
        state.syncDraft(atNewSlash)
        assertTrue(state.isOpen(atNewSlash, canUseSkills = true))
        state.syncDraft(atOldSlash)
        assertFalse(state.isOpen(atOldSlash, canUseSkills = true))

        // Picking a skill on '/new' shifts remaining dismissed '/med' to offset 0 without reopening it.
        var pickedDraft = atNewSlash
        state.syncDraft(atNewSlash)
        assertTrue(
            state.pick(
                skill = photos,
                fieldValue = atNewSlash,
                canUseSkills = true,
                skillsEnabled = true,
                selectedPaths = emptySet(),
                onDraftChange = { pickedDraft = it },
                onSelectSkill = { _, _ -> },
            ),
        )
        assertEquals("/med", pickedDraft.text)
        assertEquals(setOf(0), state.dismissedSlashStarts)
        val pickedEnd = TextFieldValue("/med", TextRange(4))
        state.syncDraft(pickedEnd)
        assertFalse(state.isOpen(pickedEnd, canUseSkills = true))
    }

    @Test fun manualOpenExitsWhenSlashFilteringStartsOrInvalidates() {
        val state = ComposerSkillSlashState()
        val empty = TextFieldValue("", TextRange(0))
        state.openManual(empty)
        assertTrue(state.isOpen(empty, canUseSkills = true))

        // B-2: Typing '/med' transitions from manual mode into slash filtering.
        val slashMed = TextFieldValue("/med", TextRange(4))
        state.syncDraft(slashMed)
        assertFalse(state.manualOpen)
        assertTrue(state.isOpen(slashMed, canUseSkills = true))

        // Space, second slash, newline, or deleting '/' now closes the menu cleanly.
        for (invalid in listOf(
            TextFieldValue("/med ", TextRange(5)),
            TextFieldValue("/med/", TextRange(5)),
            TextFieldValue("/med\n", TextRange(5)),
            TextFieldValue("", TextRange(0)),
        )) {
            state.openManual(empty)
            state.syncDraft(slashMed)
            state.syncDraft(invalid)
            assertFalse("Expected menu closed for '${invalid.text}'", state.isOpen(invalid, canUseSkills = true))
        }
    }

    @Test fun pickWhenBusyPreservesDraftAndMenuWithoutSelecting() {
        val state = ComposerSkillSlashState()
        val slashMed = TextFieldValue("/med", TextRange(4))
        state.syncDraft(slashMed)
        assertTrue(state.isOpen(slashMed, canUseSkills = true))

        var draftText = slashMed.text
        var selectedCalls = 0
        val picked = state.pick(
            skill = photos,
            fieldValue = slashMed,
            canUseSkills = true,
            skillsEnabled = false,
            selectedPaths = emptySet(),
            onDraftChange = { draftText = it.text },
            onSelectSkill = { _, _ -> selectedCalls++ },
        )
        assertFalse(picked)
        assertEquals("/med", draftText)
        assertEquals(0, selectedCalls)
        assertTrue(state.isOpen(slashMed, canUseSkills = true))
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
