package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isMetaPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.ChatSkillInfo
import io.github.wenshiqi0.kite.core.SkillDraftInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors

/**
 * Hardware-keyboard shortcuts for the mobile composer (§5.6):
 * - Ctrl+/ opens the native Skill Search+List sheet (never an inline popup).
 * - Hardware-keyboard Backspace at offset 0 removes the last selected skill chip.
 * Typing `/` as ordinary text never opens any popup or rewrites the draft.
 */
internal fun handleComposerSkillHardwareKey(
    event: KeyEvent,
    fieldValue: TextFieldValue,
    canUseSkills: Boolean,
    selectedSkills: List<ChatSkillInfo>,
    skillsEnabled: Boolean,
    onOpenSheet: () -> Unit,
    onRemoveSkill: (ChatSkillInfo) -> Unit,
): Boolean {
    if (event.type != KeyEventType.KeyDown) return false
    val ctrlOnly = event.isCtrlPressed && !event.isAltPressed && !event.isMetaPressed && !event.isShiftPressed
    if (ctrlOnly && event.key == Key.Slash && canUseSkills) {
        onOpenSheet()
        return true
    }
    val hasModifier = event.isCtrlPressed || event.isAltPressed || event.isMetaPressed || event.isShiftPressed
    val isHardwareKeyboard = runCatching { event.nativeKeyEvent.device?.isVirtual == false }.getOrDefault(false)
    if (isHardwareKeyboard &&
        event.key == Key.Backspace &&
        !hasModifier &&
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

/**
 * Native mobile Search + List sheet for Skill selection (§5.6).
 * - Opens partially expanded (~60% height) with an unfocused sticky search field.
 * - Expands to full height when the search field gains focus, keeping the list above the IME.
 * - Pins selected skills in a top "已选" section.
 * - Tapping any row toggles selection and immediately closes the sheet without modifying the draft.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SkillPickerSheet(
    draft: SkillDraftInfo,
    state: SkillPickerSheetUiState,
    enabled: Boolean,
    onQueryChange: (String) -> Unit,
    onClearQuery: () -> Unit,
    onSearchFocusChange: (Boolean) -> Unit,
    onToggleSkill: (ChatSkillInfo, Boolean) -> Unit,
    onRefresh: () -> Unit,
    onDismiss: () -> Unit,
) {
    if (!state.open) return

    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val screenHeightDp = LocalConfiguration.current.screenHeightDp
    val expanded = state.searchFocused
    val sheetSizingModifier = if (expanded) {
        Modifier.fillMaxHeight()
    } else {
        Modifier.heightIn(max = (screenHeightDp * 0.56f).dp)
    }
    val sections = remember(draft.available, draft.selected, state.query) {
        partitionSkillPickerSections(draft.available, draft.selected, state.query)
    }
    val selectedPaths = remember(draft.selected) {
        draft.selected.mapTo(HashSet(draft.selected.size)) { it.path }
    }
    val refreshLabel = stringResource(R.string.skills_refresh)
    val searchHint = stringResource(R.string.skills_search)
    val clearLabel = stringResource(R.string.chat_find_clear)

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        modifier = Modifier.statusBarsPadding(),
        sheetState = sheetState,
        dragHandle = { BottomSheetDefaults.DragHandle(color = KiteColors.Outline) },
        contentWindowInsets = {
            WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom)
        },
        containerColor = KiteColors.Surface,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .then(sheetSizingModifier)
                .navigationBarsPadding()
                .imePadding()
                .nestedScroll(SheetListScrollBoundary),
        ) {
            // Title row: "Skill" + 48dp refresh button. No Done button.
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = 16.dp, end = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.skills_sheet_title),
                    fontSize = 18.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = KiteColors.Text,
                    modifier = Modifier.weight(1f),
                )
                IconButton(
                    onClick = onRefresh,
                    enabled = enabled && !draft.loading,
                    modifier = Modifier
                        .size(48.dp)
                        .semantics { contentDescription = refreshLabel },
                ) {
                    if (draft.loading && draft.available.isNotEmpty()) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(18.dp),
                            strokeWidth = 1.5.dp,
                            color = KiteColors.Running,
                        )
                    } else {
                        ProductIcon(Mark.Refresh, color = KiteColors.Muted, modifier = Modifier.size(20.dp))
                    }
                }
            }

            // Sticky search field (40dp, NOT autofocused on open)
            Surface(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 8.dp)
                    .height(40.dp),
                color = KiteColors.Field,
                shape = RoundedCornerShape(10.dp),
                border = BorderStroke(1.dp, if (state.searchFocused) KiteColors.Focus else KiteColors.Outline),
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxSize()
                        .padding(start = 12.dp, end = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    ProductIcon(Mark.Search, KiteColors.Muted, Modifier.size(16.dp))
                    BasicTextField(
                        value = state.query,
                        onValueChange = onQueryChange,
                        singleLine = true,
                        textStyle = TextStyle(color = KiteColors.Text, fontSize = 14.sp, lineHeight = 20.sp),
                        cursorBrush = SolidColor(KiteColors.Focus),
                        modifier = Modifier
                            .weight(1f)
                            .onFocusChanged { onSearchFocusChange(it.isFocused) }
                            .semantics { contentDescription = searchHint },
                        decorationBox = { inner ->
                            Box(contentAlignment = Alignment.CenterStart) {
                                if (state.query.isEmpty()) {
                                    Text(
                                        text = searchHint,
                                        color = KiteColors.Muted,
                                        fontSize = 14.sp,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                                inner()
                            }
                        },
                    )
                    if (state.query.isNotEmpty()) {
                        IconButton(
                            onClick = onClearQuery,
                            modifier = Modifier
                                .size(32.dp)
                                .semantics { contentDescription = clearLabel },
                        ) {
                            ProductIcon(Mark.Close, KiteColors.Muted, Modifier.size(15.dp))
                        }
                    }
                }
            }

            HorizontalDivider(thickness = 1.dp, color = KiteColors.Line)

            // Status banners & scrollable list
            if (draft.loading && draft.available.isEmpty()) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 16.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(16.dp),
                        strokeWidth = 2.dp,
                        color = KiteColors.Running,
                    )
                    Text(
                        text = stringResource(R.string.skills_loading),
                        color = KiteColors.Muted,
                        fontSize = 13.sp,
                    )
                }
            }

            if (draft.details.isNotBlank()) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(
                        text = stringResource(if (draft.loaded) R.string.skills_partial_error else R.string.skills_load_error),
                        color = KiteColors.Error,
                        fontSize = 12.sp,
                        modifier = Modifier.weight(1f),
                    )
                    TextButton(
                        onClick = onRefresh,
                        enabled = enabled && !draft.loading,
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                    ) {
                        Text(stringResource(R.string.retry), fontSize = 12.sp, color = KiteColors.Link)
                    }
                }
            }

            if (!draft.loading && sections.isEmpty && draft.loaded) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 24.dp, vertical = 32.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.Center,
                ) {
                    val hasQuery = state.query.isNotBlank()
                    Text(
                        text = stringResource(if (hasQuery) R.string.skills_no_match_short else R.string.skills_empty_short),
                        color = KiteColors.Muted,
                        fontSize = 14.sp,
                    )
                    if (hasQuery) {
                        Spacer(Modifier.height(8.dp))
                        TextButton(onClick = onClearQuery) {
                            Text(stringResource(R.string.skills_clear_search), color = KiteColors.Link, fontSize = 13.sp)
                        }
                    }
                }
            } else {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f, fill = expanded),
                    contentPadding = PaddingValues(start = 8.dp, end = 8.dp, top = 8.dp, bottom = 16.dp),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    if (sections.selected.isNotEmpty()) {
                        item(key = "section:selected", contentType = "header") {
                            Text(
                                text = stringResource(R.string.skills_selected_section),
                                fontSize = 12.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = KiteColors.Muted,
                                modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                            )
                        }
                        items(sections.selected, key = { "sel:${it.path}" }, contentType = { "skill" }) { skill ->
                            SkillPickerRow(
                                skill = skill,
                                isSelected = true,
                                enabled = enabled,
                                onClick = { onToggleSkill(skill, false) },
                            )
                        }
                        if (sections.remaining.isNotEmpty()) {
                            item(key = "section:divider", contentType = "divider") {
                                HorizontalDivider(
                                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                                    color = KiteColors.Line,
                                )
                            }
                        }
                    }
                    items(sections.remaining, key = { it.path }, contentType = { "skill" }) { skill ->
                        val isSelected = skill.path in selectedPaths
                        SkillPickerRow(
                            skill = skill,
                            isSelected = isSelected,
                            enabled = enabled,
                            onClick = { onToggleSkill(skill, !isSelected) },
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun SkillPickerRow(
    skill: ChatSkillInfo,
    isSelected: Boolean,
    enabled: Boolean,
    onClick: () -> Unit,
) {
    val rowShape = RoundedCornerShape(9.dp)
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 56.dp)
            .clip(rowShape)
            .background(if (isSelected) KiteColors.Selected else Color.Transparent, rowShape)
            .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
            .semantics { selected = isSelected }
            .padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        ProductIcon(
            Mark.Skill,
            color = if (isSelected) KiteColors.Link else KiteColors.Muted,
            modifier = Modifier.size(18.dp),
        )
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = skill.presentationName,
                color = KiteColors.Text,
                fontSize = 14.sp,
                lineHeight = 20.sp,
                fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Medium,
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
                modifier = Modifier.size(18.dp),
            )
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
