package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.BlockInfo
import io.github.wenshiqi0.kite.core.ItemInfo
import io.github.wenshiqi0.kite.core.ItemRole
import io.github.wenshiqi0.kite.ui.theme.KiteColors

private const val GLOBAL_INSTRUCTIONS_HEADER = "# AGENTS.md instructions"
private const val INSTRUCTIONS_OPEN = "<INSTRUCTIONS>"
private const val INSTRUCTIONS_CLOSE = "</INSTRUCTIONS>"
private const val ENV_CONTEXT_OPEN = "<environment_context>"
private const val ENV_CONTEXT_CLOSE = "</environment_context>"

internal enum class BoundedGlobalInstructionsCheck {
    NOT_GLOBAL,
    IS_GLOBAL,
    BUDGET_EXCEEDED,
}

/** Display-only recognition of Codex's global guidance envelope, independent of its language. */
fun isGlobalInstructionsMessage(message: ItemInfo): Boolean {
    if (message.role != ItemRole.USER || message.blocks.isEmpty()) return false
    if (message.blocks.size == 1) {
        val only = message.blocks[0] as? BlockInfo.Text ?: return false
        return isGlobalInstructionsEnvelopeText(only.text)
    }
    for (block in message.blocks) {
        if (block !is BlockInfo.Text) return false
    }
    if (!startsWithGlobalInstructionsHeaderBounded(message.blocks, Int.MAX_VALUE, Int.MAX_VALUE).matchesHeader) {
        return false
    }
    return isGlobalInstructionsEnvelopeText(message.text)
}

internal data class BoundedGlobalInstructionsResult(
    val status: BoundedGlobalInstructionsCheck,
    val blocksInspected: Int,
    val charsInspected: Int,
)

/**
 * Bounded recognition for background prewarm: rejects non-header USER messages in O(1) without
 * copying `message.text`, and avoids scanning/copying multi-block or oversized messages beyond
 * [maxBlocks] / [maxChars].
 */
internal fun checkGlobalInstructionsBounded(
    message: ItemInfo,
    maxBlocks: Int,
    maxChars: Int,
): BoundedGlobalInstructionsResult {
    if (message.role != ItemRole.USER || message.blocks.isEmpty()) {
        return BoundedGlobalInstructionsResult(BoundedGlobalInstructionsCheck.NOT_GLOBAL, 0, 0)
    }
    if (maxBlocks <= 0 || maxChars <= 0) {
        return BoundedGlobalInstructionsResult(BoundedGlobalInstructionsCheck.BUDGET_EXCEEDED, 0, 0)
    }
    val headerProbe = startsWithGlobalInstructionsHeaderBounded(message.blocks, maxBlocks, maxChars)
    if (headerProbe.budgetExceeded) {
        return BoundedGlobalInstructionsResult(
            BoundedGlobalInstructionsCheck.BUDGET_EXCEEDED,
            headerProbe.blocksInspected,
            headerProbe.charsInspected,
        )
    }
    if (!headerProbe.matchesHeader) {
        return BoundedGlobalInstructionsResult(
            BoundedGlobalInstructionsCheck.NOT_GLOBAL,
            headerProbe.blocksInspected,
            headerProbe.charsInspected,
        )
    }
    if (message.blocks.size > maxBlocks) {
        return BoundedGlobalInstructionsResult(
            BoundedGlobalInstructionsCheck.BUDGET_EXCEEDED,
            maxBlocks,
            headerProbe.charsInspected,
        )
    }
    var totalChars = 0
    for (idx in message.blocks.indices) {
        val block = message.blocks[idx] as? BlockInfo.Text
            ?: return BoundedGlobalInstructionsResult(
                BoundedGlobalInstructionsCheck.NOT_GLOBAL,
                idx + 1,
                headerProbe.charsInspected,
            )
        if (idx > 0) totalChars++
        if (block.text.length > maxChars - totalChars) {
            return BoundedGlobalInstructionsResult(
                BoundedGlobalInstructionsCheck.BUDGET_EXCEEDED,
                idx + 1,
                headerProbe.charsInspected,
            )
        }
        totalChars += block.text.length
    }
    val matched = if (message.blocks.size == 1) {
        isGlobalInstructionsEnvelopeText((message.blocks[0] as BlockInfo.Text).text)
    } else {
        isGlobalInstructionsEnvelopeText(message.text)
    }
    return BoundedGlobalInstructionsResult(
        if (matched) BoundedGlobalInstructionsCheck.IS_GLOBAL else BoundedGlobalInstructionsCheck.NOT_GLOBAL,
        message.blocks.size,
        totalChars,
    )
}

private data class HeaderProbeResult(
    val matchesHeader: Boolean,
    val budgetExceeded: Boolean,
    val blocksInspected: Int,
    val charsInspected: Int,
)

