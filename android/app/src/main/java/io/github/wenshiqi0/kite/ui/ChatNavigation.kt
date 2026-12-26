package io.github.wenshiqi0.kite.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Fill
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.disabled
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.ui.theme.KiteColors

/** Dropdown actions installed into `ChatTopBar.moreActions` for in-conversation find and turns. */
@Composable
fun ColumnScope.ChatNavigationActions(
    controller: ChatFindController,
    dismiss: () -> Unit,
) {
    DropdownMenuItem(
        text = { Text(stringResource(R.string.chat_find_open)) },
        leadingIcon = { ProductIcon(Mark.Search) },
        onClick = {
            dismiss()
            controller.openFind()
        },
    )
    DropdownMenuItem(
        text = { Text(stringResource(R.string.chat_turns_open)) },
        leadingIcon = { ProductIcon(Mark.Sort) },
        onClick = {
            dismiss()
            controller.openTurns()
        },
    )
}

/**
 * Compact in-conversation find bar. Focus only moves on explicit open/clear actions and never on
 * passive transcript refreshes.
 */
@Composable
fun ChatFindBar(
    controller: ChatFindController,
    hasOlder: Boolean,
    loading: Boolean,
    onContinue: () -> Unit,
) {
    if (!controller.findOpen) return

    BackHandler(enabled = controller.findOpen && !controller.turnsOpen) {
        controller.closeFind()
    }

    val focusRequester = remember { FocusRequester() }
    var focused by remember { mutableStateOf(false) }

    LaunchedEffect(controller.focusRequestToken) {
        if (controller.focusRequestToken > 0L) {
            runCatching { focusRequester.requestFocus() }
        }
    }

    val findLabel = stringResource(R.string.chat_find_open)
    val clearLabel = stringResource(R.string.chat_find_clear)
    val previousLabel = stringResource(R.string.chat_find_previous)
    val nextLabel = stringResource(R.string.chat_find_next)
    val closeLabel = stringResource(R.string.dismiss)
    val includeToolsLabel = stringResource(R.string.chat_find_include_tools)

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(KiteColors.Surface),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                Surface(
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = 40.dp),
                    color = KiteColors.Field,
                    shape = RoundedCornerShape(10.dp),
                    border = BorderStroke(1.dp, if (focused) KiteColors.Focus else KiteColors.Outline),
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(start = 10.dp, end = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        ProductIcon(Mark.Search, KiteColors.Muted, Modifier.size(16.dp))
                        BasicTextField(
                            value = controller.query,
                            onValueChange = { controller.setQuery(it, controller.includeTools) },
                            singleLine = true,
                            textStyle = TextStyle(
                                color = KiteColors.Text,
                                fontSize = 14.sp,
                                lineHeight = 20.sp,
                            ),
                            cursorBrush = SolidColor(KiteColors.Focus),
                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                            keyboardActions = KeyboardActions(
                                onSearch = {
                                    if (controller.canStep) {
                                        controller.step(forward = true)
                                    }
                                },
                            ),
                            modifier = Modifier
                                .weight(1f)
                                .padding(vertical = 8.dp)
                                .focusRequester(focusRequester)
                                .onFocusChanged { focused = it.isFocused }
                                .semantics { contentDescription = findLabel },
                            decorationBox = { inner ->
                                Box(contentAlignment = Alignment.CenterStart) {
                                    if (controller.query.isEmpty()) {
                                        Text(
                                            text = findLabel,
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
                        if (controller.query.isNotEmpty()) {
                            IconButton(
                                onClick = {
                                    controller.setQuery("", controller.includeTools)
                                    runCatching { focusRequester.requestFocus() }
                                },
                                modifier = Modifier
                                    .size(32.dp)
                                    .semantics { contentDescription = clearLabel },
                            ) {
                                ProductIcon(Mark.Close, KiteColors.Muted, Modifier.size(16.dp))
                            }
                        }
                    }
                }

                IconButton(
                    onClick = { controller.step(forward = false) },
                    enabled = controller.canStep,
                    modifier = Modifier
                        .size(40.dp)
                        .semantics { contentDescription = previousLabel },
                ) {
                    ProductIcon(
                        Mark.Chevron,
                        if (controller.canStep) KiteColors.Text else KiteColors.Muted.copy(alpha = 0.4f),
                        Modifier
                            .size(18.dp)
                            .rotate(180f),
                    )
                }

                IconButton(
                    onClick = { controller.step(forward = true) },
                    enabled = controller.canStep,
                    modifier = Modifier
                        .size(40.dp)
                        .semantics { contentDescription = nextLabel },
                ) {
                    ProductIcon(
                        Mark.Chevron,
                        if (controller.canStep) KiteColors.Text else KiteColors.Muted.copy(alpha = 0.4f),
                        Modifier.size(18.dp),
                    )
                }

                IconButton(
                    onClick = { controller.closeFind() },
                    modifier = Modifier
                        .size(40.dp)
                        .semantics { contentDescription = closeLabel },
                ) {
                    ProductIcon(Mark.Close, KiteColors.Muted, Modifier.size(18.dp))
                }
            }

            FlowRow(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
                itemVerticalAlignment = Alignment.CenterVertically,
            ) {
                val toolsActive = controller.includeTools
                Surface(
                    color = if (toolsActive) KiteColors.Selected else KiteColors.Field,
                    shape = RoundedCornerShape(8.dp),
                    border = BorderStroke(1.dp, if (toolsActive) KiteColors.Link else KiteColors.Line),
                    modifier = Modifier.toggleable(
                        value = toolsActive,
                        role = Role.Checkbox,
                        onValueChange = { enabled -> controller.setQuery(controller.query, enabled) },
                    ),
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 9.dp, vertical = 5.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                    ) {
                        ProductIcon(
                            if (toolsActive) Mark.Check else Mark.Terminal,
                            if (toolsActive) KiteColors.Link else KiteColors.Muted,
                            Modifier.size(14.dp),
                        )
                        Text(
                            text = includeToolsLabel,
                            color = if (toolsActive) KiteColors.Link else KiteColors.Muted,
                            fontSize = 12.sp,
                            fontWeight = if (toolsActive) FontWeight.Medium else FontWeight.Normal,
                            maxLines = 1,
                        )
                    }
                }

                if (controller.isSearching) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(14.dp),
                        strokeWidth = 1.5.dp,
                        color = KiteColors.Running,
                    )
                } else if (controller.trimmedQuery.isNotEmpty()) {
                    val countText = if (controller.hits.isEmpty()) {
                        stringResource(R.string.chat_find_empty)
                    } else {
                        stringResource(
                            R.string.chat_find_count,
                            (controller.selectedIndex ?: 0) + 1,
                            controller.hits.size,
                        )
                    }
                    Text(
                        text = countText,
                        color = if (controller.hits.isEmpty()) KiteColors.Error else KiteColors.Muted,
                        fontSize = 12.sp,
                        maxLines = 1,
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                    )
                }
            }

            if (hasOlder) {
                val continueBusy = loading || controller.isContinuePending
                val continueEnabled = !continueBusy && controller.trimmedQuery.isNotEmpty()
                FlowRow(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                    itemVerticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = stringResource(R.string.chat_find_loaded_only),
                        color = KiteColors.Muted,
                        fontSize = 12.sp,
                    )
                    Surface(
                        color = if (continueEnabled) KiteColors.Field else KiteColors.ToolSurface,
                        shape = RoundedCornerShape(8.dp),
                        border = BorderStroke(
                            1.dp,
                            if (continueEnabled) KiteColors.Line else KiteColors.Line.copy(alpha = 0.6f),
                        ),
                        modifier = Modifier
                            .clickable(
                                enabled = continueEnabled,
                                role = Role.Button,
                                onClick = onContinue,
                            )
                            .semantics {
                                if (!continueEnabled) disabled()
                            },
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 9.dp, vertical = 5.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            if (continueBusy) {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(12.dp),
                                    strokeWidth = 1.5.dp,
                                    color = KiteColors.Running,
                                )
                            }
                            Text(
                                text = stringResource(
                                    if (continueBusy) R.string.history_syncing else R.string.chat_find_load_older,
                                ),
                                color = if (continueEnabled) KiteColors.Link else KiteColors.Muted,
                                fontSize = 12.sp,
                                fontWeight = if (continueEnabled) FontWeight.Medium else FontWeight.Normal,
                                maxLines = 1,
                            )
                        }
                    }
                }
            }
        }
        HorizontalDivider(thickness = 1.dp, color = KiteColors.Line)
    }
}

