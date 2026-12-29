package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.ui.theme.KiteColors

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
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
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.ToolInfo
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
fun ToolGroupCard(
    group: ChatEntry.Work,
    working: Boolean,
    inspect: () -> Unit,
    desktop: () -> Unit,
    desktopEnabled: Boolean = true,
    loadToolText: (suspend (String) -> String)? = null,
) {
    var expanded by rememberSaveable(group.key) { mutableStateOf(false) }
    var selectedCall by rememberSaveable(group.key) { mutableStateOf<String?>(null) }
    val calls = group.calls
    val running = calls.lastOrNull { it.tool?.complete == false }
    val failed = calls.count { it.tool?.failed == true }
    val executing = running != null && working
    val (status, color) = when {
        executing -> stringResource(R.string.tool_group_running) to KiteColors.Running
        failed > 0 -> stringResource(R.string.tool_group_failed, failed) to KiteColors.Error
        running != null -> stringResource(R.string.tool_group_pending) to KiteColors.Muted
        else -> stringResource(R.string.tool_group_completed) to KiteColors.Success
    }
    val toggle = stringResource(if (expanded) R.string.collapse_tool_group else R.string.expand_tool_group, calls.size)
    val openCallDetails = stringResource(R.string.tool_open_call_details)
    Surface(
        color = if (executing) KiteColors.RunningSurface else KiteColors.ToolSurface,
        contentColor = KiteColors.Text,
        shape = RoundedCornerShape(14.dp),
        border = BorderStroke(1.dp, if (executing) KiteColors.Running.copy(alpha = .25f) else KiteColors.Line),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column {
            Row(Modifier.fillMaxWidth().clickable(role = Role.Button, onClickLabel = toggle) { if (!expanded) inspect(); expanded = !expanded }.semantics { contentDescription = toggle }.padding(start = 14.dp, end = 8.dp, top = 10.dp, bottom = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                if (executing) CircularProgressIndicator(Modifier.size(17.dp), color = color, strokeWidth = 1.5.dp)
                else ProductIcon(if (failed > 0) Mark.Terminal else if (running != null) Mark.Chat else Mark.Check, color, Modifier.size(17.dp))
                val current = running ?: calls.lastOrNull { it.tool?.failed == true } ?: calls.lastOrNull()
                val summary = current?.tool?.let { it.summary.ifBlank { toolActionLabel(it) } }
                Text(
                    text = summary.orEmpty(),
                    fontSize = 13.sp,
                    fontWeight = FontWeight.Medium,
                    lineHeight = 18.sp,
                    color = KiteColors.Text,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f).padding(horizontal = 10.dp),
                )
                if (failed > 0 || running != null) {
                    Text(status, color = color, fontSize = 11.sp, maxLines = 1, modifier = Modifier.padding(end = 8.dp))
                }
                Text(stringResource(R.string.tool_group_count, calls.size), color = KiteColors.Muted, fontSize = 11.sp, maxLines = 1)
                if (shouldShowDesktopTakeoverChip(calls.any { it.tool?.computer == true }, desktopEnabled)) {
                    DesktopTakeoverChip(onClick = desktop, modifier = Modifier.padding(start = 6.dp))
                }
                ProductIcon(Mark.Chevron, KiteColors.Muted, Modifier.padding(horizontal = 10.dp).size(16.dp).rotate(if (expanded) 180f else 0f))
            }
            if (expanded) {
                HorizontalDivider(color = KiteColors.Line)
                // Even a turn with hundreds of calls occupies one bounded timeline row.
                LazyColumn(Modifier.fillMaxWidth().heightIn(max = 320.dp), contentPadding = PaddingValues(10.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    items(group.messages, key = { it.id },contentType={if(it.tool==null)"progress" else "call"}) { message ->
                        val tool = message.tool
                        if (tool == null) MarkdownMessage(message.text, color = KiteColors.Muted, size = 12f, streaming = working && message.id == group.messages.lastOrNull()?.id, onInspect = inspect, modifier = Modifier.padding(horizontal = 8.dp, vertical = 5.dp))
                        else Row(
                            Modifier.fillMaxWidth().clickable(role = Role.Button, onClickLabel = openCallDetails) {
                                inspect()
                                selectedCall = message.id
                            }.padding(8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            ProductIcon(if (tool.computer) Mark.Monitor else Mark.Terminal, if (tool.failed) MaterialTheme.colorScheme.error else KiteColors.Muted, Modifier.size(16.dp))
                            val action = toolActionLabel(tool)
                            val title = tool.summary.takeIf { it.isNotBlank() && it != action }?.let { "$it · $action" } ?: action
                            Text(title, fontSize = 12.sp, color = KiteColors.Text, maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f).padding(start = 8.dp))
                            if (!tool.complete && working) CircularProgressIndicator(Modifier.size(12.dp), color = KiteColors.Running, strokeWidth = 1.dp)
                            else if (tool.complete && !tool.failed) ProductIcon(Mark.Check, KiteColors.Success, Modifier.size(13.dp))
                        }
                    }
                }
            }
        }
    }
    group.messages.find { it.id == selectedCall }?.tool?.let { tool ->
        AlertDialog(onDismissRequest = { selectedCall = null }, title = { Text(toolActionLabel(tool)) }, text = {
            val inputFile = tool.argumentsFileId
            val outputFile = tool.outputFileId
            var loadedInput by remember(inputFile) { mutableStateOf<String?>(null) }
            var loadedOutput by remember(outputFile) { mutableStateOf<String?>(null) }
            var failed by remember(inputFile, outputFile) { mutableStateOf(false) }
            var retry by remember { mutableStateOf(0) }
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
            SelectionContainer { LazyColumn(Modifier.heightIn(max=440.dp)) {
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
                item(key="arguments-heading"){Text(stringResource(R.string.tool_arguments),color=KiteColors.Muted,fontSize=12.sp)}
                itemsIndexed(arguments,key={i,_->"arguments-"+i},contentType={_,_->"literal"}){_,chunk->Text(chunk.removeSuffix("\n"),fontFamily=FontFamily.Monospace,fontSize=12.sp)}
                if (result.isNotBlank()) {
                    item(key="output-heading"){Text(stringResource(R.string.tool_output),color=KiteColors.Muted,fontSize=12.sp,modifier=Modifier.padding(top=16.dp))}
                    itemsIndexed(output,key={i,_->"output-"+i},contentType={_,_->"literal"}){_,chunk->Text(chunk.removeSuffix("\n"),fontFamily=FontFamily.Monospace,fontSize=12.sp)}
                }
            } }
        }, confirmButton = { TextButton(onClick = { selectedCall = null }) { Text(stringResource(R.string.dismiss)) } })
    }
}

@Composable
private fun toolActionLabel(tool: ToolInfo): String = when (tool.label) {
    "MCP" -> stringResource(R.string.tool_mcp_action)
    "desktop_screenshot" -> stringResource(R.string.tool_desktop_screenshot)
    "desktop_click" -> stringResource(R.string.tool_desktop_click)
    "desktop_type", "desktop_key" -> stringResource(R.string.tool_desktop_input)
    "desktop_status" -> stringResource(R.string.tool_desktop_status)
    "kite_kite_desktop" -> stringResource(R.string.desktop_title)
    "Bash" -> stringResource(R.string.tool_action_command)
    "script" -> stringResource(R.string.tool_action_script)
    "python" -> stringResource(R.string.tool_action_python)
    "test" -> stringResource(R.string.tool_action_test)
    "build" -> stringResource(R.string.tool_action_build)
    "read" -> stringResource(R.string.tool_action_read)
    "edit" -> stringResource(R.string.tool_action_edit)
    "search" -> stringResource(R.string.tool_action_search)
    "list" -> stringResource(R.string.tool_action_list)
    "changes" -> stringResource(R.string.tool_action_changes)
    "wait" -> stringResource(R.string.tool_action_wait)
    "web" -> stringResource(R.string.tool_action_web)
    "image" -> stringResource(R.string.tool_action_image)
    "plan" -> stringResource(R.string.tool_action_plan)
    "title" -> stringResource(R.string.tool_action_title)
    "computer" -> stringResource(R.string.tool_action_computer)
    else -> stringResource(R.string.tool_action_generic)
}

/** Preserve the literal data while bounding each laid-out paragraph, including very long lines. */
internal fun literalChunks(text:String):List<String> {
    val result=ArrayList<String>();var start=0
    while(start<text.length){
        var end=minOf(start+1024,text.length)
        if(end<text.length){
            val newline=text.lastIndexOf('\n',end-1)
            if(newline>=start)end=newline+1
            if(Character.isHighSurrogate(text[end-1])&&Character.isLowSurrogate(text[end]))end--
        }
        result.add(text.substring(start,end));start=end
    }
    return result
}
