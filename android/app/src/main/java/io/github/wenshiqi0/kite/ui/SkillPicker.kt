package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isMetaPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.ChatSkillInfo
import io.github.wenshiqi0.kite.core.SkillDraftInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors

@Stable
class ComposerSkillSlashState(initialDraft: String = "") {
    var manualOpen by mutableStateOf(false)
        private set
    var dismissedSlashStarts by mutableStateOf<Set<Int>>(emptySet())
        private set
    var highlightedPath by mutableStateOf<String?>(null)
        private set
    var highlightScrollToken by mutableIntStateOf(0)
        private set
    private var lastText: String = initialDraft
    private var lastSelectionStart: Int = initialDraft.length
    private var lastSelectionEnd: Int = initialDraft.length

    fun syncDraft(fieldValue: TextFieldValue) {
        val textChanged = fieldValue.text != lastText
        dismissedSlashStarts = reconcileDismissedSlashStarts(
            dismissedStarts = dismissedSlashStarts,
            previousText = lastText,
            previousSelectionStart = lastSelectionStart,
            previousSelectionEnd = lastSelectionEnd,
            newText = fieldValue.text,
            newSelectionStart = fieldValue.selection.start,
            newSelectionEnd = fieldValue.selection.end,
        )
        if (textChanged) {
            manualOpen = false
        }
        lastText = fieldValue.text
        lastSelectionStart = fieldValue.selection.start
        lastSelectionEnd = fieldValue.selection.end
    }

    fun activeSlashTrigger(fieldValue: TextFieldValue, canUseSkills: Boolean): SlashSkillTrigger? {
        if (!canUseSkills) return null
        val raw = findSlashSkillTrigger(
            fieldValue.text,
            fieldValue.selection.start,
            fieldValue.selection.end,
        ) ?: return null
        return if (raw.start in dismissedSlashStarts) null else raw
    }

    fun isOpen(fieldValue: TextFieldValue, canUseSkills: Boolean): Boolean =
        canUseSkills && (manualOpen || activeSlashTrigger(fieldValue, canUseSkills) != null)

    fun highlightedIndex(matches: List<ChatSkillInfo>): Int {
        if (matches.isEmpty()) return -1
        val idx = highlightedPath?.let { path -> matches.indexOfFirst { it.path == path } } ?: -1
        return if (idx >= 0) idx else 0
    }

    fun openManual(fieldValue: TextFieldValue = TextFieldValue("")) {
        lastText = fieldValue.text
        lastSelectionStart = fieldValue.selection.start
        lastSelectionEnd = fieldValue.selection.end
        val raw = findSlashSkillTrigger(
            fieldValue.text,
            fieldValue.selection.start,
            fieldValue.selection.end,
        )
        if (raw != null) {
            dismissedSlashStarts = dismissedSlashStarts - raw.start
        }
        manualOpen = raw == null
    }

    fun dismiss(fieldValue: TextFieldValue) {
        val raw = findSlashSkillTrigger(
            fieldValue.text,
            fieldValue.selection.start,
            fieldValue.selection.end,
        )
        if (raw != null) {
            dismissedSlashStarts = dismissedSlashStarts + raw.start
        }
        lastText = fieldValue.text
        lastSelectionStart = fieldValue.selection.start
        lastSelectionEnd = fieldValue.selection.end
        manualOpen = false
    }

    fun close() {
        manualOpen = false
        highlightedPath = null
    }

    fun moveHighlight(matches: List<ChatSkillInfo>, delta: Int) {
        val next = stepHighlightIndex(highlightedIndex(matches), matches.size, delta)
        if (next in matches.indices) {
            highlightedPath = matches[next].path
            highlightScrollToken++
        }
    }

    fun pick(
        skill: ChatSkillInfo,
        fieldValue: TextFieldValue,
        canUseSkills: Boolean,
        skillsEnabled: Boolean,
        selectedPaths: Set<String>,
        onDraftChange: (TextFieldValue) -> Unit,
        onSelectSkill: (ChatSkillInfo, Boolean) -> Unit,
    ): Boolean {
        if (!canUseSkills || !skillsEnabled) return false
        val trigger = activeSlashTrigger(fieldValue, canUseSkills)
        if (trigger != null) {
            val cleaned = removeSlashSkillTrigger(fieldValue.text, trigger)
            val removedEnd = trigger.start + (fieldValue.text.length - cleaned.text.length)
            dismissedSlashStarts = reconcileDismissedSlashStarts(
                dismissedStarts = dismissedSlashStarts,
                previousText = fieldValue.text,
                previousSelectionStart = trigger.start,
                previousSelectionEnd = removedEnd,
                newText = cleaned.text,
                newSelectionStart = cleaned.cursor,
                newSelectionEnd = cleaned.cursor,
            )
            val nextValue = TextFieldValue(cleaned.text, TextRange(cleaned.cursor))
            lastText = nextValue.text
            lastSelectionStart = nextValue.selection.start
            lastSelectionEnd = nextValue.selection.end
            onDraftChange(nextValue)
            if (skill.path !in selectedPaths) {
                onSelectSkill(skill, true)
            }
        } else {
            onSelectSkill(skill, skill.path !in selectedPaths)
        }
        close()
        return true
    }