private fun startsWithGlobalInstructionsHeaderBounded(
    blocks: List<BlockInfo>,
    maxBlocks: Int,
    maxChars: Int,
): HeaderProbeResult {
    var blockIndex = 0
    var charIndex = 0
    var blocksTouched = 0
    var inspectedChars = 0
    var startedHeader = false
    var matchedChars = 0
    var seenTrailingSpace = false

    fun readNextChar(): Int {
        while (blockIndex < blocks.size) {
            if (blockIndex >= maxBlocks) return -2
            if (blockIndex + 1 > blocksTouched) blocksTouched = blockIndex + 1
            val block = blocks[blockIndex] as? BlockInfo.Text ?: return -3
            val text = block.text
            if (charIndex < text.length) {
                if (inspectedChars >= maxChars) return -2
                inspectedChars++
                return text[charIndex++].code
            }
            blockIndex++
            charIndex = 0
            if (blockIndex < blocks.size) {
                if (inspectedChars >= maxChars) return -2
                inspectedChars++
                return '\n'.code
            }
        }
        return -1
    }

    while (true) {
        val code = readNextChar()
        if (code == -2) {
            return HeaderProbeResult(false, budgetExceeded = true, blocksInspected = blocksTouched, charsInspected = inspectedChars)
        }
        if (code == -3 || code == -1) {
            return HeaderProbeResult(false, budgetExceeded = false, blocksInspected = blocksTouched, charsInspected = inspectedChars)
        }
        val c = code.toChar()
        if (!startedHeader) {
            if (c.isWhitespace()) continue
            startedHeader = true
        }
        if (c == '\n') {
            return HeaderProbeResult(
                matchesHeader = matchedChars == GLOBAL_INSTRUCTIONS_HEADER.length,
                budgetExceeded = false,
                blocksInspected = blocksTouched,
                charsInspected = inspectedChars,
            )
        }
        if (!seenTrailingSpace && matchedChars < GLOBAL_INSTRUCTIONS_HEADER.length) {
            if (c != GLOBAL_INSTRUCTIONS_HEADER[matchedChars]) {
                return HeaderProbeResult(false, budgetExceeded = false, blocksInspected = blocksTouched, charsInspected = inspectedChars)
            }
            matchedChars++
        } else {
            if (!c.isWhitespace()) {
                return HeaderProbeResult(false, budgetExceeded = false, blocksInspected = blocksTouched, charsInspected = inspectedChars)
            }
            seenTrailingSpace = true
        }
    }
}

private fun isGlobalInstructionsEnvelopeText(raw: String): Boolean {
    var start = 0
    var end = raw.length
    while (start < end && raw[start].isWhitespace()) start++
    while (end > start && raw[end - 1].isWhitespace()) end--
    if (end - start < GLOBAL_INSTRUCTIONS_HEADER.length + INSTRUCTIONS_OPEN.length + INSTRUCTIONS_CLOSE.length) {
        return false
    }

    val newline = raw.indexOf('\n', start).let { if (it in start until end) it else -1 }
    if (newline < 0) return false
    var firstLineEnd = newline
    while (firstLineEnd > start && raw[firstLineEnd - 1].isWhitespace()) firstLineEnd--
    if (firstLineEnd - start != GLOBAL_INSTRUCTIONS_HEADER.length ||
        !raw.regionMatches(start, GLOBAL_INSTRUCTIONS_HEADER, 0, GLOBAL_INSTRUCTIONS_HEADER.length)
    ) {
        return false
    }

    var bodyStart = newline + 1
    while (bodyStart < end && raw[bodyStart].isWhitespace()) bodyStart++
    if (!raw.regionMatches(bodyStart, INSTRUCTIONS_OPEN, 0, INSTRUCTIONS_OPEN.length)) return false
    val closeIdx = raw.indexOf(INSTRUCTIONS_CLOSE, bodyStart + INSTRUCTIONS_OPEN.length)
    if (closeIdx < 0 || closeIdx >= end) return false

    var suffixStart = closeIdx + INSTRUCTIONS_CLOSE.length
    while (suffixStart < end && raw[suffixStart].isWhitespace()) suffixStart++
    if (suffixStart == end) return true

    val suffixLen = end - suffixStart
    if (suffixLen < ENV_CONTEXT_OPEN.length + ENV_CONTEXT_CLOSE.length) return false
    if (!raw.regionMatches(suffixStart, ENV_CONTEXT_OPEN, 0, ENV_CONTEXT_OPEN.length)) return false
    val envCloseIdx = raw.indexOf(ENV_CONTEXT_CLOSE, suffixStart + ENV_CONTEXT_OPEN.length)
    return envCloseIdx == end - ENV_CONTEXT_CLOSE.length
}

@Composable
fun GlobalInstructionsNotice() {
    Row(Modifier.fillMaxWidth().padding(horizontal = 15.dp, vertical = 4.dp), horizontalArrangement = Arrangement.Center) {
        Text(stringResource(R.string.global_instructions_loaded), color = KiteColors.Muted, fontSize = 12.sp, lineHeight = 18.sp)
    }
}
