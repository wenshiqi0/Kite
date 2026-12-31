package io.github.wenshiqi0.kite.ui

import android.content.ClipData
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.github.wenshiqi0.kite.R
import io.github.wenshiqi0.kite.core.*
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun HostEditorScreen(viewModel: HostCheckViewModel, onBack: () -> Unit) {
    val snapshot by viewModel.engine.state.collectAsState()
    val platformError by viewModel.engine.platformError.collectAsState()
    val state = snapshot
    val hostId = viewModel.form.id
    val hostConnection = state?.hostConnections?.find { it.hostId == hostId }
    // Keep the identity tied to the sampled host even while its address is being edited.
    val hostName = state?.controlRoom?.hosts?.find { it.hostId == hostId }?.hostLabel?.trim()?.takeIf { it.isNotEmpty() }
        ?: state?.hosts?.find { it.id == hostId }?.host
    val connected = hostConnection?.connection == ConnectionStatus.CONNECTED
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(hostId, connected, lifecycle) {
        if (!connected) return@LaunchedEffect
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            try {
                val subscription = viewModel.engine.core.subscribeHostResources(hostId)
                try {
                    kotlinx.coroutines.awaitCancellation()
                } finally {
                    subscription.cancelSubscription()
                    subscription.close()
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // A reconnect restores the subscription; the refresh button is also available.
            }
        }
    }
    Scaffold(topBar = { TopAppBar(title = {
        val title = when {
            hostId.isEmpty() -> stringResource(R.string.add_host)
            hostName.isNullOrBlank() -> stringResource(R.string.host_details)
            else -> hostName
        }
        Text(title, Modifier.semantics { heading() }, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
    }, navigationIcon = {
        IconButton(onClick = onBack) { ProductIcon(Mark.Back) }
    }, actions = { state?.let { CopyDiagnosticsButton(it) } }) }) { padding ->
        Column(Modifier.padding(padding).imePadding().verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            if (state == null || !state.initialized) {
                LinearProgressIndicator(Modifier.fillMaxWidth())
                Text(stringResource(R.string.core_initializing))
                if (state?.failure != null) FailureCard(state.failure!!, onForget = null)
            } else {
                val running = hostConnection?.connection in listOf(ConnectionStatus.CONNECTING, ConnectionStatus.RECONNECTING)
                val hostBackend = hostConnection?.terminalBackend ?: state.terminalBackend
                if(state.selectedHost==viewModel.form.id)Text(connectionStepLabel(state), color = if (state.connection == ConnectionStatus.FAILED) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.primary)
                state.failure?.takeIf {
                    state.selectedHost == viewModel.form.id && !shouldSuppressHerdrFailure(connected, hostBackend, it.kind)
                }?.let { failure -> FailureCard(failure, if (failure.kind == FailureKind.HOST_KEY_CHANGED) ({ state.selectedHost?.let(viewModel::forget) }) else null) }
                if (viewModel.form.id.isNotEmpty()) HostResourcesCard(
                    profile = hostConnection?.resources,
                    connected = connected, saving = viewModel.updatingMemoryLimit,
                    onRefresh = { val host = viewModel.form.id; viewModel.engine.command { viewModel.engine.core.refreshHostResources(host) } },
                    onSetLimit = viewModel::updateAgentMemoryLimit,
                )
                HostFormCard(viewModel, enabled = !running && !viewModel.savingHost && state.pendingHostKey == null, running = running, connected = connected)
                state.deviceKey?.let { DeviceKeyCard(it) }
                if (running) LinearProgressIndicator(Modifier.fillMaxWidth())
                if (connected) {
                    Card(Modifier.fillMaxWidth(), colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.primaryContainer)) {
                        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Text(
                                    stringResource(R.string.connection_active_host),
                                    style = MaterialTheme.typography.titleMedium,
                                    modifier = Modifier.weight(1f),
                                )
                                TerminalBackendBadge(hostBackend)
                            }
                            Text(
                                stringResource(R.string.host_backend_label, stringResource(terminalBackendLabel(hostBackend))),
                                style = MaterialTheme.typography.bodySmall,
                            )
                            val detailText = if (
                                hostBackend == TerminalBackendKind.HERDR_CORE &&
                                state.selectedHost == viewModel.form.id &&
                                !state.terminalVersion.isNullOrBlank()
                            ) {
                                stringResource(R.string.terminal_connected_version, state.terminalVersion.orEmpty())
                            } else {
                                stringResource(terminalBackendDetailLabel(hostBackend))
                            }
                            Text(detailText, style = MaterialTheme.typography.bodySmall)
                            val providerNames = mutableListOf<String>()
                            for (item in hostConnection?.providers.orEmpty()) {
                                providerNames.add(providerLabel(item.id))
                            }
                            if (providerNames.isNotEmpty()) {
                                Text(
                                    stringResource(R.string.host_available_providers, providerNames.joinToString(" · ")),
                                    style = MaterialTheme.typography.bodySmall,
                                )
                            }
                            Button(onClick = { viewModel.openHostDesktop(viewModel.form.id) }, modifier = Modifier.fillMaxWidth()) { Text(stringResource(R.string.open_desktop)) }
                        }
                    }
                }
            }
            viewModel.localError?.let { Text(it, color = MaterialTheme.colorScheme.error); TextButton(onClick = viewModel::clearLocalError) { Text(stringResource(R.string.dismiss)) } }
            platformError?.let { DiagnosticCard(it) { viewModel.clearLocalError() } }

        }
    }
    state?.pendingHostKey?.let { pending ->
        AlertDialog(onDismissRequest = viewModel::disconnect,
            title = { Text(stringResource(R.string.host_key_title)) },
            text = { Column(verticalArrangement = Arrangement.spacedBy(8.dp)) { Text(stringResource(R.string.host_key_body, pending.address)); Text(pending.fingerprint, fontFamily = FontFamily.Monospace); Text(stringResource(R.string.host_key_hint)) } },
            confirmButton = { TextButton(onClick = { viewModel.trust(pending.hostId, pending.fingerprint) }) { Text(stringResource(R.string.host_key_trust)) } },
            dismissButton = { TextButton(onClick = viewModel::disconnect) { Text(stringResource(R.string.cancel)) } })
    }
}

