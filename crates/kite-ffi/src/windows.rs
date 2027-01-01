//! In-process Windows commands. No listener, host runtime, or second Tokio runtime.
use crate::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    ffi::c_void,
    panic::{AssertUnwindSafe, catch_unwind},
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
};

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Callbacks {
    release: Option<unsafe extern "C" fn(*mut c_void)>,
    changed: Option<unsafe extern "C" fn(*mut c_void, u64)>,
    read: Option<unsafe extern "C" fn(*mut c_void, *const u8, u32, *mut u8, u32) -> i32>,
    write: Option<unsafe extern "C" fn(*mut c_void, *const u8, u32, *const u8, u32) -> i32>,
}
struct Owner {
    context: usize,
    callbacks: Callbacks,
}
impl Drop for Owner {
    fn drop(&mut self) {
        // SAFETY: successful registration owns one native retain.
        unsafe { (self.callbacks.release.unwrap())(self.context as *mut c_void) }
    }
}
struct Secrets(Arc<Owner>);
impl SecretStore for Secrets {
    fn read(&self, name: String) -> Result<Option<Vec<u8>>, SecretStoreError> {
        let mut bytes = vec![0; 64 * 1024];
        let length = unsafe {
            (self.0.callbacks.read.unwrap())(
                self.0.context as *mut c_void,
                name.as_ptr(),
                name.len() as u32,
                bytes.as_mut_ptr(),
                bytes.len() as u32,
            )
        };
        if length == -1 {
            return Ok(None);
        }
        if length < 0 || length as usize > bytes.len() {
            return Err(SecretStoreError::Failure {
                details: "Windows secret read failed".into(),
            });
        }
        bytes.truncate(length as usize);
        Ok(Some(bytes))
    }
    fn write(&self, name: String, value: Vec<u8>) -> Result<(), SecretStoreError> {
        let result = unsafe {
            (self.0.callbacks.write.unwrap())(
                self.0.context as *mut c_void,
                name.as_ptr(),
                name.len() as u32,
                value.as_ptr(),
                value.len() as u32,
            )
        };
        if result != 0 {
            return Err(SecretStoreError::Failure {
                details: "Windows secret write failed".into(),
            });
        }
        Ok(())
    }
}
struct Observer(Arc<Owner>);
impl CoreObserver for Observer {
    fn state_changed(&self, snapshot: CoreSnapshot) {
        unsafe {
            (self.0.callbacks.changed.unwrap())(self.0.context as *mut c_void, snapshot.revision)
        }
    }
}
fn clients() -> &'static Mutex<BTreeMap<u64, Arc<KiteCore>>> {
    static CLIENTS: OnceLock<Mutex<BTreeMap<u64, Arc<KiteCore>>>> = OnceLock::new();
    CLIENTS.get_or_init(Default::default)
}

/// Takes one native retain on success; none on failure.
/// # Safety
/// Callbacks/context must remain valid until the final release callback.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kite_windows_create(
    context: *mut c_void,
    callbacks: *const Callbacks,
) -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        if context.is_null() || callbacks.is_null() {
            return 0;
        }
        let callbacks = unsafe { *callbacks };
        if callbacks.release.is_none()
            || callbacks.changed.is_none()
            || callbacks.read.is_none()
            || callbacks.write.is_none()
        {
            return 0;
        }
        let Ok(mut clients) = clients().lock() else {
            return 0;
        };
        let owner = Arc::new(Owner {
            context: context as usize,
            callbacks,
        });
        let Ok(core) = KiteCore::new(Box::new(Secrets(owner.clone())), Box::new(Observer(owner)))
        else {
            return 0;
        };
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        clients.insert(id, core);
        id
    }))
    .unwrap_or(0)
}

#[unsafe(no_mangle)]
pub extern "C" fn kite_windows_destroy(id: u64) {
    let removed = clients()
        .lock()
        .ok()
        .and_then(|mut clients| clients.remove(&id));
    // Native release must run outside the registry lock. In-flight requests own an Arc.
    drop(removed);
}