    fun handlePreviewKey(
        event: KeyEvent,
        fieldValue: TextFieldValue,
        canUseSkills: Boolean,
        matches: List<ChatSkillInfo>,
        selectedSkills: List<ChatSkillInfo>,
        skillsEnabled: Boolean,
        onPick: (ChatSkillInfo) -> Unit,
        onRemoveSkill: (ChatSkillInfo) -> Unit,
    ): Boolean {
        if (event.type != KeyEventType.KeyDown) return false
        val hasModifier = event.isCtrlPressed || event.isAltPressed || event.isMetaPressed || event.isShiftPressed
        if (isOpen(fieldValue, canUseSkills)) {
            if (event.key == Key.Escape) {
                dismiss(fieldValue)
                return true
            }
            if (fieldValue.composition == null && !hasModifier) {
                when (event.key) {
                    Key.DirectionDown -> {
                        if (matches.isNotEmpty()) moveHighlight(matches, +1)
                        return true
                    }
                    Key.DirectionUp -> {
                        if (matches.isNotEmpty()) moveHighlight(matches, -1)
                        return true
                    }
                    Key.Enter, Key.NumPadEnter, Key.Tab -> {
                        val idx = highlightedIndex(matches)
                        if (idx in matches.indices) {
                            if (skillsEnabled) {
                                onPick(matches[idx])
                            }
                            return true
                        }
                    }
                }
            }
            return false
        }
        if (event.key == Key.Backspace && !hasModifier &&
            fieldValue.composition == null &&
            fieldValue.selection.collapsed &&
            fieldValue.selection.start == 0 &&
            selectedSkills.isNotEmpty() &&
            skillsEnabled
        ) {
            onRemoveSkill(selectedSkills.last())
            return true
        }
        return false
    }
}