@Composable
internal fun DeviceKeyCard(key: DeviceKeyInfo) {
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    var expanded by remember { mutableStateOf(false) }
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(stringResource(R.string.device_key_title), style = MaterialTheme.typography.titleMedium)
            Text(key.fingerprint, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
            if (expanded) SelectionContainer { Text(key.publicKeyOpenssh, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall) }
            TextButton(onClick = { expanded = !expanded }) { Text(stringResource(R.string.device_key_details)) }
            Text(stringResource(R.string.device_key_hint), style = MaterialTheme.typography.bodySmall)
            OutlinedButton(onClick = { scope.launch { clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("ssh public key", key.publicKeyOpenssh))) } }) { Text(stringResource(R.string.device_key_copy)) }
        }
    }
}

@Composable
private fun HostFormCard(vm: HostCheckViewModel, enabled: Boolean, running: Boolean, connected: Boolean) {
    val form = vm.form
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(stringResource(R.string.host_title), style = MaterialTheme.typography.titleMedium)
            Text(stringResource(R.string.connection_network_hint), style = MaterialTheme.typography.bodySmall)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(form.host, { vm.updateForm(form.copy(host = it)) }, enabled = enabled, singleLine = true,
                    label = { Text(stringResource(R.string.host_address)) }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri), modifier = Modifier.weight(3f))
                OutlinedTextField(form.port, { vm.updateForm(form.copy(port = it)) }, enabled = enabled, singleLine = true,
                    label = { Text(stringResource(R.string.host_port)) }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number), modifier = Modifier.weight(1f))
            }
            OutlinedTextField(form.username, { vm.updateForm(form.copy(username = it)) }, enabled = enabled, singleLine = true,
                label = { Text(stringResource(R.string.host_username)) }, modifier = Modifier.fillMaxWidth())
            Row(Modifier.fillMaxWidth(),horizontalArrangement=Arrangement.spacedBy(8.dp)){
                OutlinedButton(onClick=vm::saveHostProfile,enabled=enabled,modifier=Modifier.weight(1f)){Text(stringResource(R.string.save))}
                Button(onClick=vm::connect,enabled=enabled,modifier=Modifier.weight(1f)){Text(stringResource(R.string.save_and_connect))}
            }
            if(running||vm.savingHost)LinearProgressIndicator(Modifier.fillMaxWidth())
            if(connected)TextButton(onClick={ vm.disconnectHost(vm.form.id) }){Text(stringResource(R.string.disconnect))}
        }
    }
}

