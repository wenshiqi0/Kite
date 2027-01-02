package io.github.wenshiqi0.kite.ui

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.ui.Alignment
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.text.style.TextOverflow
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

@OptIn(ExperimentalMaterial3Api::class)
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
        val update = draft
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
            StandaloneFields(info, draft, !saving) {
                draft = it
                saveFailed = false
            }
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween) {
                TextButton(onClick = { draft = emptyDefaults; saveFailed = false }, enabled = !saving && draft != emptyDefaults) {
                    Text(stringResource(R.string.standalone_reset_defaults))
                }
                Text(stringResource(R.string.standalone_local), style = MaterialTheme.typography.bodySmall)
            }
        }
    }
}

internal fun StandaloneDefaultsInfo.withProvider(id: String?) =
    if (id == provider) this else emptyDefaults.copy(provider = id, policy = policy)

internal fun StandaloneDefaultsInfo.withModel(id: String?, defaultProvider: String, defaultModel: String? = null) =
    copy(provider = if (id == null) provider else provider ?: defaultProvider, model = id,
        effort = if ((model ?: defaultModel) == (id ?: defaultModel)) effort else null)

internal fun StandaloneDefaultsInfo.withEffort(id: String?, defaultProvider: String) =
    copy(provider = if (id == null) provider else provider ?: defaultProvider, effort = id)

internal fun StandaloneSettingsInfo.providerFor(draft: StandaloneDefaultsInfo) =
    providers.firstOrNull { it.provider == (draft.provider ?: defaultProvider) }

internal fun StandaloneProviderInfo.defaultReasoning(id: String?) = effort.takeIf { (id ?: model) == model }

private fun ChatModelInfo.displayLabel() = name.ifBlank { model }