private data class IndexedTurnStop(
    val ordinal: Int,
    val stop: TurnStop,
)

/**
 * Material 3 modal sheet displaying all loaded dialogue turns and local bookmarks.
 * Unloaded bookmarks are displayed as non-jumpable entries so they never mis-jump to a row sharing
 * the same ordinal.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ChatTurnSheet(
    controller: ChatFindController,
    onJump: (String) -> Unit,
) {
    if (!controller.turnsOpen) return

    var showBookmarksOnly by rememberSaveable(controller.conversationContext) { mutableStateOf(false) }
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val closeLabel = stringResource(R.string.dismiss)
    val allTurnsLabel = stringResource(R.string.chat_turns_open)
    val bookmarksLabel = stringResource(R.string.chat_bookmarks)

    val turns = controller.turns
    val bookmarks = controller.bookmarks
    val indexedTurns = remember(turns) {
        turns.mapIndexed { index, stop -> IndexedTurnStop(index + 1, stop) }
    }
    val loadedKeys = remember(turns) {
        turns.mapTo(HashSet(turns.size)) { it.key }
    }
    val visibleTurns = remember(indexedTurns, bookmarks, showBookmarksOnly) {
        if (showBookmarksOnly) {
            indexedTurns.filter { it.stop.key in bookmarks }
        } else {
            indexedTurns
        }
    }
    val unloadedBookmarks = remember(bookmarks, loadedKeys) {
        bookmarks.filter { it !in loadedKeys }
    }

    ModalBottomSheet(
        onDismissRequest = { controller.closeTurns() },
        sheetState = sheetState,
        contentWindowInsets = {
            WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom)
        },
        containerColor = KiteColors.Surface,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.82f)
                .padding(horizontal = 16.dp)
                .nestedScroll(SheetListScrollBoundary),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                ProductIcon(Mark.Sort, KiteColors.Link, Modifier.size(20.dp))
                Spacer(Modifier.width(8.dp))
                Text(
                    text = allTurnsLabel,
                    fontSize = 18.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = KiteColors.Text,
                    modifier = Modifier.weight(1f),
                )
                IconButton(
                    onClick = { controller.closeTurns() },
                    modifier = Modifier.semantics { contentDescription = closeLabel },
                ) {
                    ProductIcon(Mark.Close, KiteColors.Muted, Modifier.size(19.dp))
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                TurnFilterChip(
                    label = if (indexedTurns.isEmpty()) allTurnsLabel else "$allTurnsLabel · ${indexedTurns.size}",
                    active = !showBookmarksOnly,
                    onClick = { showBookmarksOnly = false },
                )
                TurnFilterChip(
                    label = if (bookmarks.isEmpty()) bookmarksLabel else "$bookmarksLabel · ${bookmarks.size}",
                    active = showBookmarksOnly,
                    leadingBookmark = true,
                    onClick = { showBookmarksOnly = true },
                )
            }

            val isEmpty = if (showBookmarksOnly) {
                visibleTurns.isEmpty() && unloadedBookmarks.isEmpty()
            } else {
                visibleTurns.isEmpty()
            }

            if (isEmpty) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = stringResource(
                            if (showBookmarksOnly) R.string.chat_bookmarks_empty else R.string.chat_turns_empty,
                        ),
                        color = KiteColors.Muted,
                        fontSize = 14.sp,
                    )
                }
            } else {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f),
                    contentPadding = PaddingValues(bottom = 20.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    items(
                        items = visibleTurns,
                        key = { it.stop.key },
                        contentType = { "turn" },
                    ) { item ->
                        val bookmarked = item.stop.key in bookmarks
                        TurnStopRow(
                            item = item,
                            bookmarked = bookmarked,
                            onSelect = {
                                controller.closeTurns()
                                controller.noteManualNavigation()
                                onJump(item.stop.key)
                            },
                            onToggleBookmark = { controller.toggleBookmark(item.stop.key) },
                        )
                    }

                    if (showBookmarksOnly && unloadedBookmarks.isNotEmpty()) {
                        items(
                            items = unloadedBookmarks,
                            key = { "unloaded:$it" },
                            contentType = { "unloaded-bookmark" },
                        ) { bookmarkKey ->
                            UnloadedBookmarkRow(
                                onRemove = { controller.toggleBookmark(bookmarkKey) },
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun TurnFilterChip(
    label: String,
    active: Boolean,
    leadingBookmark: Boolean = false,
    onClick: () -> Unit,
) {
    Surface(
        onClick = onClick,
        color = if (active) KiteColors.Selected else KiteColors.Field,
        shape = RoundedCornerShape(16.dp),
        border = BorderStroke(1.dp, if (active) KiteColors.Link else KiteColors.Line),
        modifier = Modifier.semantics { selected = active },
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            if (leadingBookmark) {
                BookmarkIcon(
                    bookmarked = active,
                    color = if (active) KiteColors.Link else KiteColors.Muted,
                    modifier = Modifier.size(14.dp),
                )
            }
            Text(
                text = label,
                fontSize = 12.sp,
                fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal,
                color = if (active) KiteColors.Link else KiteColors.Text,
                maxLines = 1,
            )
        }
    }
}

@Composable
private fun TurnStopRow(
    item: IndexedTurnStop,
    bookmarked: Boolean,
    onSelect: () -> Unit,
    onToggleBookmark: () -> Unit,
) {
    val ordinalLabel = stringResource(R.string.chat_turn_ordinal, item.ordinal)
    val bookmarkActionLabel = stringResource(
        if (bookmarked) R.string.chat_bookmark_remove else R.string.chat_bookmark_add,
    )
    val answerPreview = item.stop.answer.ifEmpty { stringResource(R.string.chat_turn_no_reply) }

    Surface(
        color = if (bookmarked) KiteColors.Selected else KiteColors.Field,
        shape = RoundedCornerShape(12.dp),
        border = BorderStroke(1.dp, if (bookmarked) KiteColors.Link else KiteColors.Line),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clickable(role = Role.Button, onClick = onSelect)
                .padding(start = 12.dp, end = 4.dp, top = 10.dp, bottom = 10.dp),
            verticalAlignment = Alignment.Top,
        ) {
            Column(
                modifier = Modifier
                    .weight(1f)
                    .padding(end = 4.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Text(
                    text = ordinalLabel,
                    color = KiteColors.Link,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.Medium,
                )
                Text(
                    text = item.stop.question,
                    color = KiteColors.Text,
                    fontSize = 14.sp,
                    lineHeight = 19.sp,
                    fontWeight = FontWeight.Medium,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = answerPreview,
                    color = KiteColors.Muted,
                    fontSize = 12.sp,
                    lineHeight = 17.sp,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            IconButton(
                onClick = onToggleBookmark,
                modifier = Modifier
                    .size(48.dp)
                    .semantics {
                        contentDescription = bookmarkActionLabel
                        selected = bookmarked
                    },
            ) {
                BookmarkIcon(
                    bookmarked = bookmarked,
                    color = if (bookmarked) KiteColors.Link else KiteColors.Muted,
                    modifier = Modifier.size(18.dp),
                )
            }
        }
    }
}

@Composable
private fun UnloadedBookmarkRow(
    onRemove: () -> Unit,
) {
    val removeLabel = stringResource(R.string.chat_bookmark_remove)
    Surface(
        color = KiteColors.ToolSurface,
        shape = RoundedCornerShape(12.dp),
        border = BorderStroke(1.dp, KiteColors.Line),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(start = 12.dp, end = 4.dp, top = 8.dp, bottom = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            BookmarkIcon(
                bookmarked = true,
                color = KiteColors.Muted,
                modifier = Modifier.size(16.dp),
            )
            Text(
                text = stringResource(R.string.chat_bookmark_unloaded),
                color = KiteColors.Muted,
                fontSize = 12.sp,
                lineHeight = 17.sp,
                modifier = Modifier.weight(1f),
            )
            IconButton(
                onClick = onRemove,
                modifier = Modifier
                    .size(48.dp)
                    .semantics { contentDescription = removeLabel },
            ) {
                ProductIcon(Mark.Close, KiteColors.Muted, Modifier.size(16.dp))
            }
        }
    }
}

@Composable
private fun BookmarkIcon(
    bookmarked: Boolean,
    color: Color,
    modifier: Modifier = Modifier,
) {
    Canvas(modifier.size(18.dp)) {
        val unit = size.width / 24f
        val path = Path().apply {
            moveTo(6f * unit, 4f * unit)
            lineTo(18f * unit, 4f * unit)
            lineTo(18f * unit, 20f * unit)
            lineTo(12f * unit, 15.5f * unit)
            lineTo(6f * unit, 20f * unit)
            close()
        }
        if (bookmarked) {
            drawPath(path, color = color, style = Fill)
        } else {
            drawPath(
                path,
                color = color,
                style = Stroke(
                    width = 1.8f * unit,
                    cap = StrokeCap.Round,
                    join = StrokeJoin.Round,
                ),
            )
        }
    }
}