@Composable
fun SkillSlashMenuScrim(
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Box(
        modifier = modifier
            .fillMaxSize()
            .clickable(
                interactionSource = remember { MutableInteractionSource() },
                indication = null,
                onClick = onDismiss,
            ),
    )
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun SkillSlashMenu(
    draft: SkillDraftInfo,
    query: String,
    highlightedIndex: Int,
    highlightScrollToken: Int,
    enabled: Boolean,
    onPick: (ChatSkillInfo) -> Unit,
    onRefresh: () -> Unit,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val matches = remember(draft.available, query) { filterSkills(draft.available, query) }
    val selectedPaths = remember(draft.selected) { draft.selected.map { it.path }.toSet() }
    val listState = rememberLazyListState()
    val refreshLabel = stringResource(R.string.skills_refresh)
    val dismissLabel = stringResource(R.string.dismiss)

    LaunchedEffect(highlightScrollToken, matches.size) {
        if (highlightScrollToken > 0 && highlightedIndex in matches.indices) {
            val visible = listState.layoutInfo.visibleItemsInfo
            val fullyVisible = visible.any {
                it.index == highlightedIndex &&
                    it.offset >= listState.layoutInfo.viewportStartOffset &&
                    it.offset + it.size <= listState.layoutInfo.viewportEndOffset
            }
            if (!fullyVisible) {
                listState.scrollToItem(highlightedIndex)
            }
        }
    }

    Surface(
        modifier = modifier
            .widthIn(max = 680.dp)
            .fillMaxWidth()
            .padding(horizontal = 10.dp, vertical = 6.dp),
        color = KiteColors.Surface,
        shape = RoundedCornerShape(16.dp),
        border = BorderStroke(1.dp, KiteColors.Outline),
        shadowElevation = 8.dp,
    ) {
        Column(Modifier.fillMaxWidth()) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = 12.dp, end = 4.dp, top = 4.dp, bottom = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                ProductIcon(Mark.Skill, color = KiteColors.Link, modifier = Modifier.size(15.dp))
                Text(
                    text = if (query.isBlank()) stringResource(R.string.skills_title) else "/$query",
                    color = KiteColors.Text,
                    style = MaterialTheme.typography.labelLarge,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                if (draft.loading && draft.available.isNotEmpty()) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(14.dp),
                        strokeWidth = 1.5.dp,
                        color = KiteColors.Running,
                    )
                }
                IconButton(
                    onClick = onRefresh,
                    enabled = enabled && !draft.loading,
                    modifier = Modifier
                        .size(34.dp)
                        .semantics { contentDescription = refreshLabel },
                ) {
                    ProductIcon(Mark.Refresh, color = KiteColors.Muted, modifier = Modifier.size(16.dp))
                }
                IconButton(
                    onClick = onDismiss,
                    modifier = Modifier
                        .size(34.dp)
                        .semantics { contentDescription = dismissLabel },
                ) {
                    ProductIcon(Mark.Close, color = KiteColors.Muted, modifier = Modifier.size(15.dp))
                }
            }
            HorizontalDivider(thickness = 1.dp, color = KiteColors.Line)
            if (draft.loading && draft.available.isEmpty()) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 14.dp, vertical = 14.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(16.dp),
                        strokeWidth = 2.dp,
                        color = KiteColors.Running,
                    )
                    Text(
                        text = stringResource(R.string.skills_loading),
                        modifier = Modifier.padding(start = 10.dp),
                        color = KiteColors.Muted,
                        fontSize = 13.sp,
                    )
                }
            }
            if (draft.details.isNotBlank()) {
                Text(
                    text = stringResource(if (draft.loaded) R.string.skills_partial_error else R.string.skills_load_error),
                    color = KiteColors.Error,
                    fontSize = 12.sp,
                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 8.dp),
                )
            }
            if (!draft.loading && matches.isEmpty() && draft.loaded) {
                Text(
                    text = stringResource(if (query.isBlank()) R.string.skills_empty else R.string.skills_no_match),
                    color = KiteColors.Muted,
                    fontSize = 13.sp,
                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 14.dp),
                )
            }
            if (matches.isNotEmpty()) {
                LazyColumn(
                    state = listState,
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(max = 240.dp),
                    contentPadding = PaddingValues(horizontal = 6.dp, vertical = 6.dp),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    itemsIndexed(matches, key = { _, skill -> skill.path }) { index, skill ->
                        val isHighlighted = index == highlightedIndex
                        val isSelected = skill.path in selectedPaths
                        val rowShape = RoundedCornerShape(10.dp)
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(rowShape)
                                .background(if (isHighlighted) KiteColors.Selected else Color.Transparent, rowShape)
                                .clickable(enabled = enabled, role = Role.Button) { onPick(skill) }
                                .semantics { selected = isHighlighted }
                                .padding(horizontal = 10.dp, vertical = 9.dp),
                            verticalAlignment = Alignment.Top,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Box(
                                modifier = Modifier
                                    .width(3.dp)
                                    .height(18.dp)
                                    .padding(top = 2.dp)
                                    .background(
                                        if (isHighlighted) KiteColors.Focus else Color.Transparent,
                                        RoundedCornerShape(2.dp),
                                    ),
                            )
                            ProductIcon(
                                Mark.Skill,
                                color = if (isSelected || isHighlighted) KiteColors.Link else KiteColors.Muted,
                                modifier = Modifier.padding(top = 2.dp).size(15.dp),
                            )
                            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Text(
                                    text = skill.presentationName,
                                    color = KiteColors.Text,
                                    style = MaterialTheme.typography.titleSmall,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                Text(
                                    text = skill.presentationDescription.ifBlank { stringResource(R.string.skills_no_description) },
                                    color = KiteColors.Muted,
                                    fontSize = 12.sp,
                                    lineHeight = 16.sp,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            if (isSelected) {
                                ProductIcon(
                                    Mark.Check,
                                    color = KiteColors.Link,
                                    modifier = Modifier.padding(top = 2.dp).size(16.dp),
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun InBoxSkillChips(
    skills: List<ChatSkillInfo>,
    enabled: Boolean,
    remove: (ChatSkillInfo) -> Unit,
    modifier: Modifier = Modifier,
) {
    if (skills.isEmpty()) return
    Box(
        modifier = modifier
            .fillMaxWidth()
            .heightIn(max = 76.dp)
            .verticalScroll(rememberScrollState()),
    ) {
        FlowRow(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            skills.forEach { skill ->
                val removeDescription = stringResource(R.string.skills_remove, skill.presentationName)
                val shape = RoundedCornerShape(10.dp)
                Surface(
                    color = KiteColors.Selected,
                    shape = shape,
                    border = BorderStroke(1.dp, KiteColors.Link.copy(alpha = 0.35f)),
                    modifier = Modifier
                        .clip(shape)
                        .clickable(enabled = enabled, role = Role.Button) { remove(skill) }
                        .semantics { contentDescription = removeDescription },
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                    ) {
                        ProductIcon(Mark.Skill, color = KiteColors.Link, modifier = Modifier.size(13.dp))
                        Text(
                            text = skill.presentationName,
                            color = KiteColors.Text,
                            fontSize = 13.sp,
                            fontWeight = FontWeight.Medium,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.widthIn(max = 180.dp),
                        )
                        ProductIcon(Mark.Close, color = KiteColors.Muted, modifier = Modifier.size(12.dp))
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun MessageSkillTags(names: List<String>, modifier: Modifier = Modifier) {
    FlowRow(
        modifier,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
        verticalArrangement = Arrangement.spacedBy(5.dp),
    ) {
        names.forEach { name ->
            Surface(
                color = KiteColors.Accent.copy(alpha = .1f),
                shape = RoundedCornerShape(8.dp),
                border = BorderStroke(1.dp, KiteColors.Accent.copy(alpha = .32f)),
            ) {
                Row(
                    Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                ) {
                    ProductIcon(Mark.Skill, color = KiteColors.Accent, modifier = Modifier.size(14.dp))
                    Text(
                        name,
                        color = KiteColors.Text,
                        style = MaterialTheme.typography.labelMedium,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }
    }
}
