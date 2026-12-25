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
