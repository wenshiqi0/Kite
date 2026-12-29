package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.SessionSettingInfo
import io.github.wenshiqi0.kite.ui.theme.KiteColors

@Composable
fun SessionPermissionControls(settings: List<SessionSettingInfo>, enabled: Boolean, select: (String, String) -> Unit) {
    if (settings.isEmpty()) return
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        HorizontalDivider(color = KiteColors.Line)
        Text(stringResource(R.string.permission_settings), fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = KiteColors.Muted)
        settings.forEach { setting ->
            key(setting.id) {
                SessionPermissionSetting(setting, enabled, select)
            }
        }
        Text(stringResource(R.string.permission_next_message), fontSize = 12.sp, color = KiteColors.Muted)
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun SessionPermissionSetting(setting: SessionSettingInfo, enabled: Boolean, select: (String, String) -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(settingTitle(setting), fontSize = 13.sp, fontWeight = FontWeight.Medium, color = KiteColors.Text)
        FlowRow(
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            setting.options.forEach { option ->
                key(option.value) {
                    SegmentedChoiceChip(
                        label = settingValue(setting.id, option.value, option.name),
                        active = setting.currentValue == option.value,
                        enabled = enabled,
                        onClick = { select(setting.id, option.value) },
                    )
                }
            }
        }
        settingDescription(setting.id, setting.currentValue)?.let { Text(it, fontSize = 12.sp, color = KiteColors.Muted) }
    }
}

@Composable private fun settingTitle(setting: SessionSettingInfo): String = when (setting.id) {
    "approval_mode", "approval_policy" -> stringResource(R.string.permission_approval)
    "sandbox_mode" -> stringResource(R.string.permission_file_access)
    else -> setting.name
}

@Composable private fun settingValue(id: String, value: String, fallback: String): String {
    val resource = when (id to value) {
        "approval_mode" to "ask" -> R.string.permission_ask
        "approval_mode" to "risk" -> R.string.permission_risk
        "approval_mode" to "bypass" -> R.string.permission_bypass
        "approval_policy" to "untrusted" -> R.string.permission_untrusted
        "approval_policy" to "on-request" -> R.string.permission_on_request
        "approval_policy" to "never" -> R.string.permission_never
        "sandbox_mode" to "read-only" -> R.string.permission_read_only
        "sandbox_mode" to "workspace-write" -> R.string.permission_workspace_write
        "sandbox_mode" to "danger-full-access" -> R.string.permission_full_access
        else -> if (value == "default") R.string.permission_default else null
    }
    return resource?.let { stringResource(it) } ?: fallback
}

@Composable private fun settingDescription(id: String, value: String): String? {
    val resource = when (id to value) {
        "approval_mode" to "ask" -> R.string.permission_ask_hint
        "approval_mode" to "risk" -> R.string.permission_risk_hint
        "approval_mode" to "bypass" -> R.string.permission_bypass_hint
        "approval_policy" to "untrusted" -> R.string.permission_untrusted_hint
        "approval_policy" to "on-request" -> R.string.permission_on_request_hint
        "approval_policy" to "never" -> R.string.permission_never_hint
        "sandbox_mode" to "read-only" -> R.string.permission_read_only_hint
        "sandbox_mode" to "workspace-write" -> R.string.permission_workspace_write_hint
        "sandbox_mode" to "danger-full-access" -> R.string.permission_full_access_hint
        else -> null
    }
    return resource?.let { stringResource(it) }
}