#[repr(C)]
pub struct Buffer {
    data: *mut u8,
    length: usize,
}
impl Buffer {
    fn new(bytes: Vec<u8>) -> Self {
        let mut bytes = bytes.into_boxed_slice();
        let result = Self {
            data: bytes.as_mut_ptr(),
            length: bytes.len(),
        };
        std::mem::forget(bytes);
        result
    }
}
/// # Safety
/// Pass the exact, still-owned allocation returned by kite_windows_request once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kite_windows_buffer_free(buffer: Buffer) {
    if !buffer.data.is_null() {
        drop(unsafe {
            Box::from_raw(std::ptr::slice_from_raw_parts_mut(
                buffer.data,
                buffer.length,
            ))
        });
    }
}

/// # Safety
/// A non-null `data` must point to `length` initialized bytes for the duration of this call.
/// The returned allocation is owned by the caller and uses `kite_windows_buffer_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kite_windows_render_attachment_svg(
    data: *const u8,
    length: usize,
) -> Buffer {
    use crate::attachment_preview::{MAX_ATTACHMENT_BYTES, render_svg};

    let png = catch_unwind(|| {
        if data.is_null() || length > MAX_ATTACHMENT_BYTES {
            return None;
        }
        render_svg(unsafe { std::slice::from_raw_parts(data, length) }, 2048)
    })
    .ok()
    .flatten()
    .unwrap_or_default();
    Buffer::new(png)
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum Command {
    Initialize {
        data_directory: String,
        device_name: String,
    },
    Snapshot {
        after_revision: Option<u64>,
    },
    RecommendSessionHost {},
    Conversation {
        context: String,
        revision: u64,
    },
    SaveHost {
        host: HostRecord,
    },
    Connect {
        host_id: String,
    },
    SelectHost {
        host_id: String,
    },
    DisconnectHost {
        host_id: String,
    },
    DisconnectAll {},
    RestoreConnection {},
    NetworkChanged {
        available: bool,
    },
    TrustHost {
        host_id: String,
        fingerprint: String,
    },
    ForgetHost {
        host_id: String,
    },
    RemoveHost {
        host_id: String,
    },
    RefreshHostResources {
        host_id: String,
    },
    SetAgentMemoryLimit {
        host_id: String,
        bytes: u64,
    },
    SetSessionSort {
        host_id: String,
        order: SessionSortOrder,
    },
    SetWorkspaceSort {
        order: SessionSortOrder,
    },
    CreateSession {
        host_id: String,
        provider: String,
        cwd: String,
        title: String,
    },
    PrepareSessionHandoff {
        host_id: String,
        session_id: String,
    },
    ExecuteSessionHandoff {
        request: ExecuteSessionHandoffRequestInfo,
    },
    OpenSession {
        host_id: String,
        session_id: String,
    },
    InspectSubagent {
        host_id: String,
        parent_id: String,
        child_id: String,
    },
    ResumeSession {
        host_id: String,
        session_id: String,
    },
    ArchiveSession {
        host_id: String,
        session_id: String,
        archived: bool,
        #[serde(default)]
        preferred_next: Option<WorkspaceSessionKey>,
    },
    DeleteSession {
        host_id: String,
        session_id: String,
    },
    EnsureAgent {
        host_id: String,
    },
    PromptAgent {
        host_id: String,
        agent_id: String,
        text: String,
    },
    InterruptAgent {
        host_id: String,
        agent_id: String,
    },
    SetAgentPaused {
        host_id: String,
        agent_id: String,
        paused: bool,
    },
    RespondApproval {
        host_id: String,
        agent_id: String,
        request_id: String,
        choice: u32,
    },
    AnswerQuestion {
        host_id: String,
        agent_id: String,
        request_id: String,
        answers: Vec<QuestionAnswerInfo>,
    },
    SetChatModel {
        host_id: String,
        agent_id: String,
        model: String,
        effort: String,
    },
    SetChatSetting {
        host_id: String,
        agent_id: String,
        setting: String,
        value: String,
    },
    RefreshSkills {
        agent_id: String,
    },
    SelectSkill {
        host_id: String,
        agent_id: String,
        path: String,
        selected: bool,
    },
    UploadAttachment {
        host_id: String,
        agent_id: String,
        local_path: String,
        name: String,
        mime: String,
        retry_id: Option<String>,
    },
    RemoveAttachment {
        host_id: String,
        agent_id: String,
        upload_id: String,
    },
    Attachment {
        context: String,
        id: String,
    },
    RefreshAccountUsage {},
    WorkspaceAccountUsage {},
    ControlRoom {},
    RefreshControlRoom {},
    GetStandaloneSettings {},
    SetStandaloneDefaults {
        defaults: StandaloneDefaultsInfo,
    },
    ListWorktrees {
        host_id: String,
    },
    CreateWorktree {
        host_id: String,
        request: CreateWorktreeRequestInfo,
    },
    RemoveWorktree {
        host_id: String,
        path: String,
        #[serde(default)]
        force: bool,
    },
    ReloadComposer {},
    LoadOlderHistory {
        context: String,
    },
    RetryHistory {},
    StartDesktop {
        host_id: String,
        media_target: u64,
    },
    StopDesktop {
        host_id: String,
    },
    CaptureDesktopHandoff {
        host_id: String,
    },
    Notifications {},
    LoadNotification {
        id: String,
    },
    AcknowledgeNotification {
        id: String,
        read: bool,
        alerted: bool,
    },
    MarkAllNotificationsRead {},
    MarkSessionNotificationsRead {
        host_id: String,
        session_id: String,
    },
    SetViewing {
        host_id: String,
        session_id: String,
        visible: bool,
    },
    RenameSession {
        host_id: String,
        session_id: String,
        title: String,
    },
    RegisterPushChannel {
        request: PushRegistrationRequestInfo,
    },
    ApprovePairing {
        host_id: String,
        pin: String,
    },
    SetTakeover {
        host_id: String,
        enabled: bool,
    },
    SynchronizeClipboard {
        host_id: String,
        local: Option<String>,
    },
    ClearFailure {},
}
fn value(value: impl serde::Serialize) -> Result<Value, KiteError> {
    serde_json::to_value(value).map_err(|_| KiteError::InvalidState {
        details: "native serialization failed".into(),
    })
}
async fn run(core: Arc<KiteCore>, command: Command) -> Result<Value, KiteError> {
    use Command::*;
    match command {
        Initialize {
            data_directory,
            device_name,
        } => {
            core.initialize(
                data_directory,
                device_name,
                LegacyData {
                    source: "windows".into(),
                    host: None,
                    trusted_keys: vec![],
                },
            )
            .await?
        }
        Snapshot { after_revision } => {
            let snapshot = core.snapshot()?;
            return if after_revision == Some(snapshot.revision) {
                Ok(Value::Null)
            } else {
                value(snapshot)
            };
        }
        RecommendSessionHost {} => return value(core.refresh_session_host_recommendation().await),
        Conversation { context, revision } => {
            return value(core.conversation_since(context, revision));
        }
        SaveHost { host } => return value(core.save_host(host).await?),
        Connect { host_id } => core.connect(host_id).await?,
        SelectHost { host_id } => core.select_host(host_id).await?,
        DisconnectHost { host_id } => core.disconnect_host(host_id).await?,
        DisconnectAll {} => core.disconnect_all().await?,
        RestoreConnection {} => core.restore_connection().await?,
        NetworkChanged { available } => core.network_changed(available)?,
        TrustHost {
            host_id,
            fingerprint,
        } => core.trust_host(host_id, fingerprint).await?,
        ForgetHost { host_id } => core.forget_host(host_id).await?,
        RemoveHost { host_id } => core.remove_host(host_id).await?,
        RefreshHostResources { host_id } => core.refresh_host_resources(host_id).await?,
        SetAgentMemoryLimit { host_id, bytes } => {
            core.set_agent_memory_limit(host_id, bytes).await?
        }
        SetSessionSort { host_id, order } => core.set_session_sort(host_id, order).await?,
        SetWorkspaceSort { order } => core.set_workspace_sort(order).await?,
        CreateSession {
            host_id,
            provider,
            cwd,
            title,
        } => core.create_session(host_id, provider, cwd, title).await?,
        PrepareSessionHandoff {
            host_id,
            session_id,
        } => {
            return value(core.prepare_session_handoff(host_id, session_id).await?);
        }
        ExecuteSessionHandoff { request } => {
            return value(core.execute_session_handoff(request).await?);
        }
        OpenSession {
            host_id,
            session_id,
        } => core.open_workspace_session(host_id, session_id).await?,
        InspectSubagent {
            host_id,
            parent_id,
            child_id,
        } => {
            return value(core.inspect_subagent(host_id, parent_id, child_id).await?);
        }
        ResumeSession {
            host_id,
            session_id,
        } => core.resume_session(host_id, session_id).await?,
        ArchiveSession {
            host_id,
            session_id,
            archived,
            preferred_next,
        } => {
            core.archive_session(host_id, session_id, archived, preferred_next)
                .await?
        }
        DeleteSession {
            host_id,
            session_id,
        } => core.delete_session(host_id, session_id).await?,
        EnsureAgent { host_id } => core.ensure_agent(host_id).await?,
        PromptAgent {
            host_id,
            agent_id,
            text,
        } => core.prompt_agent(host_id, agent_id, text).await?,
        InterruptAgent { host_id, agent_id } => core.interrupt_agent(host_id, agent_id).await?,
        SetAgentPaused {
            host_id,
            agent_id,
            paused,
        } => core.set_agent_paused(host_id, agent_id, paused).await?,
        RespondApproval {
            host_id,
            agent_id,
            request_id,
            choice,
        } => {
            core.respond_approval(host_id, agent_id, request_id, choice)
                .await?
        }
        AnswerQuestion {
            host_id,
            agent_id,
            request_id,
            answers,
        } => {
            core.answer_question(host_id, agent_id, request_id, answers)
                .await?
        }
        SetChatModel {
            host_id,
            agent_id,
            model,
            effort,
        } => {
            core.set_chat_model(host_id, agent_id, model, effort)
                .await?
        }
        SetChatSetting {
            host_id,
            agent_id,
            setting,
            value: selection,
        } => {
            core.set_chat_setting(host_id, agent_id, setting, selection)
                .await?
        }
        RefreshSkills { agent_id } => core.refresh_skills(agent_id).await?,
        SelectSkill {
            host_id,
            agent_id,
            path,
            selected,
        } => core.select_skill(host_id, agent_id, path, selected).await?,
        UploadAttachment {
            host_id,
            agent_id,
            local_path,
            name,
            mime,
            retry_id,
        } => {
            core.upload_attachment(host_id, agent_id, local_path, name, mime, retry_id)
                .await?
        }
        RemoveAttachment {
            host_id,
            agent_id,
            upload_id,
        } => core.remove_attachment(host_id, agent_id, upload_id).await?,
        Attachment { context, id } => {
            return value(STANDARD.encode(core.chat_attachment(context, id).await?));
        }
        RefreshAccountUsage {} => core.refresh_account_usage().await?,
        WorkspaceAccountUsage {} => return value(core.workspace_account_usage().await?),
        ControlRoom {} => return value(core.snapshot()?.control_room),
        RefreshControlRoom {} => return value(core.refresh_control_room().await?),
        GetStandaloneSettings {} => {
            return value(core.get_standalone_settings().await?);
        }
        SetStandaloneDefaults { defaults } => {
            return value(core.set_standalone_defaults(defaults).await?);
        }
        ListWorktrees { host_id } => return value(core.list_worktrees(host_id).await?),
        CreateWorktree { host_id, request } => {
            return value(core.create_worktree(host_id, request).await?);
        }
        RemoveWorktree {
            host_id,
            path,
            force,
        } => core.remove_worktree(host_id, path, force).await?,
        ReloadComposer {} => core.reload_composer().await?,
        LoadOlderHistory { context } => core.load_older_history(context).await?,
        RetryHistory {} => core.retry_history().await?,
        StartDesktop {
            host_id,
            media_target,
        } => core.start_desktop(host_id, media_target).await?,
        StopDesktop { host_id } => core.stop_desktop(host_id).await?,
        CaptureDesktopHandoff { host_id } => {
            let handoff = core.capture_desktop_handoff(host_id).await?;
            return value(json!({
                "host_id": handoff.host_id,
                "available": handoff.available,
                "reason": handoff.reason,
                "backend": handoff.backend,
                "display": handoff.display,
                "active_window_title": handoff.active_window_title,
                "width": handoff.width,
                "height": handoff.height,
                "screenshot_png_base64": handoff.screenshot_png.as_deref().map(|b| STANDARD.encode(b)),
                "screenshot_sha256": handoff.screenshot_sha256,
                "captured_ms": handoff.captured_ms,
            }));
        }
        Notifications {} => return value(core.notifications()),
        LoadNotification { id } => return value(core.load_notification(id).await?),
        AcknowledgeNotification { id, read, alerted } => {
            core.acknowledge_notification(id, read, alerted).await?
        }
        MarkAllNotificationsRead {} => core.mark_all_notifications_read().await?,
        MarkSessionNotificationsRead {
            host_id,
            session_id,
        } => {
            core.mark_session_notifications_read(host_id, session_id)
                .await?
        }
        SetViewing {
            host_id,
            session_id,
            visible,
        } => core.set_viewing(host_id, session_id, visible).await?,
        RenameSession {
            host_id,
            session_id,
            title,
        } => core.rename_session(host_id, session_id, title).await?,
        RegisterPushChannel { request } => {
            return value(core.register_push_channel(request).await?);
        }
        ApprovePairing { host_id, pin } => core.approve_pairing(host_id, pin).await?,
        SetTakeover { host_id, enabled } => core.set_takeover(host_id, enabled).await?,
        SynchronizeClipboard { host_id, local } => {
            return value(core.synchronize_clipboard(host_id, local).await?);
        }
        ClearFailure {} => core.clear_failure().await?,
    }
    Ok(Value::Null)
}

fn request(id: u64, bytes: &[u8]) -> Value {
    let result = (|| {
        let core = clients()
            .lock()
            .ok()
            .and_then(|clients| clients.get(&id).cloned())
            .ok_or_else(|| "client is closed".to_owned())?;
        let command = serde_json::from_slice::<Command>(bytes).map_err(|e| e.to_string())?;
        // Blocks the caller's worker, but never creates a Tokio runtime here.
        pollster::block_on(run(core, command)).map_err(|e| e.to_string())
    })();
    match result {
        Ok(value) => json!({"ok": true, "value": value}),
        Err(error) => json!({"ok": false, "error": error}),
    }
}
/// # Safety
/// bytes must reference length readable bytes until this call returns.
/// Call on a native worker thread; release the returned buffer exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kite_windows_request(id: u64, bytes: *const u8, length: usize) -> Buffer {
    let response = catch_unwind(AssertUnwindSafe(|| {
        if bytes.is_null() || length == 0 || length > 1024 * 1024 {
            json!({"ok": false, "error": "invalid command size"})
        } else {
            request(id, unsafe { std::slice::from_raw_parts(bytes, length) })
        }
    }))
    .unwrap_or_else(|_| json!({"ok": false, "error": "native command failed"}));
    Buffer::new(
        serde_json::to_vec(&response)
            .unwrap_or_else(|_| br#"{"ok":false,"error":"serialization failed"}"#.to_vec()),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_unknown_commands_and_wrong_field_types() {
        assert!(serde_json::from_str::<Command>(r#"{"op":"start_local_node"}"#).is_err());
        assert!(matches!(
            serde_json::from_str::<Command>(
                r#"{"op":"trust_host","host_id":"h1","fingerprint":"SHA256:abc"}"#
            )
            .unwrap(),
            Command::TrustHost { host_id, fingerprint }
                if host_id == "h1" && fingerprint == "SHA256:abc"
        ));
        assert!(matches!(
            serde_json::from_str::<Command>(r#"{"op":"forget_host","host_id":"h1"}"#).unwrap(),
            Command::ForgetHost { host_id } if host_id == "h1"
        ));
        assert!(serde_json::from_str::<Command>(r#"{"op":"connect","host_id":17}"#).is_err());
        assert!(
            serde_json::from_str::<Command>(r#"{"op":"disconnect_all","shell":"echo test"}"#)
                .is_err()
        );
    }
    #[test]
    fn snapshot_json_includes_device_id_and_ssh_key_fields() {
        let mut snapshot = kite_app::Snapshot::default();
        snapshot.device_id = "device-abc".into();
        snapshot.key = Some(kite_app::DeviceKey {
            public_key: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest kite".into(),
            fingerprint: "SHA256:devicefp".into(),
        });
        snapshot.connection = kite_app::ConnectionPhase::AwaitingTrust;
        snapshot.pending_key = Some(kite_app::HostKeyPrompt {
            host_id: "h1".into(),
            address: "192.168.1.10:22".into(),
            fingerprint: "SHA256:hostfp".into(),
            public_key: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIhost".into(),
        });
        snapshot.host_key_fingerprint = Some("SHA256:hostfp".into());
        snapshot.failure = Some(kite_app::Failure {
            code: kite_app::FailureCode::HostKeyChanged,
            details: "host key changed".into(),
            username: String::new(),
            trusted: "SHA256:old".into(),
            presented: "SHA256:new".into(),
        });
        let json = value(CoreSnapshot::from(snapshot)).unwrap();
        assert_eq!(json["device_id"], "device-abc");
        assert_eq!(
            json["device_key"]["public_key_openssh"],
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest kite"
        );
        assert_eq!(json["device_key"]["fingerprint"], "SHA256:devicefp");
        assert_eq!(json["connection"], "AwaitingTrust");
        assert_eq!(json["pending_host_key"]["host_id"], "h1");
        assert_eq!(json["pending_host_key"]["address"], "192.168.1.10:22");
        assert_eq!(json["pending_host_key"]["fingerprint"], "SHA256:hostfp");
        assert_eq!(json["host_key_fingerprint"], "SHA256:hostfp");
        assert_eq!(json["failure"]["kind"], "HostKeyChanged");
    }
    #[test]
    fn closed_client_and_invalid_pointer_are_structured_errors() {
        assert_eq!(request(u64::MAX, b"{}")["ok"], false);
        let buffer = unsafe { kite_windows_request(0, std::ptr::null(), 1) };
        let bytes = unsafe { std::slice::from_raw_parts(buffer.data, buffer.length) };
        let error: Value = serde_json::from_slice(bytes).unwrap();
        assert_eq!(error["ok"], false);
        unsafe { kite_windows_buffer_free(buffer) };
    }
    #[test]
    fn snapshot_json_includes_unified_inbox_fields_and_accepts_wave1_commands() {
        let mut snapshot = kite_app::Snapshot::default();
        snapshot.unread_total = 4;
        snapshot.pending_action_count = 1;
        snapshot.pending_actions.push(kite_app::InboxPendingAction {
            host_id: "h1".into(),
            host_label: "wen-h255".into(),
            session_id: "s1".into(),
            session_title: "Refactor".into(),
            provider: "antigravity".into(),
            kind: kite_app::InboxPendingActionKind::Question,
            summary: "Continue?".into(),
            updated_ms: 777,
        });
        let json = value(CoreSnapshot::from(snapshot)).unwrap();
        assert_eq!(json["unread_total"], 4);
        assert_eq!(json["pending_action_count"], 1);
        assert_eq!(json["pending_actions"][0]["host_label"], "wen-h255");
        assert_eq!(json["pending_actions"][0]["kind"], "Question");
        assert_eq!(json["pending_actions"][0]["summary"], "Continue?");

        assert!(matches!(
            serde_json::from_str::<Command>(
                r#"{"op":"set_viewing","host_id":"h1","session_id":"s1","visible":true}"#
            )
            .unwrap(),
            Command::SetViewing { host_id, session_id, visible }
                if host_id == "h1" && session_id == "s1" && visible
        ));
        assert!(matches!(
            serde_json::from_str::<Command>(
                r#"{"op":"rename_session","host_id":"h1","session_id":"s1","title":"Fix unread"}"#
            )
            .unwrap(),
            Command::RenameSession { host_id, session_id, title }
                if host_id == "h1" && session_id == "s1" && title == "Fix unread"
        ));

        assert!(matches!(
            serde_json::from_str::<Command>(r#"{"op":"notifications"}"#).unwrap(),
            Command::Notifications {}
        ));
        assert!(matches!(
            serde_json::from_str::<Command>(r#"{"op":"mark_all_notifications_read"}"#).unwrap(),
            Command::MarkAllNotificationsRead {}
        ));
        assert!(matches!(
            serde_json::from_str::<Command>(
                r#"{"op":"mark_session_notifications_read","host_id":"h1","session_id":"s1"}"#
            )
            .unwrap(),
            Command::MarkSessionNotificationsRead { host_id, session_id }
                if host_id == "h1" && session_id == "s1"
        ));
        assert!(matches!(
            serde_json::from_str::<Command>(
                r#"{"op":"capture_desktop_handoff","host_id":"h1"}"#
            )
            .unwrap(),
            Command::CaptureDesktopHandoff { host_id } if host_id == "h1"
        ));
        assert!(matches!(
            serde_json::from_str::<Command>(
                r#"{"op":"register_push_channel","request":{"device_id":"win1","channel":"Ntfy","endpoint":"https://ntfy.sh/kite","privacy_mode":"Generic"}}"#
            )
            .unwrap(),
            Command::RegisterPushChannel { request }
                if request.device_id == "win1"
                    && request.channel == PushChannelKind::Ntfy
                    && request.endpoint.as_deref() == Some("https://ntfy.sh/kite")
                    && request.privacy_mode == PushPrivacyMode::Generic
        ));
    }

    #[test]
    fn snapshot_json_includes_wave2_control_room_and_accepts_wave2_commands() {
        let mut snapshot = kite_app::Snapshot::default();
        snapshot.terminal_backend = kite_app::TerminalBackendKind::None;
        snapshot.control_room.connected_hosts = 1;
        snapshot.control_room.total_hosts = 2;
        snapshot.control_room.recommended_host_id = Some("h1".into());
        let json = value(CoreSnapshot::from(snapshot)).unwrap();
        assert_eq!(json["terminal_backend"], "None");
        assert_eq!(json["control_room"]["connected_hosts"], 1);
        assert_eq!(json["control_room"]["total_hosts"], 2);
        assert_eq!(json["control_room"]["recommended_host_id"], "h1");

        assert!(matches!(
            serde_json::from_str::<Command>(r#"{"op":"control_room"}"#).unwrap(),
            Command::ControlRoom {}
        ));
        assert!(matches!(
            serde_json::from_str::<Command>(r#"{"op":"refresh_control_room"}"#).unwrap(),
            Command::RefreshControlRoom {}
        ));
        assert!(matches!(
            serde_json::from_str::<Command>(r#"{"op":"list_worktrees","host_id":"h1"}"#).unwrap(),
            Command::ListWorktrees { host_id } if host_id == "h1"
        ));
        assert!(matches!(
            serde_json::from_str::<Command>(
                r#"{"op":"create_worktree","host_id":"h1","request":{"repo_root":"/repo","branch":"feat/x","create_branch":true}}"#
            )
            .unwrap(),
            Command::CreateWorktree { host_id, request }
                if host_id == "h1"
                    && request.repo_root == "/repo"
                    && request.branch == "feat/x"
                    && request.create_branch
        ));
        assert!(matches!(
            serde_json::from_str::<Command>(
                r#"{"op":"remove_worktree","host_id":"h1","path":"/repo-wt","force":true}"#
            )
            .unwrap(),
            Command::RemoveWorktree { host_id, path, force }
                if host_id == "h1" && path == "/repo-wt" && force
        ));
        assert!(matches!(
            serde_json::from_str::<Command>(
                r#"{"op":"remove_worktree","host_id":"h1","path":"/repo-wt"}"#
            )
            .unwrap(),
            Command::RemoveWorktree { force: false, .. }
        ));
    }

    #[test]
    fn snapshot_json_includes_wave3_fields_and_accepts_wave3_handoff_commands() {
        let mut snapshot = kite_app::Snapshot::default();
        snapshot.sessions.push(kite_app::ConversationSession {
            id: "s1".into(),
            provider: "codex".into(),
            title: "Wave 3".into(),
            preview: String::new(),
            cwd: None,
            archived: false,
            updated_ms: 10,
            created_ms: 5,
            agent_id: None,
            status: "working".into(),
            recorded: true,
            subagents: Vec::new(),
            associated_tasks: vec![kite_app::AssociatedTask {
                activity: kite_app::Subagent {
                    id: "delegated/h2/s2".into(),
                    parent_id: "s1".into(),
                    name: "Build".into(),
                    task: "builder".into(),
                    status: "working".into(),
                    updated_ms: 10,
                },
                session: None,
                delegation_policy: Some("auto".into()),
                inherited_from_parent: true,
                role: Some("builder".into()),
                label: Some("Build".into()),
            }],
            subagents_error: false,
            delegation: Some(kite_app::SessionDelegation {
                parent: None,
                spawned_by: None,
                label: Some("Root".into()),
                role: Some("lead".into()),
                policy: kite_app::DelegationPolicy::Strict,
                worktree_isolated: None,
                write_lock: None,
                inherited_from_parent: Some(false),
            }),
            delegated_child: false,
            git_workspace: None,
            handoff: Some(kite_app::SessionHandoffOrigin {
                from_host_id: Some("h0".into()),
                from_machine: Some("wen-h255".into()),
                from_session_id: "s0".into(),
                from_provider: "claude".into(),
                from_title: Some("Seed".into()),
                handed_off_at_ms: 1733640000123,
            }),
            workflow_summary: Some(kite_app::WorkflowStageSummary {
                total: 1,
                running: 1,
                waiting_approval: 0,
                waiting_question: 0,
                completed: 0,
                failed: 0,
            }),
            unread_count: 0,
        });
        let json = value(CoreSnapshot::from(snapshot)).unwrap();
        assert_eq!(json["sessions"][0]["delegation_policy"], "strict");
        assert_eq!(json["sessions"][0]["inherited_from_parent"], false);
        assert_eq!(json["sessions"][0]["role"], "lead");
        assert_eq!(json["sessions"][0]["label"], "Root");
        assert_eq!(
            json["sessions"][0]["handoff_origin"]["from_session_id"],
            "s0"
        );
        assert_eq!(json["sessions"][0]["workflow_summary"]["running"], 1);
        assert_eq!(
            json["sessions"][0]["subagents"][0]["delegation_policy"],
            "auto"
        );
        assert_eq!(
            json["sessions"][0]["subagents"][0]["inherited_from_parent"],
            true
        );

        assert!(matches!(
            serde_json::from_str::<Command>(
                r#"{"op":"prepare_session_handoff","host_id":"h1","session_id":"s1"}"#
            )
            .unwrap(),
            Command::PrepareSessionHandoff {
                host_id,
                session_id,
            } if host_id == "h1" && session_id == "s1"
        ));
        assert!(matches!(
            serde_json::from_str::<Command>(
                r#"{"op":"execute_session_handoff","request":{"source_host_id":"h1","source_session_id":"s1","target_host_id":"h2","target_provider":"claude","prompt":"Continue"}}"#
            )
            .unwrap(),
            Command::ExecuteSessionHandoff { request }
                if request.source_host_id == "h1"
                    && request.target_host_id == "h2"
                    && request.target_provider == "claude"
                    && request.prompt == "Continue"
                    && !request.send_immediately
                    && request.target_cwd.is_none()
                    && request.title.is_none()
        ));
    }
}
