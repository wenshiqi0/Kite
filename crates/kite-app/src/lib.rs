//! kite application layer: drives the domain crates on behalf of the native
//! apps. It is platform-agnostic and knows nothing about FFI; `kite-ffi`
//! adapts it to UniFFI.
//!
//! M1 surface: device keys and a one-shot connect-and-check. Long-lived host
//! sessions and view models arrive with the chat panel.

use kite_ssh::Session;

pub mod core;
#[cfg(feature = "host-node")]
pub mod host_node;
pub mod resources;
pub use core::clipboard::{ClipboardPlatform, RemoteClipboard};
pub use core::*;
pub use kite_agent::composer::skills::{Skill as ChatSkill, SkillDraft};
pub use kite_agent::composer::{
    Attachment as ChatAttachment, Composer, Effort as ChatEffort, Model as ChatModel,
    Selection as ChatSelection, SessionSetting, Upload as ChatUpload,
};
pub use kite_agent::interaction::{
    Activity as ResponseActivity, Answer as QuestionAnswer, OptionItem as QuestionOption, Question,
    QuestionPrompt,
};
pub use kite_agent::notifications::Kind as AgentNoticeKind;
pub use kite_agent::providers::Provider;
pub use kite_agent::usage::{
    AccountUsage, Bucket as UsageBucket, Credits as UsageCredits, ProviderAccountUsage,
    ResetCredits as UsageResetCredits, Status as UsageStatus, Unavailable as UsageUnavailable,
    Window as UsageWindow,
};
pub use kite_agent::{
    ActivityKind, Approval, Block as ChatBlock, Choice, Item as ChatItem,
    ItemOrigin as ChatItemOrigin, Reference as ChatReference, Role as ChatRole, Tool as ChatTool,
    ToolActivity, ToolDetail, ToolPhase, derive_tool_activity, derive_turn_intent,
    format_activity_line, normalize_manual_title, project_tool_activities,
    sanitize_provisional_title,
};
pub use kite_store::Host as SavedHost;
pub use kite_stream::{
    AudioFormat, FRAME_CONFIG, FRAME_KEY, FrameInfo, Input, InputSender, MediaSink, StreamConfig,
    StreamError, VideoFormat,
};

pub use kite_agent::subagents::AssociatedTask;
pub use kite_ssh::{AuthRegistry, KeyPair, LoopbackTestProvider, SshError, Target};
pub use kite_terminal::{BridgeCheck, CheckError};

/// Device key operations the native apps need.
pub mod keys {
    pub use kite_ssh::{describe_private_key, generate_ed25519};
}

/// A host as the user configured it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostSpec {
    pub target: Target,
    /// Absolute path of Herdr Core on the host; `None` searches the usual places.
    pub terminal_path: Option<String>,
}

/// What a successful connect-and-check found.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostCheck {
    pub bridge: BridgeCheck,
    pub host_key_fingerprint: String,
}

#[derive(Debug, thiserror::Error)]
pub enum AppError {
    #[error(transparent)]
    Ssh(#[from] SshError),
    #[error(transparent)]
    TerminalProbe(#[from] CheckError),
    #[error(transparent)]
    Store(#[from] kite_store::StoreError),
    #[error(transparent)]
    Api(#[from] kite_terminal::api::ApiError),
    #[error(transparent)]
    Stream(#[from] kite_stream::StreamError),
    #[error(transparent)]
    AgentProcess(#[from] kite_agent::process::Error),
    #[error(transparent)]
    Composer(#[from] kite_agent::composer::Error),
    #[error("{0}")]
    State(String),
}

/// Connects to the host using [`AuthRegistry::default`] (keyless-first with
/// strict host-key and `ssh-ed25519` fallback) and runs
/// the Herdr Core version probe there. The connection is closed afterwards.
pub async fn check_host(
    host: &HostSpec,
    private_key_openssh: &str,
    trusted_host_key: Option<&str>,
) -> Result<HostCheck, AppError> {
    check_host_with_auth(
        host,
        &AuthRegistry::default(),
        private_key_openssh,
        trusted_host_key,
    )
    .await
}

/// Connects to the host using an explicit [`AuthRegistry`] and runs
/// the Herdr Core version probe there. The connection is closed afterwards.
pub async fn check_host_with_auth(
    host: &HostSpec,
    auth: &AuthRegistry,
    private_key_openssh: &str,
    trusted_host_key: Option<&str>,
) -> Result<HostCheck, AppError> {
    let session =
        Session::connect_with_auth(&host.target, auth, private_key_openssh, trusted_host_key)
            .await?;
    let host_key_fingerprint = session.host_key_fingerprint();
    let result = kite_terminal::check_herdr_core(&session, host.terminal_path.as_deref()).await;
    if let Err(error) = session.close().await {
        log::warn!("closing SSH session failed: {error}");
    }
    let bridge = result?;
    log::info!(
        "terminal {} answered {}",
        bridge.terminal_path,
        bridge.capability
    );
    Ok(HostCheck {
        bridge,
        host_key_fingerprint,
    })
}
