package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.ui.theme.KiteColors

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.ToolPhase
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
fun ToolGroupCard(
    group: ChatEntry.Work,
    inspect: () -> Unit,
    desktop: () -> Unit,
    desktopEnabled: Boolean = true,
    loadToolText: (suspend (String) -> String)? = null,
    turnIntent: String? = null,
) {
    val strings = rememberToolStringResolver()
    val presentation = remember(group.messages, turnIntent, strings) {
        buildToolGroupPresentation(group.messages, turnIntent, strings)
    }
    if (presentation.isEmpty) return

    var expanded by rememberSaveable(group.key) { mutableStateOf(false) }
    var selectedCallKey by rememberSaveable(group.key) { mutableStateOf<String?>(null) }
    val executing = presentation.state == ToolGroupState.RUNNING
    val statusColor = when (presentation.state) {
        ToolGroupState.RUNNING -> KiteColors.Running
        ToolGroupState.FAILED -> KiteColors.Error
        ToolGroupState.INTERRUPTED -> KiteColors.Muted
        ToolGroupState.COMPLETED -> KiteColors.Success
    }
    val toggle = stringResource(
        if (expanded) R.string.collapse_tool_group else R.string.expand_tool_group,
        presentation.callCount,
    )
    val openCallDetails = stringResource(R.string.tool_open_call_details)

    Surface(
        color = if (executing) KiteColors.RunningSurface else KiteColors.ToolSurface,
        contentColor = KiteColors.Text,
        shape = RoundedCornerShape(14.dp),
        border = BorderStroke(1.dp, if (executing) KiteColors.Running.copy(alpha = .25f) else KiteColors.Line),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column {
            Row(
                Modifier
                    .fillMaxWidth()
                    .clickable(role = Role.Button, onClickLabel = toggle) {
                        if (!expanded) inspect()
                        expanded = !expanded
                    }
                    .semantics { contentDescription = toggle }
                    .padding(start = 14.dp, end = 8.dp, top = 10.dp, bottom = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                when (presentation.state) {
                    ToolGroupState.RUNNING -> CircularProgressIndicator(
                        Modifier.size(17.dp),
                        color = statusColor,
                        strokeWidth = 1.5.dp,
                    )
                    ToolGroupState.FAILED -> ProductIcon(Mark.Alert, statusColor, Modifier.size(17.dp))
                    ToolGroupState.INTERRUPTED -> ProductIcon(Mark.Dash, statusColor, Modifier.size(17.dp))
                    ToolGroupState.COMPLETED -> ProductIcon(Mark.Check, statusColor, Modifier.size(17.dp))
                }
                val headerText = buildAnnotatedString {
                    append(presentation.primaryText)
                    presentation.mutedSuffix?.let { suffix ->
                        withStyle(SpanStyle(color = KiteColors.Muted, fontWeight = FontWeight.Normal)) {
                            append(" · ")
                            append(suffix)
                        }
                    }
                }
                Text(
                    text = headerText,
                    fontSize = 13.sp,
                    fontWeight = FontWeight.Medium,
                    lineHeight = 18.sp,
                    color = KiteColors.Text,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f).padding(horizontal = 10.dp),
                )
                presentation.statusText?.let { status ->
                    Text(
                        text = status,
                        color = statusColor,
                        fontSize = 11.sp,
                        maxLines = 1,
                        modifier = Modifier.padding(end = 8.dp),
                    )
                }
                Text(
                    text = stringResource(R.string.tool_group_count, presentation.callCount),
                    color = KiteColors.Muted,
                    fontSize = 11.sp,
                    maxLines = 1,
                )
                if (shouldShowDesktopTakeoverChip(presentation.hasComputerTool, desktopEnabled)) {
                    DesktopTakeoverChip(onClick = desktop, modifier = Modifier.padding(start = 6.dp))
                }
                ProductIcon(
                    Mark.Chevron,
                    KiteColors.Muted,
                    Modifier.padding(horizontal = 10.dp).size(16.dp).rotate(if (expanded) 180f else 0f),
                )
            }
            if (expanded) {
                HorizontalDivider(color = KiteColors.Line)
                // Even a turn with hundreds of calls occupies one bounded timeline row.
                LazyColumn(
                    Modifier.fillMaxWidth().heightIn(max = 320.dp),
                    contentPadding = PaddingValues(10.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    items(
                        items = presentation.expandedRows,
                        key = { it.key },
                        contentType = { if (it is ToolGroupExpandedRow.Progress) "progress" else "call" },
                    ) { row ->
                        when (row) {
                            is ToolGroupExpandedRow.Progress -> MarkdownMessage(
                                text = row.message.text,
                                color = KiteColors.Muted,
                                size = 12f,
                                streaming = false,
                                onInspect = inspect,
                                modifier = Modifier.padding(horizontal = 8.dp, vertical = 5.dp),
                            )
                            is ToolGroupExpandedRow.Call -> Row(
                                Modifier
                                    .fillMaxWidth()
                                    .clickable(role = Role.Button, onClickLabel = openCallDetails) {
                                        inspect()
                                        selectedCallKey = row.key
                                    }
                                    .padding(8.dp),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                ProductIcon(
                                    if (row.tool.computer) Mark.Monitor else Mark.Terminal,
                                    if (row.effectivePhase == ToolPhase.FAILED) KiteColors.Error else KiteColors.Muted,
                                    Modifier.size(16.dp),
                                )
                                Column(
                                    Modifier.weight(1f).padding(horizontal = 8.dp),
                                    verticalArrangement = Arrangement.spacedBy(2.dp),
                                ) {
                                    Text(
                                        text = row.title,
                                        fontSize = 13.sp,
                                        lineHeight = 18.sp,
                                        color = KiteColors.Text,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                    row.secondaryLine?.let { secondary ->
                                        Text(
                                            text = secondary,
                                            fontSize = 12.sp,
                                            lineHeight = 16.sp,
                                            color = KiteColors.Muted,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                }
                                when (row.effectivePhase) {
                                    ToolPhase.RUNNING -> CircularProgressIndicator(
                                        Modifier.size(12.dp),
                                        color = KiteColors.Running,
                                        strokeWidth = 1.2.dp,
                                    )
                                    ToolPhase.COMPLETED -> ProductIcon(Mark.Check, KiteColors.Success, Modifier.size(13.dp))
                                    ToolPhase.FAILED -> ProductIcon(Mark.Alert, KiteColors.Error, Modifier.size(13.dp))
                                    ToolPhase.INTERRUPTED -> ProductIcon(Mark.Dash, KiteColors.Muted, Modifier.size(13.dp))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    val selectedRow = presentation.expandedRows
        .filterIsInstance<ToolGroupExpandedRow.Call>()
        .find { it.key == selectedCallKey }
    selectedRow?.let { row ->
        val tool = row.tool
        AlertDialog(
            onDismissRequest = { selectedCallKey = null },
            title = { Text(row.title) },
            text = {
                val inputFile = tool.argumentsFileId
                val outputFile = tool.outputFileId
                var loadedInput by remember(inputFile) { mutableStateOf<String?>(null) }
                var loadedOutput by remember(outputFile) { mutableStateOf<String?>(null) }
                var failed by remember(inputFile, outputFile) { mutableStateOf(false) }
                var retry by remember { mutableIntStateOf(0) }
                val deferred = inputFile != null || outputFile != null
                LaunchedEffect(inputFile, outputFile, retry) {
                    if (!deferred) return@LaunchedEffect
                    failed = false
                    try {
                        val read = requireNotNull(loadToolText)
                        if (inputFile != null && loadedInput == null) {
                            loadedInput = withContext(Dispatchers.IO) { read(inputFile) }
                        }
                        if (outputFile != null && loadedOutput == null) {
                            loadedOutput = withContext(Dispatchers.IO) { read(outputFile) }
                        }
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        failed = true
                    }
                }
                val input = if (inputFile == null) tool.arguments else loadedInput.orEmpty()
                val result = if (outputFile == null) tool.output else loadedOutput.orEmpty()
                val arguments = remember(input) { literalChunks(input) }
                val output = remember(result) { literalChunks(result) }
                val loading = !failed && ((inputFile != null && loadedInput == null) ||
                    (outputFile != null && loadedOutput == null))
                SelectionContainer {
                    LazyColumn(Modifier.heightIn(max = 440.dp)) {
                        if (failed) item(key = "load-error") {
                            Text(stringResource(R.string.attachment_preview_failed), color = KiteColors.Error)
                            TextButton(onClick = { retry++ }) { Text(stringResource(R.string.retry)) }
                        }
                        if (loading) item(key = "loading") {
                            CircularProgressIndicator(Modifier.padding(8.dp).size(18.dp))
                        }
                        if (tool.name.isNotBlank()) item(key = "name") {
                            Text(tool.name, color = KiteColors.Muted, fontSize = 12.sp, modifier = Modifier.padding(bottom = 8.dp))
                        }
                        item(key = "arguments-heading") {
                            Text(stringResource(R.string.tool_arguments), color = KiteColors.Muted, fontSize = 12.sp)
                        }
                        itemsIndexed(arguments, key = { i, _ -> "arguments-$i" }, contentType = { _, _ -> "literal" }) { _, chunk ->
                            Text(chunk.removeSuffix("\n"), fontFamily = FontFamily.Monospace, fontSize = 12.sp)
                        }
                        if (result.isNotBlank()) {
                            item(key = "output-heading") {
                                Text(
                                    stringResource(R.string.tool_output),
                                    color = KiteColors.Muted,
                                    fontSize = 12.sp,
                                    modifier = Modifier.padding(top = 16.dp),
                                )
                            }
                            itemsIndexed(output, key = { i, _ -> "output-$i" }, contentType = { _, _ -> "literal" }) { _, chunk ->
                                Text(chunk.removeSuffix("\n"), fontFamily = FontFamily.Monospace, fontSize = 12.sp)
                            }
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { selectedCallKey = null }) { Text(stringResource(R.string.dismiss)) }
            },
        )
    }
}

/** Preserve the literal data while bounding each laid-out paragraph, including very long lines. */
internal fun literalChunks(text: String): List<String> {
    val result = ArrayList<String>()
    var start = 0
    while (start < text.length) {
        var end = minOf(start + 1024, text.length)
        if (end < text.length) {
            val newline = text.lastIndexOf('\n', end - 1)
            if (newline >= start) end = newline + 1
            if (Character.isHighSurrogate(text[end - 1]) && Character.isLowSurrogate(text[end])) end--
        }
        result.add(text.substring(start, end))
        start = end
    }
    return result
}
