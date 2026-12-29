package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.ui.theme.KiteColors

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*

private const val SPEED_SETTING = "service_tier"
private const val MODEL_SEARCH_THRESHOLD = 8

/** §5.6 native "模型与推理" sheet replacing DropdownMenu data pickers. Choices apply immediately; sheet stays open. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ModelSettingsDialog(onClose: () -> Unit, content: @Composable ColumnScope.() -> Unit) {
    val closeLabel = stringResource(R.string.dismiss)
    val maxSheetHeight = (LocalConfiguration.current.screenHeightDp * 0.84f).dp
    ModalBottomSheet(
        onDismissRequest = onClose,
        modifier = Modifier.statusBarsPadding(),
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        dragHandle = { BottomSheetDefaults.DragHandle(color = KiteColors.Outline) },
        contentWindowInsets = {
            WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom)
        },
        containerColor = KiteColors.Surface,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(max = maxSheetHeight)
                .navigationBarsPadding()
                .imePadding()
                .nestedScroll(SheetListScrollBoundary)
                .padding(horizontal = 16.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.model_and_reasoning_title),
                    fontSize = 18.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = KiteColors.Text,
                    modifier = Modifier.weight(1f),
                )
                IconButton(
                    onClick = onClose,
                    modifier = Modifier.semantics { contentDescription = closeLabel },
                ) {
                    ProductIcon(Mark.Close, KiteColors.Muted, Modifier.size(19.dp))
                }
            }
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f, fill = false)
                    .verticalScroll(rememberScrollState())
                    .padding(bottom = 16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
                content = content,
            )
        }
    }
}

@Composable
fun ComposerSettings(vm: HostCheckViewModel, agent: AgentInfo?, composer: ComposerInfo?, supported: Boolean = composer != null) {
    if (!supported || agent == null || composer == null) return
    if (!composer.ready) {
        var details by remember { mutableStateOf(false) }
        Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                if (composer.loading) CircularProgressIndicator(Modifier.size(14.dp), color = KiteColors.Running, strokeWidth = 1.5.dp)
                Text(stringResource(if (composer.loading) R.string.composer_loading else R.string.composer_backend_unavailable), fontSize = 12.sp, color = KiteColors.Muted, modifier = Modifier.weight(1f).padding(start = if (composer.loading) 8.dp else 0.dp))
                if (!composer.loading) TextButton(onClick = vm::reloadComposer) { Text(stringResource(R.string.retry)) }
                if (composer.details.isNotBlank()) IconButton(onClick = { details = !details }, modifier = Modifier.size(36.dp)) { ProductIcon(Mark.More, modifier = Modifier.size(17.dp)) }
            }
            if (details && composer.details.isNotBlank()) {
                Surface(
                    color = KiteColors.Raised,
                    shape = RoundedCornerShape(10.dp),
                    border = BorderStroke(1.dp, KiteColors.Line),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(
                            text = stringResource(R.string.connection_diagnostics),
                            fontSize = 12.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = KiteColors.Muted,
                        )
                        SelectionContainer {
                            Text(composer.details, fontSize = 12.sp, color = KiteColors.Text)
                        }
                    }
                }
            }
        }
        return
    }
    HarnessModelChoices(composer, !vm.sending, selectSpeed = { vm.selectChatSetting(agent.id, SPEED_SETTING, it) }) { model, effort ->
        vm.selectModel(agent.id, model, effort)
    }
    SessionPermissionControls(composer.settings.filterNot { it.id == SPEED_SETTING }, !vm.sending) { setting, value ->
        vm.selectChatSetting(agent.id, setting, value)
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun HarnessModelChoices(composer: ComposerInfo, enabled: Boolean, selectSpeed: (String) -> Unit, select: (String, String) -> Unit) {
    val model = composer.models.find { it.model == composer.model }
    val speed = composer.settings.find { it.id == SPEED_SETTING }
    var modelQuery by remember { mutableStateOf("") }
    var searchFocused by remember { mutableStateOf(false) }
    val showSearch = composer.models.size > MODEL_SEARCH_THRESHOLD
    val visibleModels = remember(composer.models, modelQuery, showSearch) {
        val q = modelQuery.trim()
        if (!showSearch || q.isEmpty()) {
            composer.models
        } else {
            composer.models.filter {
                it.name.contains(q, ignoreCase = true) || it.model.contains(q, ignoreCase = true)
            }
        }
    }

    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(
            text = stringResource(R.string.model_section_title),
            fontSize = 12.sp,
            fontWeight = FontWeight.SemiBold,
            color = KiteColors.Muted,
        )
        if (showSearch) {
            val searchHint = stringResource(R.string.model_search_hint)
            val clearLabel = stringResource(R.string.chat_find_clear)
            Surface(
                modifier = Modifier.fillMaxWidth().height(40.dp),
                color = KiteColors.Field,
                shape = RoundedCornerShape(10.dp),
                border = BorderStroke(1.dp, if (searchFocused) KiteColors.Focus else KiteColors.Outline),
            ) {
                Row(
                    modifier = Modifier.fillMaxSize().padding(start = 12.dp, end = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    ProductIcon(Mark.Search, KiteColors.Muted, Modifier.size(16.dp))
                    BasicTextField(
                        value = modelQuery,
                        onValueChange = { modelQuery = it },
                        singleLine = true,
                        textStyle = TextStyle(color = KiteColors.Text, fontSize = 14.sp, lineHeight = 20.sp),
                        cursorBrush = SolidColor(KiteColors.Focus),
                        modifier = Modifier
                            .weight(1f)
                            .onFocusChanged { searchFocused = it.isFocused }
                            .semantics { contentDescription = searchHint },
                        decorationBox = { inner ->
                            Box(contentAlignment = Alignment.CenterStart) {
                                if (modelQuery.isEmpty()) {
                                    Text(searchHint, color = KiteColors.Muted, fontSize = 14.sp, maxLines = 1)
                                }
                                inner()
                            }
                        },
                    )
                    if (modelQuery.isNotEmpty()) {
                        IconButton(
                            onClick = { modelQuery = "" },
                            modifier = Modifier.size(32.dp).semantics { contentDescription = clearLabel },
                        ) {
                            ProductIcon(Mark.Close, KiteColors.Muted, Modifier.size(15.dp))
                        }
                    }
                }
            }
        }
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            visibleModels.forEach { option ->
                val active = option.model == composer.model
                val shape = RoundedCornerShape(9.dp)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 48.dp)
                        .clip(shape)
                        .background(if (active) KiteColors.Selected else Color.Transparent, shape)
                        .clickable(enabled = enabled, role = Role.RadioButton) {
                            select(option.model, composer.effort.takeIf { it in option.efforts } ?: option.defaultEffort)
                        }
                        .semantics { selected = active }
                        .padding(horizontal = 12.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    Text(
                        text = option.name.ifBlank { option.model },
                        fontSize = 14.sp,
                        fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal,
                        color = KiteColors.Text,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    if (active) {
                        ProductIcon(Mark.Check, KiteColors.Link, Modifier.size(18.dp))
                    }
                }
            }
        }

        if (model != null && model.efforts.isNotEmpty()) {
            HorizontalDivider(color = KiteColors.Line)
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    text = stringResource(R.string.effort_section_title),
                    fontSize = 12.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = KiteColors.Muted,
                )
                FlowRow(
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    model.efforts.forEach { effort ->
                        val active = effort == composer.effort
                        SegmentedChoiceChip(
                            label = effortLabel(effort),
                            active = active,
                            enabled = enabled,
                            onClick = { select(composer.model, effort) },
                        )
                    }
                }
            }
        }

        if (speed != null && speed.options.isNotEmpty()) {
            HorizontalDivider(color = KiteColors.Line)
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    text = stringResource(R.string.speed_section_title),
                    fontSize = 12.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = KiteColors.Muted,
                )
                FlowRow(
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    speed.options.forEach { option ->
                        val active = option.value == speed.currentValue
                        SegmentedChoiceChip(
                            label = speedLabel(option.value, option.name),
                            active = active,
                            enabled = enabled,
                            onClick = { selectSpeed(option.value) },
                        )
                    }
                }
            }
        }
    }
}

@Composable
internal fun SegmentedChoiceChip(
    label: String,
    active: Boolean,
    enabled: Boolean,
    onClick: () -> Unit,
) {
    Surface(
        onClick = onClick,
        enabled = enabled,
        color = if (active) KiteColors.Selected else KiteColors.Field,
        shape = RoundedCornerShape(8.dp),
        border = BorderStroke(1.dp, if (active) KiteColors.Link else KiteColors.Line),
        modifier = Modifier.semantics { selected = active },
    ) {
        Text(
            text = label,
            fontSize = 13.sp,
            fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal,
            color = if (active) KiteColors.Link else KiteColors.Text,
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
        )
    }
}

@Composable
private fun speedLabel(value: String, fallback: String): String = when (value) {
    "default" -> stringResource(R.string.speed_standard)
    "priority", "fast" -> stringResource(R.string.speed_fast)
    "ultrafast" -> stringResource(R.string.speed_ultrafast)
    else -> fallback
}

@Composable internal fun effortLabel(effort: String): String = when (effort) {
    "" -> stringResource(R.string.effort_default)
    "off", "none" -> stringResource(R.string.effort_none)
    "minimal" -> stringResource(R.string.effort_minimal)
    "low" -> stringResource(R.string.effort_low)
    "medium" -> stringResource(R.string.effort_medium)
    "high" -> stringResource(R.string.effort_high)
    "xhigh" -> stringResource(R.string.effort_xhigh)
    "max" -> stringResource(R.string.effort_max)
    "ultra" -> stringResource(R.string.effort_ultra)
    else -> effort
}

@Composable fun AttachmentDrafts(vm: HostCheckViewModel, files: List<UploadInfo>, onExternalActivityChanged: () -> Unit = {}, inspect: () -> Unit = {}) {
    if (files.isEmpty() && !vm.copyingAttachments) return
    var preview by remember { mutableStateOf<UploadInfo?>(null) }
    Column(Modifier.fillMaxWidth()) {
        Row(Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            files.forEach { upload ->
                Surface(color = KiteColors.Surface, shape = RoundedCornerShape(12.dp), modifier = Modifier.widthIn(max = 235.dp)) {
                    Row(Modifier.clickable(enabled = upload.localPath.isNotBlank() && !vm.sending) { inspect(); preview = upload }.padding(start = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                        ProductIcon(attachmentMark(upload.file.mime, upload.file.name), KiteColors.Muted, Modifier.size(20.dp))
                        Column(Modifier.widthIn(max = 154.dp).padding(start = 9.dp, top = 9.dp, bottom = 9.dp)) {
                            Text(upload.file.name, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            if (upload.failed) TextButton(onClick = { vm.retryAttachment(upload) }, enabled = !vm.sending, contentPadding = PaddingValues(0.dp), modifier = Modifier.height(24.dp)) { Text(stringResource(R.string.attachment_retry), fontSize = 11.sp, color = MaterialTheme.colorScheme.error) }
                            else Text(stringResource(if (upload.ready) R.string.attachment_ready else R.string.attachment_uploading, if (upload.file.size > 0u) (upload.sent * 100u / upload.file.size).toInt() else 0), fontSize = 11.sp, color = if (upload.ready) KiteColors.Success else KiteColors.Running)
                        }
                        IconButton(onClick = { vm.removeAttachment(upload) }, enabled = !vm.sending && (upload.ready || upload.failed), modifier = Modifier.size(40.dp)) { ProductIcon(Mark.Close, modifier = Modifier.size(14.dp)) }
                    }
                }
            }
        }
        if (vm.copyingAttachments) LinearProgressIndicator(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp), color = KiteColors.Running)
        if (files.any { it.file.mime.startsWith("audio/") }) Text(stringResource(R.string.audio_attachment_hint), color = KiteColors.Muted, fontSize = 11.sp, modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp))
    }
    preview?.let { upload -> AttachmentPreview(vm, vm.engine.timeline.context, upload.file, onExternalActivityChanged, localFile = java.io.File(upload.localPath)) { preview = null } }
}

fun attachmentMark(mime: String, name: String = "") = when (attachmentPreviewKind(mime, name)) {
    AttachmentPreviewKind.Image -> Mark.Image
    AttachmentPreviewKind.Audio -> Mark.Audio
    AttachmentPreviewKind.Video -> Mark.Video
    else -> Mark.File
}
