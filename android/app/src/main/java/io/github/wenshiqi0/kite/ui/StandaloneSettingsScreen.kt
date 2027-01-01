package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

private val emptyDefaults = StandaloneDefaultsInfo(null, null, null, null)

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
internal fun StandaloneSettingsScreen(vm: HostCheckViewModel, close: () -> Unit) {
    var settings by remember { mutableStateOf<StandaloneSettingsInfo?>(null) }
    var draft by remember { mutableStateOf(emptyDefaults) }
    var retry by remember { mutableIntStateOf(0) }
    var loadFailed by remember(retry) { mutableStateOf(false) }
    var saveFailed by remember { mutableStateOf(false) }
    var saving by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    LaunchedEffect(retry) {
        try {
            val loaded = vm.engine.core.getStandaloneSettings()
            draft = loaded.defaults
            settings = loaded
        } catch (e: CancellationException) { throw e }
        catch (_: Exception) { loadFailed = true }
    }

    fun save() {
        if (saving || settings == null) return
        val update = draft.copy(model = draft.model?.trim()?.ifEmpty { null }, effort = draft.effort?.trim()?.ifEmpty { null })
        saving = true
        saveFailed = false
        scope.launch {
            try {
                vm.engine.core.setStandaloneDefaults(update)
                close()
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { saveFailed = true }
            finally { saving = false }
        }
    }

    val sheet = rememberModalBottomSheetState(skipPartiallyExpanded = true, confirmValueChange = { it != SheetValue.Hidden || !saving })
    ModalBottomSheet(onDismissRequest = { if (!saving) close() }, sheetState = sheet) {
        SubViewHeader(stringResource(R.string.standalone_defaults_title), close, !saving) {
            if (saving) CircularProgressIndicator(Modifier.size(20.dp))
            else TextButton(onClick = ::save, enabled = settings != null) { Text(stringResource(R.string.save)) }
        }
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(stringResource(R.string.standalone_defaults_intro), style = MaterialTheme.typography.bodySmall)
            if (saveFailed) Text(stringResource(R.string.standalone_save_failed), color = MaterialTheme.colorScheme.error)
            if (loadFailed) {
                Text(stringResource(R.string.standalone_load_failed))
                TextButton(onClick = { retry++ }) { Text(stringResource(R.string.retry)) }
            } else if (settings == null) CircularProgressIndicator()
            val info = settings ?: return@Column
            Text(stringResource(R.string.harness_selector))
            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                SegmentedChoiceChip(stringResource(R.string.standalone_provider_kite_default, providerLabel(info.defaultProvider)),
                    draft.provider == null, !saving) { draft = emptyDefaults.copy(policy = draft.policy) }
                info.providers.forEach { option ->
                    SegmentedChoiceChip(providerLabel(option.provider), draft.provider == option.provider, !saving) {
                        if (option.provider != draft.provider) draft = emptyDefaults.copy(provider = option.provider, policy = draft.policy)
                    }
                }
            }
            info.providers.firstOrNull { it.provider == draft.provider }?.let { provider ->
                key(provider.provider) { StandaloneModelFields(provider, draft, !saving) { draft = it } }
            }
            Text(stringResource(R.string.permission_settings))
            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                listOf(null to R.string.standalone_policy_follow, "human_in_the_loop" to R.string.standalone_policy_human,
                    "strict" to R.string.standalone_policy_strict, "auto" to R.string.standalone_policy_auto).forEach { (policy, label) ->
                    SegmentedChoiceChip(stringResource(label), draft.policy == policy, !saving) { draft = draft.copy(policy = policy) }
                }
            }
            if (draft.policy == "auto") Text(stringResource(R.string.standalone_policy_auto_hint))
            if (draft.policy == "strict") Text(stringResource(R.string.standalone_policy_strict_hint))
            TextButton(onClick = { draft = emptyDefaults }, enabled = !saving) { Text(stringResource(R.string.standalone_reset_defaults)) }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun StandaloneModelFields(provider: StandaloneProviderInfo, draft: StandaloneDefaultsInfo,
                                  enabled: Boolean, change: (StandaloneDefaultsInfo) -> Unit) {
    var choosing by remember { mutableStateOf(false) }
    val model = draft.model ?: provider.model
    val selected = provider.models.firstOrNull { it.model == model }
    val defaultEffort = if (model == provider.model) provider.effort else selected?.defaultEffort
    Text(stringResource(R.string.standalone_model_hint), style = MaterialTheme.typography.bodySmall)
    OutlinedTextField(draft.model.orEmpty(), { if (it.length <= 256) change(draft.copy(model = it.ifEmpty { null }, effort = null)) },
        Modifier.fillMaxWidth(), enabled = enabled, singleLine = true, label = { Text(stringResource(R.string.model_section_title)) },
        placeholder = { Text(provider.model ?: stringResource(R.string.effort_default)) })
    if (provider.models.isNotEmpty()) {
        TextButton(onClick = { choosing = !choosing }, enabled = enabled) { Text(stringResource(R.string.standalone_model_picker)) }
        if (choosing) {
            var query by remember { mutableStateOf("") }
            if (provider.models.size > 8) OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth(),
                singleLine = true, label = { Text(stringResource(R.string.model_search_hint)) })
            LazyColumn(Modifier.fillMaxWidth().heightIn(max = 216.dp)) {
                items(provider.models.filter { it.name.contains(query, true) || it.model.contains(query, true) }) { choice ->
                    TextButton(onClick = {
                        if (draft.model != choice.model) change(draft.copy(model = choice.model, effort = null))
                        choosing = false
                    }, enabled = enabled) { Text(choice.name.ifBlank { choice.model }) }
                }
            }
        }
    }
    OutlinedTextField(draft.effort.orEmpty(), { if (it.length <= 64) change(draft.copy(effort = it.ifEmpty { null })) },
        Modifier.fillMaxWidth(), enabled = enabled, singleLine = true, label = { Text(stringResource(R.string.effort_section_title)) },
        placeholder = { Text(effortLabel(defaultEffort.orEmpty())) })
    FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        (selected?.efforts ?: listOf("low", "medium", "high", "xhigh", "max")).forEach { effort ->
            SegmentedChoiceChip(effortLabel(effort), draft.effort == effort, enabled) { change(draft.copy(effort = effort)) }
        }
    }
}