@Composable
internal fun FailureCard(failure: FailureInfo, onForget: (() -> Unit)?) {
    val title = when (failure.kind) {
        FailureKind.HOST_NODE -> stringResource(R.string.error_host_node)
        FailureKind.AUTHENTICATION -> stringResource(R.string.error_auth_rejected, failure.username)
        FailureKind.HOST_KEY_CHANGED -> stringResource(R.string.error_host_key_changed, failure.trustedFingerprint, failure.presentedFingerprint)
        FailureKind.TERMINAL_MISSING -> stringResource(R.string.error_terminal_not_found)
        FailureKind.TERMINAL_UNSUPPORTED -> stringResource(R.string.error_terminal_capability)
        FailureKind.TERMINAL_API -> stringResource(R.string.error_terminal_api)
        FailureKind.STORAGE, FailureKind.INVALID_KEY -> stringResource(R.string.error_secure_storage)
        FailureKind.STREAM -> stringResource(R.string.error_desktop)
        FailureKind.CONNECTION -> stringResource(when {
            failure.details.contains("Connection refused", ignoreCase = true) -> R.string.error_connection_refused
            failure.details.contains("timed out", ignoreCase = true) -> R.string.error_connection_timeout
            failure.details.contains("lookup", ignoreCase = true) || failure.details.contains("resolve", ignoreCase = true) -> R.string.error_connection_dns
            else -> R.string.error_connection_generic
        })
        FailureKind.AGENT_START -> stringResource(R.string.agent_start_failed)
        FailureKind.INVALID_CONFIGURATION -> stringResource(R.string.error_action)
    }
    var details by remember(failure.details) { mutableStateOf(false) }
    Card(Modifier.fillMaxWidth(), colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.errorContainer)) {
        Column(Modifier.padding(16.dp)) {
            Text(title)
            TextButton(onClick = { details = !details }) { Text(stringResource(R.string.details)) }
            if (details) SelectionContainer { Text(failure.details, style = MaterialTheme.typography.bodySmall) }
            onForget?.let { TextButton(onClick = it) { Text(stringResource(R.string.forget_host_key)) } }
        }
    }
}

@Composable
internal fun DiagnosticCard(details: String, dismiss: () -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    Card(Modifier.fillMaxWidth()) { Column(Modifier.padding(16.dp)) {
        Text(stringResource(R.string.error_action))
        TextButton(onClick = { expanded = !expanded }) { Text(stringResource(R.string.details)) }
        if (expanded) Text(details)
        TextButton(onClick = dismiss) { Text(stringResource(R.string.dismiss)) }
    } }
}

@Composable internal fun connectionStepLabel(state: CoreSnapshot): String = stringResource(when (state.connection) {
    ConnectionStatus.CONNECTED -> if (state.connectionStep == ConnectionStep.AGENT) R.string.connection_agent else R.string.connection_ready
    ConnectionStatus.FAILED -> R.string.connection_failed_hint
    ConnectionStatus.AWAITING_TRUST -> R.string.host_key_title
    ConnectionStatus.DISCONNECTED -> R.string.workspace_connect_host
    ConnectionStatus.RECONNECTING -> R.string.connection_reconnecting
    ConnectionStatus.CONNECTING -> when (state.connectionStep) {
        ConnectionStep.TERMINAL_DISCOVERY -> R.string.connection_discovery
        ConnectionStep.TERMINAL_API -> R.string.connection_api
        ConnectionStep.AGENT -> R.string.connection_agent
        else -> R.string.connection_ssh
    }
})

internal fun connectionDiagnostics(state: CoreSnapshot): String = buildString {
    val host = state.hosts.find { it.id == state.selectedHost }
    append("host=${host?.username}@${host?.host}:${host?.port}\n")
    append("connection=${state.connection} step=${state.connectionStep}\n")
    append("device=${state.deviceId} key=${state.deviceKey?.fingerprint}\nbackend=${state.terminalBackend} terminal=${state.terminalVersion} path=${state.terminalPath}\n")
    append("agents=${state.agents.size} selected=${state.selectedAgent}\n")
    state.agents.find { it.id == state.selectedAgent }?.let { append("agent=${it.status} starting=${it.launchPending} managed_ready=${it.managedReady}\n") }
    state.failure?.let { append("error=${it.kind}: ${it.details}") }
}

@Composable internal fun CopyDiagnosticsButton(state: CoreSnapshot) {
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    TextButton(onClick = { scope.launch { clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("Kite connection diagnostics", connectionDiagnostics(state)))) } }) { Text(stringResource(R.string.copy_diagnostics)) }
}