@Composable
internal fun StandaloneFields(info: StandaloneSettingsInfo, draft: StandaloneDefaultsInfo,
                              enabled: Boolean, change: (StandaloneDefaultsInfo) -> Unit) {
    val provider = info.providerFor(draft) ?: return
    val model = draft.model ?: provider.model
    val selected = provider.models.firstOrNull { it.model == model }
    val efforts = selected?.efforts.orEmpty().distinct()
    val defaultEffort = provider.defaultReasoning(draft.model)
    val modelName = selected?.displayLabel() ?: model ?: stringResource(R.string.standalone_service_default)
    val defaultModel = provider.model?.let { id ->
        val label = provider.models.firstOrNull { it.model == id }?.displayLabel() ?: id
        stringResource(R.string.standalone_model_default, label)
    } ?: stringResource(R.string.standalone_service_default)
    val defaultStrength = defaultEffort?.let { stringResource(R.string.standalone_model_default, effortLabel(it)) }
        ?: stringResource(R.string.standalone_host_default)
    val providers = listOf(null to stringResource(R.string.standalone_provider_kite_default, providerLabel(info.defaultProvider))) +
        info.providers.map { it.provider to providerLabel(it.provider) }
    val policies = listOf(null to stringResource(R.string.standalone_policy_follow),
        "human_in_the_loop" to stringResource(R.string.standalone_policy_human),
        "strict" to stringResource(R.string.standalone_policy_strict),
        "auto" to stringResource(R.string.standalone_policy_auto))
    var manual by remember { mutableStateOf(false) }
    StandalonePicker(stringResource(R.string.standalone_provider), draft.provider, providers, enabled) {
        change(draft.withProvider(it))
    }
    val models = listOf(null to defaultModel) + provider.models.map { it.model to it.displayLabel() }
    StandalonePicker(stringResource(R.string.model_section_title), draft.model, models, enabled,
        enterId = { manual = true }) { change(draft.withModel(it, info.defaultProvider, provider.model)) }
    if (manual) {
        var input by remember { mutableStateOf(draft.model.orEmpty()) }
        val id = input.trim()
        AlertDialog(onDismissRequest = { manual = false },
            title = { Text(stringResource(R.string.standalone_enter_id)) },
            text = {
                OutlinedTextField(input, { input = it }, singleLine = true, label = { Text(stringResource(R.string.standalone_model_id)) })
            },
            confirmButton = {
                TextButton(enabled = id.isNotEmpty() && id.codePointCount(0, id.length) <= 256 && id.none(Char::isISOControl),
                    onClick = { change(draft.withModel(id, info.defaultProvider, provider.model)); manual = false }) {
                    Text(stringResource(R.string.standalone_use_id))
                }
            },
            dismissButton = { TextButton(onClick = { manual = false }) { Text(stringResource(R.string.cancel)) } })
    }
    val custom = draft.model != null && selected == null
    val unlisted = !custom && draft.effort != null && draft.effort !in efforts
    if (custom) {
        OutlinedTextField(draft.effort.orEmpty(), { value ->
            val id = value.trim()
            if (id.codePointCount(0, id.length) <= 64 && id.none(Char::isISOControl)) {
                change(draft.withEffort(id.ifEmpty { null }, info.defaultProvider))
            }
        }, modifier = Modifier.fillMaxWidth(), enabled = enabled, singleLine = true,
            label = { Text(stringResource(R.string.standalone_effort_id)) },
            placeholder = { Text(stringResource(R.string.standalone_host_default)) })
    } else if (efforts.isNotEmpty() || draft.effort != null) {
        val choices = listOf(null to defaultStrength) + efforts.map { it to effortLabel(it) }
        StandalonePicker(stringResource(R.string.effort_section_title), draft.effort, choices, enabled) {
            change(draft.withEffort(it, info.defaultProvider))
        }
    }
    Text(stringResource(when {
        custom -> R.string.standalone_custom_hint
        unlisted -> R.string.standalone_unlisted_hint
        provider.models.isEmpty() -> R.string.standalone_empty
        else -> R.string.standalone_model_hint
    }), style = MaterialTheme.typography.bodySmall, color = if (unlisted) MaterialTheme.colorScheme.error else LocalContentColor.current)
    HorizontalDivider()
    StandalonePicker(stringResource(R.string.standalone_policy), draft.policy, policies, enabled) {
        change(draft.copy(policy = it))
    }
    Text(stringResource(when (draft.policy) {
        "strict" -> R.string.standalone_policy_strict_hint
        "auto" -> if (provider.provider == "codex" || provider.provider == "dsh")
            R.string.standalone_auto_parent_hint else R.string.standalone_policy_auto_hint
        "human_in_the_loop" -> R.string.standalone_policy_human_hint
        else -> R.string.standalone_policy_follow_hint
    }), style = MaterialTheme.typography.bodySmall)
    val effort = draft.effort ?: defaultEffort
    val strength = effort?.let { effortLabel(it) }
        ?: if (efforts.isEmpty() && !custom) null else stringResource(R.string.standalone_host_effort)
    val summary = listOfNotNull(providerLabel(provider.provider), modelName, strength,
        policies.firstOrNull { it.first == draft.policy }?.second).joinToString(" · ")
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(stringResource(R.string.standalone_preview), style = MaterialTheme.typography.labelMedium)
            Text(summary, style = MaterialTheme.typography.bodyMedium)
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun StandalonePicker(label: String, value: String?, options: List<Pair<String?, String>>, enabled: Boolean,
                             enterId: (() -> Unit)? = null, choose: (String?) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    val current = options.firstOrNull { it.first == value }?.second
        ?: stringResource(if (enterId != null) R.string.standalone_custom else R.string.standalone_unlisted, value.orEmpty())
    val searchable = enterId != null && options.size > 9
    fun select(id: String?) { expanded = false; choose(id) }
    ExposedDropdownMenuBox(expanded = expanded, onExpandedChange = { expanded = it }) {
        OutlinedTextField(value = current, onValueChange = {}, label = { Text(label) },
            modifier = Modifier.fillMaxWidth().menuAnchor(ExposedDropdownMenuAnchorType.PrimaryNotEditable, enabled),
            readOnly = true, singleLine = true, enabled = enabled,
            trailingIcon = { ExposedDropdownMenuDefaults.TrailingIcon(expanded) })
        if (!searchable) {
            ExposedDropdownMenu(expanded, onDismissRequest = { expanded = false }) {
                options.forEach { (id, name) ->
                    DropdownMenuItem(text = { Text(name) }, onClick = { select(id) },
                        modifier = Modifier.semantics { selected = id == value },
                        trailingIcon = { if (id == value) RadioButton(true, null) })
                }
                if (enterId != null) DropdownMenuItem(text = { Text(stringResource(R.string.standalone_enter_id)) },
                    onClick = { expanded = false; enterId() })
            }
        }
    }
    if (expanded && searchable) {
        var query by remember { mutableStateOf("") }
        val matches = options.filter { (id, name) ->
            name.contains(query.trim(), true) || id?.contains(query.trim(), true) == true
        }
        AlertDialog(onDismissRequest = { expanded = false }, title = { Text(label) }, text = {
            Column {
                OutlinedTextField(query, { query = it }, singleLine = true, label = { Text(stringResource(R.string.model_search_hint)) })
                if (matches.isEmpty()) Text(stringResource(R.string.standalone_search_empty))
                LazyColumn(Modifier.heightIn(max = 320.dp)) {
                    items(matches) { (id, name) ->
                        Row(Modifier.fillMaxWidth().selectable(id == value, role = Role.RadioButton) { select(id) }
                            .heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically) {
                            RadioButton(id == value, null)
                            Text(name, Modifier.padding(start = 8.dp), maxLines = 2, overflow = TextOverflow.Ellipsis)
                        }
                    }
                }
            }
        }, confirmButton = {
            TextButton(onClick = { expanded = false; enterId?.invoke() }) { Text(stringResource(R.string.standalone_enter_id)) }
        }, dismissButton = { TextButton(onClick = { expanded = false }) { Text(stringResource(R.string.cancel)) } })
    }
}
