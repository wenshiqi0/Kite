package io.github.wenshiqi0.kite.ui

import io.github.wenshiqi0.kite.ui.theme.KiteColors

import androidx.compose.foundation.clickable
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*

private const val SPEED_SETTING = "service_tier"

@Composable
internal fun ModelSettingsDialog(onClose: () -> Unit, content: @Composable ColumnScope.() -> Unit) {
    AlertDialog(
        onDismissRequest = onClose,
        title = { Text(stringResource(R.string.chat_model_settings)) },
        text = {
            Column(
                modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp),
                content = content,
            )
        },
        confirmButton = { TextButton(onClick = onClose) { Text(stringResource(R.string.dismiss)) } },
    )
}

@Composable
fun ComposerSettings(vm: HostCheckViewModel, agent: AgentInfo?, composer: ComposerInfo?, supported: Boolean = composer != null) {
    if (!supported || agent == null || composer == null) return
    if (!composer.ready) {
        var details by remember { mutableStateOf(false) }
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
            if (composer.loading) CircularProgressIndicator(Modifier.size(14.dp), color = KiteColors.Running, strokeWidth = 1.5.dp)
            Text(stringResource(if (composer.loading) R.string.composer_loading else R.string.composer_backend_unavailable), fontSize = 12.sp, color = KiteColors.Muted, modifier = Modifier.weight(1f).padding(start = if (composer.loading) 8.dp else 0.dp))
            if (!composer.loading) TextButton(onClick = vm::reloadComposer) { Text(stringResource(R.string.retry)) }
            if (composer.details.isNotBlank()) IconButton(onClick = { details = true }, modifier = Modifier.size(36.dp)) { ProductIcon(Mark.More, modifier = Modifier.size(17.dp)) }
        }
        if (details) AlertDialog(onDismissRequest = { details = false }, title = { Text(stringResource(R.string.connection_diagnostics)) }, text = { SelectionContainer { Text(composer.details, fontSize = 12.sp, modifier = Modifier.heightIn(max = 300.dp).verticalScroll(rememberScrollState())) } }, confirmButton = { TextButton(onClick = { details = false; vm.reloadComposer() }) { Text(stringResource(R.string.retry)) } }, dismissButton = { TextButton(onClick = { details = false }) { Text(stringResource(R.string.dismiss)) } })
        return
    }
    HarnessModelChoices(composer, !vm.sending, selectSpeed = { vm.selectChatSetting(agent.id, SPEED_SETTING, it) }) { model, effort ->
        vm.selectModel(agent.id, model, effort)
    }
    SessionPermissionControls(composer.settings.filterNot { it.id == SPEED_SETTING }, !vm.sending) { setting, value ->
        vm.selectChatSetting(agent.id, setting, value)
    }
}

@Composable
fun HarnessModelChoices(composer: ComposerInfo, enabled: Boolean, selectSpeed: (String) -> Unit, select: (String, String) -> Unit) {
    val model = composer.models.find { it.model == composer.model }
    val speed = composer.settings.find { it.id == SPEED_SETTING }
    var models by remember(composer.model) { mutableStateOf(false) }
    var efforts by remember(composer.model) { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth()) {
        Box {
            OutlinedButton(
                onClick = { models = true },
                enabled = enabled,
                modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                shape = RoundedCornerShape(12.dp),
                colors = ButtonDefaults.outlinedButtonColors(
                    containerColor = KiteColors.Surface,
                    contentColor = KiteColors.Text,
                ),
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 10.dp),
            ) {
                Text(
                    text = model?.name?.takeIf { it.isNotBlank() } ?: composer.model,
                    modifier = Modifier.weight(1f),
                    fontSize = 16.sp,
                    lineHeight = 22.sp,
                    fontWeight = FontWeight.SemiBold,
                )
                ProductIcon(Mark.Chevron, modifier = Modifier.padding(start = 8.dp).size(16.dp))
            }
            DropdownMenu(models, { models = false }) {
                composer.models.forEach { option ->
                    DropdownMenuItem(
                        text = { Text(option.name.ifBlank { option.model }, fontSize = 14.sp) },
                        trailingIcon = {
                            if (option.model == composer.model) ProductIcon(Mark.Check, modifier = Modifier.size(17.dp))
                        },
                        onClick = {
                            models = false
                            select(option.model, composer.effort.takeIf { it in option.efforts } ?: option.defaultEffort)
                        },
                    )
                }
            }
        }
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (model != null && model.efforts.isNotEmpty()) {
                Box {
                    TextButton(
                        onClick = { efforts = true },
                        enabled = enabled,
                        contentPadding = PaddingValues(horizontal = 8.dp),
                    ) {
                        Text(effortLabel(composer.effort), fontSize = 13.sp, modifier = Modifier.weight(1f, fill = false))
                        ProductIcon(Mark.Chevron, modifier = Modifier.padding(start = 4.dp).size(13.dp))
                    }
                    DropdownMenu(efforts, { efforts = false }) {
                        model.efforts.forEach { effort ->
                            DropdownMenuItem(
                                text = { Text(effortLabel(effort)) },
                                trailingIcon = {
                                    if (effort == composer.effort) ProductIcon(Mark.Check, modifier = Modifier.size(17.dp))
                                },
                                onClick = {
                                    efforts = false
                                    select(composer.model, effort)
                                },
                            )
                        }
                    }
                }
            }
            if (speed != null) {
                ModelSpeedMenu(composer.model, speed, enabled, selectSpeed)
            }
        }
    }
}

@Composable
private fun ModelSpeedMenu(model: String, speed: SessionSettingInfo, enabled: Boolean, select: (String) -> Unit) {
    var expanded by remember(model) { mutableStateOf(false) }
    val current = speed.options.firstOrNull { it.value == speed.currentValue }
    Box {
        TextButton(onClick = { expanded = true }, enabled = enabled, contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp)) {
            Text(
                stringResource(R.string.composer_speed, speedLabel(speed.currentValue, current?.name ?: speed.name)),
                fontSize = 13.sp,
                modifier = Modifier.weight(1f, fill = false),
            )
            ProductIcon(Mark.Chevron, modifier = Modifier.padding(start = 4.dp).size(13.dp))
        }
        DropdownMenu(expanded, { expanded = false }) {
            speed.options.forEach { option ->
                DropdownMenuItem(
                    text = { Text(speedLabel(option.value, option.name)) },
                    trailingIcon = { if (option.value == speed.currentValue) ProductIcon(Mark.Check, modifier = Modifier.size(17.dp)) },
                    onClick = { expanded = false; select(option.value) },
                )
            }
        }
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
