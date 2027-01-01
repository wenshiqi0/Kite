use crate::KiteError;
use std::{path::PathBuf, sync::Arc};

#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum ClipboardPlatformInfo {
    Linux,
    Macos,
}
impl From<kite_app::ClipboardPlatform> for ClipboardPlatformInfo {
    fn from(value: kite_app::ClipboardPlatform) -> Self {
        match value {
            kite_app::ClipboardPlatform::Linux => Self::Linux,
            kite_app::ClipboardPlatform::Macos => Self::Macos,
        }
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct RemoteClipboardInfo {
    pub text: String,
    pub platform: ClipboardPlatformInfo,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SessionCleanupInfo {
    pub reclaimed: u32,
    pub retained: u32,
    pub failed: u32,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct HostRecord {
    pub id: String,
    pub host: String,
    pub port: u16,
    pub username: String,
    pub terminal_path: Option<String>,
    pub stream_host: Option<String>,
    pub sunshine_port: u16,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum TerminalBackendKind {
    HerdrCore,
    None,
}
impl From<kite_app::TerminalBackendKind> for TerminalBackendKind {
    fn from(value: kite_app::TerminalBackendKind) -> Self {
        match value {
            kite_app::TerminalBackendKind::HerdrCore => Self::HerdrCore,
            kite_app::TerminalBackendKind::None => Self::None,
        }
    }
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct HostConnectionInfo {
    pub host_id: String,
    pub connection: ConnectionStatus,
    pub terminal_backend: TerminalBackendKind,
    pub resources: Option<HostResourcesInfo>,
    pub sessions: Vec<SessionInfo>,
    pub selected_session: Option<String>,
    pub providers: Vec<ProviderInfo>,
    pub session_sort: SessionSortOrder,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct WorkspaceSessionKey {
    pub host_id: String,
    pub session_id: String,
}

impl From<kite_app::ConnectionPhase> for ConnectionStatus {
    fn from(value: kite_app::ConnectionPhase) -> Self {
        match value {
            kite_app::ConnectionPhase::Disconnected => Self::Disconnected,
            kite_app::ConnectionPhase::Connecting => Self::Connecting,
            kite_app::ConnectionPhase::Reconnecting => Self::Reconnecting,
            kite_app::ConnectionPhase::AwaitingTrust => Self::AwaitingTrust,
            kite_app::ConnectionPhase::Connected => Self::Connected,
            kite_app::ConnectionPhase::Failed => Self::Failed,
        }
    }
}

#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum SessionSortOrder {
    Newest,
    Oldest,
    RecentActivity,
    Title,
}
impl From<SessionSortOrder> for kite_app::SessionSort {
    fn from(value: SessionSortOrder) -> Self {
        match value {
            SessionSortOrder::Newest => Self::Newest,
            SessionSortOrder::Oldest => Self::Oldest,
            SessionSortOrder::RecentActivity => Self::RecentActivity,
            SessionSortOrder::Title => Self::Title,
        }
    }
}
impl From<kite_app::SessionSort> for SessionSortOrder {
    fn from(value: kite_app::SessionSort) -> Self {
        match value {
            kite_app::SessionSort::Newest => Self::Newest,
            kite_app::SessionSort::Oldest => Self::Oldest,
            kite_app::SessionSort::RecentActivity => Self::RecentActivity,
            kite_app::SessionSort::Title => Self::Title,
        }
    }
}

#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum HostMemoryPressure {
    Unknown,
    Normal,
    Warning,
    Critical,
}

#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum MemoryWarningReason {
    None,
    HostMemory,
    AgentBudget,
    StartupReservation,
    MemoryStall,
    RecentOom,
    EnforcementUnavailable,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ResourceProcessInfo {
    pub pid: u32,
    pub name: String,
    pub memory_bytes: u64,
    pub cpu_percent: Option<f64>,
    pub managed: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct PowerProfileInfo {
    pub driver: Option<String>,
    pub governor: Option<String>,
    pub epp: Option<String>,
    pub platform_profile: Option<String>,
    pub boost: Option<bool>,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct GpuTelemetryInfo {
    pub name: String,
    pub driver: String,
    pub utilization_percent: Option<f64>,
    pub temperature_c: Option<f64>,
    pub power_watts: Option<f64>,
    pub vram_used_bytes: Option<u64>,
    pub vram_total_bytes: Option<u64>,
    pub clock_mhz: Option<u32>,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ThermalSensorInfo {
    pub source: String,
    pub label: String,
    pub temp_c: f64,
    pub high_c: Option<f64>,
    pub crit_c: Option<f64>,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct TelemetryPointInfo {
    pub sampled_at_ms: u64,
    pub profile_label: Option<String>,
    pub cpu_percent: Option<f64>,
    pub cpu_freq_mhz: Option<u32>,
    pub load_one: f64,
    pub memory_used_bytes: u64,
    pub memory_total_bytes: u64,
    pub agent_memory_used_bytes: u64,
    pub gpu_percent: Option<f64>,
    pub gpu_temp_c: Option<f64>,
    pub cpu_temp_c: Option<f64>,
    pub storage_temp_c: Option<f64>,
    pub package_power_watts: Option<f64>,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct HostResourcesInfo {
    pub available: bool,
    pub problem: Option<String>,
    pub sampled_at_ms: u64,
    pub cpu_percent: Option<f64>,
    pub cpu_cores: u32,
    pub cpu_threads: u32,
    pub load_one: f64,
    pub load_five: f64,
    pub load_fifteen: f64,
    pub memory_total_bytes: u64,
    pub memory_available_bytes: u64,
    pub swap_total_bytes: u64,
    pub swap_used_bytes: u64,
    pub memory_pressure_some: f64,
    pub memory_pressure_full: f64,
    pub agent_memory_used_bytes: u64,
    pub agent_reclaimable_bytes: u64,
    pub agent_memory_limit_bytes: u64,
    pub agent_migration_reserved_bytes: u64,
    pub agent_startup_reserved_bytes: u64,
    pub agent_kernel_limit_bytes: u64,
    pub agent_cpu_percent: Option<f64>,
    pub agent_process_count: u32,
    pub agent_oom_kills: u64,
    pub budget_supported: bool,
    pub limit_enforced: bool,
    pub memory_pressure: HostMemoryPressure,
    pub reason: MemoryWarningReason,
    pub can_start_agents: bool,
    pub processes: Vec<ResourceProcessInfo>,
    pub power_profile: Option<PowerProfileInfo>,
    pub cpu_freq_mhz: Option<u32>,
    pub cpu_temp_c: Option<f64>,
    pub gpu: Option<GpuTelemetryInfo>,
    pub storage_temp_c: Option<f64>,
    pub wifi_temp_c: Option<f64>,
    pub package_power_watts: Option<f64>,
    pub sensors: Vec<ThermalSensorInfo>,
    pub history: Vec<TelemetryPointInfo>,
}

impl From<kite_app::resources::HostResources> for HostResourcesInfo {
    fn from(value: kite_app::resources::HostResources) -> Self {
        use kite_app::resources::{MemoryPressure as P, ResourceReason as R};
        Self {
            available: value.available,
            problem: value.problem,
            sampled_at_ms: value.sampled_at_ms,
            cpu_percent: value.cpu_percent,
            cpu_cores: value.cpu_cores,
            cpu_threads: value.cpu_threads,
            load_one: value.load_one,
            load_five: value.load_five,
            load_fifteen: value.load_fifteen,
            memory_total_bytes: value.memory_total_bytes,
            memory_available_bytes: value.memory_available_bytes,
            swap_total_bytes: value.swap_total_bytes,
            swap_used_bytes: value.swap_used_bytes,
            memory_pressure_some: value.memory_pressure_some,
            memory_pressure_full: value.memory_pressure_full,
            agent_memory_used_bytes: value.agent_memory_used_bytes,
            agent_reclaimable_bytes: value.agent_reclaimable_bytes,
            agent_memory_limit_bytes: value.agent_memory_limit_bytes,
            agent_migration_reserved_bytes: value.agent_migration_reserved_bytes,
            agent_startup_reserved_bytes: value.agent_startup_reserved_bytes,
            agent_kernel_limit_bytes: value.agent_kernel_limit_bytes,
            agent_cpu_percent: value.agent_cpu_percent,
            agent_process_count: value.agent_process_count,
            agent_oom_kills: value.agent_oom_kills,
            budget_supported: value.budget_supported,
            limit_enforced: value.limit_enforced,
            can_start_agents: value.can_start_agents,
            memory_pressure: match value.memory_pressure {
                P::Unknown => HostMemoryPressure::Unknown,
                P::Normal => HostMemoryPressure::Normal,
                P::Warning => HostMemoryPressure::Warning,
                P::Critical => HostMemoryPressure::Critical,
            },
            reason: match value.reason {
                R::None => MemoryWarningReason::None,
                R::HostMemory => MemoryWarningReason::HostMemory,
                R::AgentBudget => MemoryWarningReason::AgentBudget,
                R::StartupReservation => MemoryWarningReason::StartupReservation,
                R::MemoryStall => MemoryWarningReason::MemoryStall,
                R::RecentOom => MemoryWarningReason::RecentOom,
                R::EnforcementUnavailable => MemoryWarningReason::EnforcementUnavailable,
            },
            processes: value
                .processes
                .into_iter()
                .map(|p| ResourceProcessInfo {
                    pid: p.pid,
                    name: p.name,
                    memory_bytes: p.memory_bytes,
                    cpu_percent: p.cpu_percent,
                    managed: p.managed,
                })
                .collect(),
            power_profile: value.power_profile.map(|p| PowerProfileInfo {
                driver: p.driver,
                governor: p.governor,
                epp: p.epp,
                platform_profile: p.platform_profile,
                boost: p.boost,
            }),
            cpu_freq_mhz: value.cpu_freq_mhz,
            cpu_temp_c: value.cpu_temp_c,
            gpu: value.gpu.map(|g| GpuTelemetryInfo {
                name: g.name,
                driver: g.driver,
                utilization_percent: g.utilization_percent,
                temperature_c: g.temperature_c,
                power_watts: g.power_watts,
                vram_used_bytes: g.vram_used_bytes,
                vram_total_bytes: g.vram_total_bytes,
                clock_mhz: g.clock_mhz,
            }),
            storage_temp_c: value.storage_temp_c,
            wifi_temp_c: value.wifi_temp_c,
            package_power_watts: value.package_power_watts,
            sensors: value
                .sensors
                .into_iter()
                .map(|s| ThermalSensorInfo {
                    source: s.source,
                    label: s.label,
                    temp_c: s.temp_c,
                    high_c: s.high_c,
                    crit_c: s.crit_c,
                })
                .collect(),
            history: value
                .history
                .into_iter()
                .map(|h| TelemetryPointInfo {
                    sampled_at_ms: h.sampled_at_ms,
                    profile_label: h.profile_label,
                    cpu_percent: h.cpu_percent,
                    cpu_freq_mhz: h.cpu_freq_mhz,
                    load_one: h.load_one,
                    memory_used_bytes: h.memory_used_bytes,
                    memory_total_bytes: h.memory_total_bytes,
                    agent_memory_used_bytes: h.agent_memory_used_bytes,
                    gpu_percent: h.gpu_percent,
                    gpu_temp_c: h.gpu_temp_c,
                    cpu_temp_c: h.cpu_temp_c,
                    storage_temp_c: h.storage_temp_c,
                    package_power_watts: h.package_power_watts,
                })
                .collect(),
        }
    }
}
impl From<HostRecord> for kite_app::SavedHost {
    fn from(h: HostRecord) -> Self {
        Self {
            id: h.id,
            host: h.host,
            port: h.port,
            username: h.username,
            terminal_path: h.terminal_path,
            stream_host: h.stream_host,
            sunshine_port: h.sunshine_port,
        }
    }
}
impl From<kite_app::SavedHost> for HostRecord {
    fn from(h: kite_app::SavedHost) -> Self {
        Self {
            id: h.id,
            host: h.host,
            port: h.port,
            username: h.username,
            terminal_path: h.terminal_path,
            stream_host: h.stream_host,
            sunshine_port: h.sunshine_port,
        }
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct TrustedHostRecord {
    pub address: String,
    pub public_key: String,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct LegacyData {
    pub source: String,
    pub host: Option<HostRecord>,
    pub trusted_keys: Vec<TrustedHostRecord>,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct DeviceKeyInfo {
    pub public_key_openssh: String,
    pub fingerprint: String,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct HostKeyConfirmation {
    pub host_id: String,
    pub address: String,
    pub fingerprint: String,
}
#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum ConnectionStatus {
    Disconnected,
    Connecting,
    Reconnecting,
    AwaitingTrust,
    Connected,
    Failed,
}
#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum ConnectionStep {
    Idle,
    Ssh,
    TerminalDiscovery,
    TerminalApi,
    Agent,
    Ready,
}
#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum DesktopStatus {
    Idle,
    Pairing,
    Starting,
    Streaming,
    Stopping,
    Failed,
}
#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum FailureKind {
    Connection,
    HostNode,
    Authentication,
    HostKeyChanged,
    TerminalMissing,
    TerminalUnsupported,
    TerminalApi,
    Storage,
    InvalidKey,
    InvalidConfiguration,
    Stream,
    AgentStart,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct FailureInfo {
    pub kind: FailureKind,
    pub details: String,
    pub username: String,
    pub trusted_fingerprint: String,
    pub presented_fingerprint: String,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ProviderInfo {
    pub id: String,
    pub managed_chat: bool,
    pub models: bool,
    pub attachments: bool,
    pub skills: bool,
    pub usage: bool,
    pub pause: bool,
    pub terminal: bool,
    pub release: bool,
}
impl From<kite_app::Provider> for ProviderInfo {
    fn from(p: kite_app::Provider) -> Self {
        Self {
            id: p.id,
            managed_chat: p.managed_chat,
            models: p.models,
            attachments: p.attachments,
            skills: p.skills,
            usage: p.usage,
            pause: p.pause,
            terminal: p.terminal,
            release: p.release,
        }
    }
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct AgentInfo {
    pub id: String,
    pub name: Option<String>,
    pub agent: Option<String>,
    pub title: Option<String>,
    pub status: String,
    pub pane_id: String,
    pub cwd: Option<String>,
    pub can_pause: bool,
    pub launch_pending: bool,
    pub managed_ready: bool,
}
#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum ItemRole {
    User,
    Assistant,
    Tool,
    Error,
}
#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum AgentPauseStatus {
    Running,
    Paused,
    Unknown,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum ActivityKind {
    Read,
    Edit,
    Create,
    DeleteClean,
    Search,
    List,
    Test,
    Build,
    Run,
    SendInput,
    Logs,
    GitInspect,
    GitWrite,
    Install,
    Process,
    Request,
    WebSearch,
    WebRead,
    Browser,
    Desktop,
    Screenshot,
    Image,
    Plan,
    SubagentSpawn,
    SubagentWait,
    WaitCommand,
    Mcp,
    Script,
    Other,
    SwitchMode,
}

impl From<kite_app::ActivityKind> for ActivityKind {
    fn from(value: kite_app::ActivityKind) -> Self {
        use kite_app::ActivityKind as K;
        match value {
            K::Read => Self::Read,
            K::Edit => Self::Edit,
            K::Create => Self::Create,
            K::DeleteClean => Self::DeleteClean,
            K::Search => Self::Search,
            K::List => Self::List,
            K::Test => Self::Test,
            K::Build => Self::Build,
            K::Run => Self::Run,
            K::SendInput => Self::SendInput,
            K::Logs => Self::Logs,
            K::GitInspect => Self::GitInspect,
            K::GitWrite => Self::GitWrite,
            K::Install => Self::Install,
            K::Process => Self::Process,
            K::Request => Self::Request,
            K::WebSearch => Self::WebSearch,
            K::WebRead => Self::WebRead,
            K::Browser => Self::Browser,
            K::Desktop => Self::Desktop,
            K::Screenshot => Self::Screenshot,
            K::Image => Self::Image,
            K::Plan => Self::Plan,
            K::SubagentSpawn => Self::SubagentSpawn,
            K::SubagentWait => Self::SubagentWait,
            K::WaitCommand => Self::WaitCommand,
            K::Mcp => Self::Mcp,
            K::Script => Self::Script,
            K::Other => Self::Other,
            K::SwitchMode => Self::SwitchMode,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum ToolDetailInfo {
    DiffStat { added: u32, removed: u32 },
    Directory { path: String },
    Filter { pattern: String },
}

impl From<kite_app::ToolDetail> for ToolDetailInfo {
    fn from(value: kite_app::ToolDetail) -> Self {
        use kite_app::ToolDetail as D;
        match value {
            D::DiffStat { added, removed } => Self::DiffStat { added, removed },
            D::Directory { path } => Self::Directory { path },
            D::Filter { pattern } => Self::Filter { pattern },
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum ToolPhase {
    Running,
    Completed,
    Failed,
    Interrupted,
}

impl From<kite_app::ToolPhase> for ToolPhase {
    fn from(value: kite_app::ToolPhase) -> Self {
        use kite_app::ToolPhase as P;
        match value {
            P::Running => Self::Running,
            P::Completed => Self::Completed,
            P::Failed => Self::Failed,
            P::Interrupted => Self::Interrupted,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ToolActivityInfo {
    pub kind: ActivityKind,
    pub intent: Option<String>,
    pub target: Option<String>,
    #[uniffi(default = None)]
    pub extra_target: Option<String>,
    #[uniffi(default = 0)]
    pub target_total: u32,
    pub detail: Option<ToolDetailInfo>,
    pub phase: ToolPhase,
    pub waits_for: Option<String>,
    #[uniffi(default = None)]
    pub origin_kind: Option<ActivityKind>,
    #[uniffi(default = 0)]
    pub step_total: u32,
    pub hidden: bool,
}

impl From<kite_app::ToolActivity> for ToolActivityInfo {
    fn from(value: kite_app::ToolActivity) -> Self {
        Self {
            kind: value.kind.into(),
            intent: value.intent,
            target: value.target,
            extra_target: value.extra_target,
            target_total: value.target_total,
            detail: value.detail.map(Into::into),
            phase: value.phase.into(),
            waits_for: value.waits_for,
            origin_kind: value.origin_kind.map(Into::into),
            step_total: value.step_total,
            hidden: value.hidden,
        }
    }
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ToolInfo {
    pub kind: ActivityKind,
    pub intent: Option<String>,
    pub target: Option<String>,
    #[uniffi(default = None)]
    pub extra_target: Option<String>,
    #[uniffi(default = 0)]
    pub target_total: u32,
    pub detail: Option<ToolDetailInfo>,
    pub phase: ToolPhase,
    pub waits_for: Option<String>,
    #[uniffi(default = None)]
    pub origin_kind: Option<ActivityKind>,
    #[uniffi(default = 0)]
    pub step_total: u32,
    pub hidden: bool,
    pub name: String,
    pub arguments: String,
    pub output: String,
    pub complete: bool,
    pub failed: bool,
    pub computer: bool,
    #[uniffi(default = None)]
    pub arguments_file_id: Option<String>,
    #[uniffi(default = None)]
    pub output_file_id: Option<String>,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ChatModelInfo {
    pub model: String,
    pub name: String,
    pub description: String,
    pub efforts: Vec<String>,
    pub default_effort: String,
    pub modalities: Vec<String>,
}
impl From<kite_app::ChatModel> for ChatModelInfo {
    fn from(m: kite_app::ChatModel) -> Self {
        Self {
            model: m.model,
            name: m.display_name,
            description: m.description,
            efforts: m
                .supported_reasoning_efforts
                .into_iter()
                .map(|e| e.reasoning_effort)
                .collect(),
            default_effort: m.default_reasoning_effort,
            modalities: m.input_modalities,
        }
    }
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct StandaloneDefaultsInfo {
    pub provider: Option<String>,
    pub model: Option<String>,
    pub effort: Option<String>,
    pub policy: Option<String>,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct StandaloneProviderInfo {
    pub provider: String,
    pub model: Option<String>,
    pub effort: Option<String>,
    pub models: Vec<ChatModelInfo>,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct StandaloneSettingsInfo {
    pub defaults: StandaloneDefaultsInfo,
    pub default_provider: String,
    pub providers: Vec<StandaloneProviderInfo>,
}

impl From<kite_app::StandaloneSettings> for StandaloneSettingsInfo {
    fn from(settings: kite_app::StandaloneSettings) -> Self {
        let d = settings.defaults;
        Self {
            defaults: StandaloneDefaultsInfo {
                provider: d.provider,
                model: d.model,
                effort: d.effort,
                policy: d.policy,
            },
            default_provider: settings.default_provider,
            providers: settings
                .providers
                .into_iter()
                .map(|p| StandaloneProviderInfo {
                    provider: p.provider,
                    model: p.model,
                    effort: p.effort,
                    models: p.models.into_iter().map(Into::into).collect(),
                })
                .collect(),
        }
    }
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct AttachmentInfo {
    pub id: String,
    pub name: String,
    pub mime: String,
    pub size: u64,
    pub generated_image: bool,
}
impl From<kite_app::ChatAttachment> for AttachmentInfo {
    fn from(a: kite_app::ChatAttachment) -> Self {
        Self {
            generated_image: a.path == format!("kite-image:{}", a.id)
                && a.mime.starts_with("image/"),
            id: a.id,
            name: a.name,
            mime: a.mime,
            size: a.size,
        }
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct UploadInfo {
    pub file: AttachmentInfo,
    pub sent: u64,
    pub ready: bool,
    pub failed: bool,
    pub local_path: String,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct UsageWindowInfo {
    pub remaining_percent: u32,
    pub duration_mins: Option<u64>,
    pub resets_at: Option<i64>,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct UsageCreditsInfo {
    pub has_credits: bool,
    pub unlimited: bool,
    pub balance: Option<String>,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct UsageBucketInfo {
    pub id: String,
    pub name: Option<String>,
    pub primary: Option<UsageWindowInfo>,
    pub secondary: Option<UsageWindowInfo>,
    pub credits: Option<UsageCreditsInfo>,
    pub limit_reached: bool,
    pub spend_control_reached: bool,
}
#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum UsageStatus {
    NotLoaded,
    Ready,
    Unavailable,
    Failed,
}
#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum UsageUnavailable {
    None,
    NoAccount,
    UnsupportedAuth,
    NoData,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct UsageResetCreditsInfo {
    pub available_count: u64,
    pub earliest_expires_at: Option<i64>,
    pub expiry_complete: bool,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct AccountUsageInfo {
    pub status: UsageStatus,
    pub unavailable: UsageUnavailable,
    pub loading: bool,
    pub stale: bool,
    pub plan: Option<String>,
    pub buckets: Vec<UsageBucketInfo>,
    pub ordinary_usage_allowed: Option<bool>,
    pub reset_credits: Option<UsageResetCreditsInfo>,
    pub updated_ms: Option<i64>,
}
impl From<kite_app::UsageWindow> for UsageWindowInfo {
    fn from(w: kite_app::UsageWindow) -> Self {
        Self {
            remaining_percent: w.remaining_percent,
            duration_mins: w.duration_mins,
            resets_at: w.resets_at,
        }
    }
}
impl From<kite_app::AccountUsage> for AccountUsageInfo {
    fn from(u: kite_app::AccountUsage) -> Self {
        Self {
            status: match u.status {
                kite_app::UsageStatus::NotLoaded => UsageStatus::NotLoaded,
                kite_app::UsageStatus::Ready => UsageStatus::Ready,
                kite_app::UsageStatus::Unavailable => UsageStatus::Unavailable,
                kite_app::UsageStatus::Failed => UsageStatus::Failed,
            },
            unavailable: match u.unavailable {
                kite_app::UsageUnavailable::None => UsageUnavailable::None,
                kite_app::UsageUnavailable::NoAccount => UsageUnavailable::NoAccount,
                kite_app::UsageUnavailable::UnsupportedAuth => UsageUnavailable::UnsupportedAuth,
                kite_app::UsageUnavailable::NoData => UsageUnavailable::NoData,
            },
            loading: u.loading,
            stale: u.stale,
            plan: u.plan,
            ordinary_usage_allowed: u.ordinary_usage_allowed,
            reset_credits: u.reset_credits.map(|c| UsageResetCreditsInfo {
                available_count: c.available_count,
                earliest_expires_at: c.earliest_expires_at,
                expiry_complete: c.expiry_complete,
            }),
            updated_ms: u.updated_ms,
            buckets: u
                .buckets
                .into_iter()
                .map(|b| UsageBucketInfo {
                    id: b.id,
                    name: b.name,
                    primary: b.primary.map(Into::into),
                    secondary: b.secondary.map(Into::into),
                    credits: b.credits.map(|c| UsageCreditsInfo {
                        has_credits: c.has_credits,
                        unlimited: c.unlimited,
                        balance: c.balance,
                    }),
                    limit_reached: b.limit_reached,
                    spend_control_reached: b.spend_control_reached,
                })
                .collect(),
        }
    }
}
#[derive(Clone, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum HostAccountUsageStatus {
    Ready,
    Offline,
    Unavailable,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ProviderAccountUsageInfo {
    pub provider: String,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub account_label: Option<String>,
    pub usage: AccountUsageInfo,
}
impl From<kite_app::AccountUsageRow> for ProviderAccountUsageInfo {
    fn from(row: kite_app::AccountUsageRow) -> Self {
        Self {
            provider: row.provider,
            account_label: row.account_label,
            usage: row.usage.into(),
        }
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct HostAccountUsageInfo {
    pub host_id: String,
    pub host: String,
    pub status: HostAccountUsageStatus,
    pub providers: Vec<ProviderAccountUsageInfo>,
}
impl From<kite_app::HostAccountUsageStatus> for HostAccountUsageStatus {
    fn from(status: kite_app::HostAccountUsageStatus) -> Self {
        use kite_app::HostAccountUsageStatus as S;
        match status {
            S::Ready => Self::Ready,
            S::Offline => Self::Offline,
            S::Unavailable => Self::Unavailable,
        }
    }
}
impl From<kite_app::HostAccountUsage> for HostAccountUsageInfo {
    fn from(value: kite_app::HostAccountUsage) -> Self {
        Self {
            host_id: value.host_id,
            host: value.host,
            status: value.status.into(),
            providers: value.providers.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ControlRoomTelemetryInfo {
    pub available: bool,
    pub sampled_at_ms: u64,
    pub cpu_percent: Option<f64>,
    pub memory_used_bytes: u64,
    pub memory_total_bytes: u64,
    pub agent_memory_used_bytes: u64,
    pub agent_memory_limit_bytes: u64,
    pub memory_pressure: HostMemoryPressure,
    pub can_start_agents: bool,
    pub cpu_temp_c: Option<f64>,
    pub gpu_percent: Option<f64>,
    pub gpu_temp_c: Option<f64>,
    pub package_power_watts: Option<f64>,
    pub profile_label: Option<String>,
}
impl From<kite_app::ControlRoomTelemetrySummary> for ControlRoomTelemetryInfo {
    fn from(value: kite_app::ControlRoomTelemetrySummary) -> Self {
        use kite_app::resources::MemoryPressure as P;
        Self {
            available: value.available,
            sampled_at_ms: value.sampled_at_ms,
            cpu_percent: value.cpu_percent,
            memory_used_bytes: value.memory_used_bytes,
            memory_total_bytes: value.memory_total_bytes,
            agent_memory_used_bytes: value.agent_memory_used_bytes,
            agent_memory_limit_bytes: value.agent_memory_limit_bytes,
            memory_pressure: match value.memory_pressure {
                P::Unknown => HostMemoryPressure::Unknown,
                P::Normal => HostMemoryPressure::Normal,
                P::Warning => HostMemoryPressure::Warning,
                P::Critical => HostMemoryPressure::Critical,
            },
            can_start_agents: value.can_start_agents,
            cpu_temp_c: value.cpu_temp_c,
            gpu_percent: value.gpu_percent,
            gpu_temp_c: value.gpu_temp_c,
            package_power_watts: value.package_power_watts,
            profile_label: value.profile_label,
        }
    }
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ControlRoomHostSummaryInfo {
    pub host_id: String,
    pub host_label: String,
    pub address: String,
    pub connection: ConnectionStatus,
    pub terminal_backend: TerminalBackendKind,
    pub active_sessions: u32,
    pub working_sessions: u32,
    pub blocked_sessions: u32,
    pub pending_action_count: u32,
    pub unread_count: u32,
    pub placement_score: Option<u32>,
    pub telemetry: Option<ControlRoomTelemetryInfo>,
    pub account_usage_status: HostAccountUsageStatus,
    pub providers_usage: Vec<ProviderAccountUsageInfo>,
    pub usage_updated_ms: Option<i64>,
}
impl From<kite_app::ControlRoomHostSummary> for ControlRoomHostSummaryInfo {
    fn from(value: kite_app::ControlRoomHostSummary) -> Self {
        Self {
            host_id: value.host_id,
            host_label: value.host_label,
            address: value.address,
            connection: value.connection.into(),
            terminal_backend: value.terminal_backend.into(),
            active_sessions: value.active_sessions,
            working_sessions: value.working_sessions,
            blocked_sessions: value.blocked_sessions,
            pending_action_count: value.pending_action_count,
            unread_count: value.unread_count,
            placement_score: value.placement_score,
            telemetry: value.telemetry.map(Into::into),
            account_usage_status: value.account_usage_status.into(),
            providers_usage: value.providers_usage.into_iter().map(Into::into).collect(),
            usage_updated_ms: value.usage_updated_ms,
        }
    }
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ControlRoomSummaryInfo {
    pub connected_hosts: u32,
    pub total_hosts: u32,
    pub working_sessions: u32,
    pub blocked_sessions: u32,
    pub pending_action_count: u32,
    pub unread_count: u32,
    pub recommended_host_id: Option<String>,
    pub hosts: Vec<ControlRoomHostSummaryInfo>,
}
impl From<kite_app::ControlRoomSummary> for ControlRoomSummaryInfo {
    fn from(value: kite_app::ControlRoomSummary) -> Self {
        Self {
            connected_hosts: value.connected_hosts,
            total_hosts: value.total_hosts,
            working_sessions: value.working_sessions,
            blocked_sessions: value.blocked_sessions,
            pending_action_count: value.pending_action_count,
            unread_count: value.unread_count,
            recommended_host_id: value.recommended_host_id,
            hosts: value.hosts.into_iter().map(Into::into).collect(),
        }
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ChatSkillInfo {
    pub name: String,
    pub description: String,
    pub path: String,
    pub display_name: Option<String>,
    pub short_description: Option<String>,
}
impl From<kite_app::ChatSkill> for ChatSkillInfo {
    fn from(s: kite_app::ChatSkill) -> Self {
        Self {
            name: s.name,
            description: s.description,
            path: s.path,
            display_name: s.display_name,
            short_description: s.short_description,
        }
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SkillDraftInfo {
    pub available: Vec<ChatSkillInfo>,
    pub selected: Vec<ChatSkillInfo>,
    pub loaded: bool,
    pub loading: bool,
    pub details: String,
}
impl From<kite_app::SkillDraft> for SkillDraftInfo {
    fn from(d: kite_app::SkillDraft) -> Self {
        Self {
            available: d.available.into_iter().map(Into::into).collect(),
            selected: d.selected.into_iter().map(Into::into).collect(),
            loaded: d.loaded,
            loading: d.loading,
            details: d.details,
        }
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ComposerInfo {
    pub ready: bool,
    pub loading: bool,
    pub details: String,
    pub models: Vec<ChatModelInfo>,
    pub model: String,
    pub effort: String,
    pub uploads: Vec<UploadInfo>,
    pub usage: AccountUsageInfo,
    pub skills: SkillDraftInfo,
    pub settings: Vec<SessionSettingInfo>,
    #[uniffi(default = None)]
    pub failure_item_id: Option<String>,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SettingChoiceInfo {
    pub value: String,
    pub name: String,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SessionSettingInfo {
    pub id: String,
    pub name: String,
    pub current_value: String,
    pub options: Vec<SettingChoiceInfo>,
}
impl From<kite_app::Composer> for ComposerInfo {
    fn from(c: kite_app::Composer) -> Self {
        Self {
            ready: c.ready,
            loading: c.loading,
            details: c.details,
            failure_item_id: c.failure_item_id,
            usage: c.usage.into(),
            skills: c.skills.into(),
            settings: c
                .settings
                .into_iter()
                .map(|setting| SessionSettingInfo {
                    id: setting.id,
                    name: setting.name,
                    current_value: setting.current_value,
                    options: setting
                        .options
                        .into_iter()
                        .map(|option| SettingChoiceInfo {
                            value: option.value,
                            name: option.name,
                        })
                        .collect(),
                })
                .collect(),
            model: c.selection.model,
            effort: c.selection.effort,
            models: c.models.into_iter().map(Into::into).collect(),
            uploads: c
                .uploads
                .into_iter()
                .map(|u| UploadInfo {
                    ready: !u.failed && !u.attachment.path.is_empty(),
                    file: u.attachment.into(),
                    sent: u.sent,
                    failed: u.failed,
                    local_path: u.local_path,
                })
                .collect(),
        }
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct QuestionReplyInfo {
    pub id: String,
    pub question: String,
    pub answer: String,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ItemOriginInfo {
    pub conversation: String,
    pub item: String,
}
impl From<&kite_app::ChatItemOrigin> for ItemOriginInfo {
    fn from(origin: &kite_app::ChatItemOrigin) -> Self {
        Self {
            conversation: origin.conversation.clone(),
            item: origin.item.clone(),
        }
    }
}
#[derive(Clone, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum ReferenceInfo {
    Live {
        conversation: String,
        item: String,
    },
    Snapshot {
        origin: ItemOriginInfo,
        captured_ms: i64,
        blocks: Vec<BlockInfo>,
    },
}
#[derive(Clone, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum BlockInfo {
    Text {
        text: String,
    },
    SkillSelection {
        names: Vec<String>,
    },
    SkillContext {
        name: String,
        path: String,
        content: String,
    },
    Attachment {
        file: AttachmentInfo,
    },
    Tool {
        tool: ToolInfo,
    },
    QuestionReply {
        reply: QuestionReplyInfo,
    },
    Embed {
        reference: ReferenceInfo,
    },
}
impl BlockInfo {
    fn from_with_activity(
        block: &kite_app::ChatBlock,
        projected: Option<&kite_app::ToolActivity>,
    ) -> Self {
        use kite_app::{ChatBlock as B, ChatReference as R};
        match block {
            B::Text(text) => Self::Text { text: text.clone() },
            B::SkillSelection { names } => Self::SkillSelection {
                names: names.clone(),
            },
            B::SkillContext {
                name,
                path,
                content,
            } => Self::SkillContext {
                name: name.clone(),
                path: path.clone(),
                content: content.clone(),
            },
            B::Attachment(file) => Self::Attachment {
                file: file.clone().into(),
            },
            B::Tool(t) => {
                let activity = projected.cloned().unwrap_or_else(|| t.activity());
                Self::Tool {
                    tool: ToolInfo {
                        kind: activity.kind.into(),
                        intent: activity.intent,
                        target: activity.target,
                        extra_target: activity.extra_target,
                        target_total: activity.target_total,
                        detail: activity.detail.map(Into::into),
                        phase: activity.phase.into(),
                        waits_for: activity.waits_for,
                        origin_kind: activity.origin_kind.map(Into::into),
                        step_total: activity.step_total,
                        hidden: activity.hidden,
                        name: t.name.clone(),
                        arguments: t.arguments.clone(),
                        output: t.output.clone(),
                        complete: t.complete,
                        failed: t.failed,
                        computer: t.computer,
                        arguments_file_id: t.arguments_file.as_ref().map(|file| file.id.clone()),
                        output_file_id: t.output_file.as_ref().map(|file| file.id.clone()),
                    },
                }
            }
            B::QuestionReply(reply) => Self::QuestionReply {
                reply: QuestionReplyInfo {
                    id: reply.id.clone(),
                    question: reply.question.clone(),
                    answer: reply.answer.clone(),
                },
            },
            B::Embed(R::Live { conversation, item }) => Self::Embed {
                reference: ReferenceInfo::Live {
                    conversation: conversation.clone(),
                    item: item.clone(),
                },
            },
            B::Embed(R::Snapshot {
                origin,
                captured_ms,
                blocks,
            }) => Self::Embed {
                reference: ReferenceInfo::Snapshot {
                    origin: origin.into(),
                    captured_ms: *captured_ms,
                    blocks: blocks.iter().map(Into::into).collect(),
                },
            },
        }
    }
}

impl From<&kite_app::ChatBlock> for BlockInfo {
    fn from(block: &kite_app::ChatBlock) -> Self {
        Self::from_with_activity(block, None)
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ItemInfo {
    pub id: String,
    pub role: ItemRole,
    pub blocks: Vec<BlockInfo>,
    pub intermediate: bool,
    pub origin: Option<ItemOriginInfo>,
}
impl ItemInfo {
    fn from_with_activities(
        item: &kite_app::ChatItem,
        activities: &std::collections::HashMap<String, kite_app::ToolActivity>,
    ) -> Self {
        let projected = activities.get(&item.id);
        let item = item.presentation();
        Self {
            id: item.id.clone(),
            role: match item.role {
                kite_app::ChatRole::User => ItemRole::User,
                kite_app::ChatRole::Assistant => ItemRole::Assistant,
                kite_app::ChatRole::Tool => ItemRole::Tool,
                kite_app::ChatRole::Error => ItemRole::Error,
            },
            blocks: item
                .blocks
                .iter()
                .map(|block| BlockInfo::from_with_activity(block, projected))
                .collect(),
            intermediate: item.intermediate,
            origin: item.origin.as_ref().map(Into::into),
        }
    }
}
impl From<&kite_app::ChatItem> for ItemInfo {
    fn from(item: &kite_app::ChatItem) -> Self {
        Self::from_with_activities(item, &std::collections::HashMap::new())
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ApprovalChoice {
    pub label: String,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ApprovalInfo {
    pub id: String,
    pub prompt: String,
    pub explanation: Option<String>,
    pub command: Option<String>,
    pub working_directory: Option<String>,
    pub choices: Vec<ApprovalChoice>,
    pub operation: Option<String>,
    pub details: Vec<ApprovalDetailInfo>,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ApprovalDetailInfo {
    pub name: String,
    pub value: String,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct DesktopInfo {
    pub status: DesktopStatus,
    pub pin: Option<String>,
    pub pairing_name: Option<String>,
    pub stage: i32,
    pub received_frames: u64,
    pub rendered_frames: u64,
    pub takeover: bool,
    pub width: u32,
    pub height: u32,
    pub source_width: u32,
    pub source_height: u32,
    pub fps: u32,
}
#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum ResponsePhase {
    Idle,
    Sending,
    Thinking,
    Tool,
    Responding,
    Waiting,
    Failed,
}
impl From<kite_app::ResponseActivity> for ResponsePhase {
    fn from(a: kite_app::ResponseActivity) -> Self {
        use kite_app::ResponseActivity as A;
        match a {
            A::Idle => Self::Idle,
            A::Sending => Self::Sending,
            A::Thinking => Self::Thinking,
            A::Tool => Self::Tool,
            A::Responding => Self::Responding,
            A::Waiting => Self::Waiting,
            A::Failed => Self::Failed,
        }
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct QuestionOptionInfo {
    pub label: String,
    pub description: String,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct QuestionFieldInfo {
    pub id: String,
    pub header: String,
    pub text: String,
    pub allow_other: bool,
    pub secret: bool,
    pub options: Vec<QuestionOptionInfo>,
    #[uniffi(default = false)]
    pub multi_select: bool,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct QuestionInfo {
    pub id: String,
    pub blocking: bool,
    pub fields: Vec<QuestionFieldInfo>,
}
impl From<kite_app::QuestionPrompt> for QuestionInfo {
    fn from(q: kite_app::QuestionPrompt) -> Self {
        Self {
            id: q.id,
            blocking: q.blocking,
            fields: q
                .questions
                .into_iter()
                .map(|f| QuestionFieldInfo {
                    id: f.id,
                    header: f.header,
                    text: f.question,
                    allow_other: f.is_other,
                    secret: f.is_secret,
                    options: f
                        .options
                        .unwrap_or_default()
                        .into_iter()
                        .map(|o| QuestionOptionInfo {
                            label: o.label,
                            description: o.description,
                        })
                        .collect(),
                    multi_select: f.is_multi_select,
                })
                .collect(),
        }
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct QuestionAnswerInfo {
    pub question_id: String,
    pub value: String,
}
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct GitWorkspaceInfo {
    pub repo_name: String,
    pub repo_root: String,
    pub branch: String,
    pub linked: bool,
    pub write_locked: bool,
}
impl From<kite_app::GitWorkspace> for GitWorkspaceInfo {
    fn from(value: kite_app::GitWorkspace) -> Self {
        Self {
            repo_name: value.repo_name,
            repo_root: value.repo_root,
            branch: value.branch,
            linked: value.linked,
            write_locked: value.write_locked,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct WorktreeInfo {
    pub path: String,
    pub branch: String,
    pub head_sha: String,
    pub linked: bool,
    pub dirty: bool,
    pub active_session_ids: Vec<String>,
    pub write_locked_by: Option<String>,
}
impl From<kite_app::Worktree> for WorktreeInfo {
    fn from(value: kite_app::Worktree) -> Self {
        Self {
            path: value.path,
            branch: value.branch,
            head_sha: value.head_sha,
            linked: value.linked,
            dirty: value.dirty,
            active_session_ids: value.active_session_ids,
            write_locked_by: value.write_locked_by,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct WorktreeRepoInfo {
    pub repo_root: String,
    pub repo_name: String,
    pub worktrees: Vec<WorktreeInfo>,
}
impl From<kite_app::WorktreeRepo> for WorktreeRepoInfo {
    fn from(value: kite_app::WorktreeRepo) -> Self {
        Self {
            repo_root: value.repo_root,
            repo_name: value.repo_name,
            worktrees: value.worktrees.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct WorktreeInventoryInfo {
    pub host_id: String,
    pub roots: Vec<String>,
    pub repos: Vec<WorktreeRepoInfo>,
}
impl From<kite_app::WorktreeInventory> for WorktreeInventoryInfo {
    fn from(value: kite_app::WorktreeInventory) -> Self {
        Self {
            host_id: value.host_id,
            roots: value.roots,
            repos: value.repos.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct CreateWorktreeRequestInfo {
    pub repo_root: String,
    pub branch: String,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub base_ref: Option<String>,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub path: Option<String>,
    #[uniffi(default = false)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub create_branch: bool,
}
impl From<CreateWorktreeRequestInfo> for kite_app::CreateWorktreeRequest {
    fn from(value: CreateWorktreeRequestInfo) -> Self {
        Self {
            repo_root: value.repo_root,
            branch: value.branch,
            base_ref: value.base_ref,
            path: value.path,
            create_branch: value.create_branch,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SessionHandoffOriginInfo {
    pub from_host_id: Option<String>,
    pub from_machine: Option<String>,
    pub from_session_id: String,
    pub from_provider: String,
    pub from_title: Option<String>,
    pub handed_off_at_ms: i64,
}
impl From<kite_app::SessionHandoffOrigin> for SessionHandoffOriginInfo {
    fn from(value: kite_app::SessionHandoffOrigin) -> Self {
        Self {
            from_host_id: value.from_host_id,
            from_machine: value.from_machine,
            from_session_id: value.from_session_id,
            from_provider: value.from_provider,
            from_title: value.from_title,
            handed_off_at_ms: value.handed_off_at_ms,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct WorkflowStageSummaryInfo {
    pub total: u32,
    pub running: u32,
    pub waiting_approval: u32,
    pub waiting_question: u32,
    pub completed: u32,
    pub failed: u32,
}
impl From<kite_app::WorkflowStageSummary> for WorkflowStageSummaryInfo {
    fn from(value: kite_app::WorkflowStageSummary) -> Self {
        Self {
            total: value.total,
            running: value.running,
            waiting_approval: value.waiting_approval,
            waiting_question: value.waiting_question,
            completed: value.completed,
            failed: value.failed,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SessionHandoffBriefInfo {
    pub source_host_id: String,
    pub source_host_label: String,
    pub source_session_id: String,
    pub source_provider: String,
    pub title: String,
    pub cwd: Option<String>,
    pub git_workspace: Option<GitWorkspaceInfo>,
    pub git_status_summary: Option<String>,
    pub git_diff_stat: Option<String>,
    pub recent_summary: String,
    pub suggested_prompt: String,
    pub captured_ms: i64,
}
impl From<kite_app::SessionHandoffBrief> for SessionHandoffBriefInfo {
    fn from(value: kite_app::SessionHandoffBrief) -> Self {
        Self {
            source_host_id: value.source_host_id,
            source_host_label: value.source_host_label,
            source_session_id: value.source_session_id,
            source_provider: value.source_provider,
            title: value.title,
            cwd: value.cwd,
            git_workspace: value.git_workspace.map(Into::into),
            git_status_summary: value.git_status_summary,
            git_diff_stat: value.git_diff_stat,
            recent_summary: value.recent_summary,
            suggested_prompt: value.suggested_prompt,
            captured_ms: value.captured_ms,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ExecuteSessionHandoffRequestInfo {
    pub source_host_id: String,
    pub source_session_id: String,
    pub target_host_id: String,
    pub target_provider: String,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub target_cwd: Option<String>,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub title: Option<String>,
    pub prompt: String,
    #[uniffi(default = false)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub send_immediately: bool,
}
impl From<ExecuteSessionHandoffRequestInfo> for kite_app::ExecuteSessionHandoffRequest {
    fn from(value: ExecuteSessionHandoffRequestInfo) -> Self {
        Self {
            source_host_id: value.source_host_id,
            source_session_id: value.source_session_id,
            target_host_id: value.target_host_id,
            target_provider: value.target_provider,
            target_cwd: value.target_cwd,
            title: value.title,
            prompt: value.prompt,
            send_immediately: value.send_immediately,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SessionHandoffResultInfo {
    pub host_id: String,
    pub session_id: String,
    pub initial_draft: String,
    pub sent: bool,
}
impl From<kite_app::SessionHandoffResult> for SessionHandoffResultInfo {
    fn from(value: kite_app::SessionHandoffResult) -> Self {
        Self {
            host_id: value.host_id,
            session_id: value.session_id,
            initial_draft: value.initial_draft,
            sent: value.sent,
        }
    }
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SessionInfo {
    pub id: String,
    pub provider: String,
    pub title: String,
    pub preview: String,
    pub cwd: Option<String>,
    pub archived: bool,
    pub updated_ms: i64,
    pub agent_id: Option<String>,
    pub status: String,
    pub recorded: bool,
    pub subagents: Vec<SubagentInfo>,
    pub subagents_error: bool,
    #[uniffi(default = false)]
    pub delegated_child: bool,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub git_workspace: Option<GitWorkspaceInfo>,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub delegation_policy: Option<String>,
    #[uniffi(default = false)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub inherited_from_parent: bool,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub role: Option<String>,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub label: Option<String>,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub handoff_origin: Option<SessionHandoffOriginInfo>,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub workflow_summary: Option<WorkflowStageSummaryInfo>,
    #[uniffi(default = 0)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub unread_count: u32,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SubagentInfo {
    pub id: String,
    pub parent_id: String,
    pub name: String,
    pub task: String,
    pub status: String,
    pub updated_ms: i64,
    #[uniffi(default = None)]
    pub host_id: Option<String>,
    #[uniffi(default = None)]
    pub session_id: Option<String>,
    #[uniffi(default = None)]
    pub machine: Option<String>,
    #[uniffi(default = None)]
    pub provider: Option<String>,
    #[uniffi(default = None)]
    pub connected: Option<bool>,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub delegation_policy: Option<String>,
    #[uniffi(default = false)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub inherited_from_parent: bool,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub role: Option<String>,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub label: Option<String>,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(feature = "windows-client", derive(serde::Serialize))]
pub struct SubagentInspectionInfo {
    pub items: Vec<ItemInfo>,
    pub has_older: bool,
}
impl From<kite_app::AssociatedTask> for SubagentInfo {
    fn from(task: kite_app::AssociatedTask) -> Self {
        let value = task.activity;
        Self {
            id: value.id,
            parent_id: value.parent_id,
            name: value.name,
            task: value.task,
            status: value.status,
            updated_ms: value.updated_ms,
            host_id: task.session.as_ref().map(|target| target.host_id.clone()),
            session_id: task
                .session
                .as_ref()
                .map(|target| target.session_id.clone()),
            machine: task.session.as_ref().map(|target| target.machine.clone()),
            provider: task.session.as_ref().map(|target| target.provider.clone()),
            connected: task.session.as_ref().map(|target| target.connected),
            delegation_policy: task.delegation_policy,
            inherited_from_parent: task.inherited_from_parent,
            role: task.role,
            label: task.label,
        }
    }
}
impl From<kite_app::ConversationSession> for SessionInfo {
    fn from(s: kite_app::ConversationSession) -> Self {
        let delegation_policy = s.delegation.as_ref().map(|d| d.policy.as_wire().to_owned());
        let inherited_from_parent = s
            .delegation
            .as_ref()
            .and_then(|d| d.inherited_from_parent)
            .unwrap_or(false);
        let role = s.delegation.as_ref().and_then(|d| d.role.clone());
        let label = s.delegation.as_ref().and_then(|d| d.label.clone());
        Self {
            id: s.id,
            provider: s.provider,
            title: s.title,
            preview: s.preview,
            cwd: s.cwd,
            archived: s.archived,
            updated_ms: s.updated_ms,
            agent_id: s.agent_id,
            status: s.status,
            recorded: s.recorded,
            subagents: s.associated_tasks.into_iter().map(Into::into).collect(),
            subagents_error: s.subagents_error,
            delegated_child: s.delegated_child,
            git_workspace: s.git_workspace.map(Into::into),
            delegation_policy,
            inherited_from_parent,
            role,
            label,
            handoff_origin: s.handoff.map(Into::into),
            workflow_summary: s.workflow_summary.map(Into::into),
            unread_count: s.unread_count,
        }
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct HistoryInfo {
    pub has_older: bool,
    pub loading: bool,
    pub complete: bool,
    pub failed: bool,
    pub waiting: bool,
    pub details: String,
    #[uniffi(default = false)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub has_interior_gap: bool,
    #[uniffi(default = false)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub interior_gap_failed: bool,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub interior_gap_index: Option<u64>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum InboxPendingActionKind {
    Approval,
    Question,
}
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct InboxPendingActionInfo {
    pub host_id: String,
    pub host_label: String,
    pub session_id: String,
    pub session_title: String,
    pub provider: String,
    pub kind: InboxPendingActionKind,
    pub summary: String,
    pub updated_ms: i64,
}
impl From<kite_app::InboxPendingAction> for InboxPendingActionInfo {
    fn from(value: kite_app::InboxPendingAction) -> Self {
        Self {
            host_id: value.host_id,
            host_label: value.host_label,
            session_id: value.session_id,
            session_title: value.session_title,
            provider: value.provider,
            kind: match value.kind {
                kite_app::InboxPendingActionKind::Approval => InboxPendingActionKind::Approval,
                kite_app::InboxPendingActionKind::Question => InboxPendingActionKind::Question,
            },
            summary: value.summary,
            updated_ms: value.updated_ms,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum PushChannelKind {
    Fcm,
    Ntfy,
    UnifiedPush,
}
impl From<PushChannelKind> for kite_app::PushChannel {
    fn from(value: PushChannelKind) -> Self {
        match value {
            PushChannelKind::Fcm => Self::Fcm,
            PushChannelKind::Ntfy => Self::Ntfy,
            PushChannelKind::UnifiedPush => Self::UnifiedPush,
        }
    }
}
impl From<kite_app::PushChannel> for PushChannelKind {
    fn from(value: kite_app::PushChannel) -> Self {
        match value {
            kite_app::PushChannel::Fcm => Self::Fcm,
            kite_app::PushChannel::Ntfy => Self::Ntfy,
            kite_app::PushChannel::UnifiedPush => Self::UnifiedPush,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum PushPrivacyMode {
    Generic,
    Labels,
}
impl From<PushPrivacyMode> for kite_app::PushPrivacyMode {
    fn from(value: PushPrivacyMode) -> Self {
        match value {
            PushPrivacyMode::Generic => Self::Generic,
            PushPrivacyMode::Labels => Self::Labels,
        }
    }
}
impl From<kite_app::PushPrivacyMode> for PushPrivacyMode {
    fn from(value: kite_app::PushPrivacyMode) -> Self {
        match value {
            kite_app::PushPrivacyMode::Generic => Self::Generic,
            kite_app::PushPrivacyMode::Labels => Self::Labels,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct PushRegistrationRequestInfo {
    pub device_id: String,
    pub channel: PushChannelKind,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub token: Option<String>,
    #[uniffi(default = "")]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub project_id: String,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub endpoint: Option<String>,
    pub privacy_mode: PushPrivacyMode,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct PushRegistrationStatusInfo {
    pub configured: bool,
    pub registered: bool,
    pub channel: PushChannelKind,
    pub privacy_mode: PushPrivacyMode,
}
impl From<kite_app::PushRegistrationStatus> for PushRegistrationStatusInfo {
    fn from(value: kite_app::PushRegistrationStatus) -> Self {
        Self {
            configured: value.configured,
            registered: value.registered,
            channel: value.channel.into(),
            privacy_mode: value.privacy_mode.into(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct DesktopHandoffInfo {
    pub host_id: String,
    pub available: bool,
    pub reason: Option<String>,
    pub backend: String,
    pub display: Option<String>,
    pub active_window_title: Option<String>,
    pub width: u32,
    pub height: u32,
    pub screenshot_png: Option<Vec<u8>>,
    pub screenshot_sha256: Option<String>,
    pub captured_ms: i64,
}
impl From<kite_app::DesktopHandoffContext> for DesktopHandoffInfo {
    fn from(value: kite_app::DesktopHandoffContext) -> Self {
        Self {
            host_id: value.host_id,
            available: value.available,
            reason: value.reason,
            backend: value.backend,
            display: value.display,
            active_window_title: value.active_window_title,
            width: value.width,
            height: value.height,
            screenshot_png: value.screenshot_png,
            screenshot_sha256: value.screenshot_sha256,
            captured_ms: value.captured_ms,
        }
    }
}

#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum AgentNoticeKind {
    Completed,
    Attention,
    Question,
    Failed,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct AgentNoticeInfo {
    pub id: String,
    pub host_id: String,
    pub session_id: String,
    pub title: String,
    pub kind: AgentNoticeKind,
    pub created_ms: i64,
    pub read: bool,
    pub alerted: bool,
    #[uniffi(default = None)]
    pub command: Option<String>,
    #[uniffi(default = None)]
    pub cwd: Option<String>,
    #[uniffi(default = None)]
    pub question: Option<String>,
    #[uniffi(default = "")]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub host_label: String,
}
impl From<kite_app::AgentNotice> for AgentNoticeInfo {
    fn from(value: kite_app::AgentNotice) -> Self {
        let (command, cwd, question) = value
            .interaction
            .map(|detail| (detail.command, detail.cwd, detail.question))
            .unwrap_or_default();
        Self {
            id: value.id,
            host_id: value.host_id,
            host_label: value.host_label,
            session_id: value.session_id,
            title: value.title,
            created_ms: value.created_ms,
            read: value.read,
            alerted: value.alerted,
            command,
            cwd,
            question,
            kind: match value.kind {
                kite_app::AgentNoticeKind::Completed => AgentNoticeKind::Completed,
                kite_app::AgentNoticeKind::Attention => AgentNoticeKind::Attention,
                kite_app::AgentNoticeKind::Question => AgentNoticeKind::Question,
                kite_app::AgentNoticeKind::Failed => AgentNoticeKind::Failed,
            },
        }
    }
}
impl From<kite_app::HistoryStatus> for HistoryInfo {
    fn from(v: kite_app::HistoryStatus) -> Self {
        Self {
            has_older: v.has_older,
            loading: v.loading,
            complete: v.complete,
            failed: v.failed,
            waiting: v.waiting,
            details: v.details,
            has_interior_gap: v.has_interior_gap,
            interior_gap_failed: v.interior_gap_failed,
            interior_gap_index: v.interior_gap_index.map(|i| i as u64),
        }
    }
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ConversationEditInfo {
    pub at: u64,
    pub remove: u64,
    pub items: Vec<ItemInfo>,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct ConversationDeltaInfo {
    pub context: String,
    pub revision: u64,
    pub reset: bool,
    pub edits: Vec<ConversationEditInfo>,
}
#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct CoreSnapshot {
    pub notification_revision: u64,
    pub notification_problem: Option<String>,
    pub pending_actions: Vec<InboxPendingActionInfo>,
    pub pending_action_count: u32,
    pub unread_total: u32,
    pub control_room: ControlRoomSummaryInfo,
    pub revision: u64,
    pub initialized: bool,
    pub device_key: Option<DeviceKeyInfo>,
    pub device_id: String,
    pub hosts: Vec<HostRecord>,
    pub host_connections: Vec<HostConnectionInfo>,
    pub workspace_session_order: Vec<WorkspaceSessionKey>,
    pub workspace_session_sort: SessionSortOrder,
    pub session_sort: SessionSortOrder,
    pub selected_host: Option<String>,
    pub connection: ConnectionStatus,
    pub connection_step: ConnectionStep,
    pub pending_host_key: Option<HostKeyConfirmation>,
    pub terminal_backend: TerminalBackendKind,
    pub terminal_version: Option<String>,
    pub terminal_path: Option<String>,
    pub capability: Option<String>,
    pub host_key_fingerprint: Option<String>,
    pub host_resources: Option<HostResourcesInfo>,
    pub agents: Vec<AgentInfo>,
    pub providers: Vec<ProviderInfo>,
    pub selected_agent: Option<String>,
    pub sessions: Vec<SessionInfo>,
    pub selected_session: Option<String>,
    pub agent_output: String,
    pub conversation_context: String,
    pub conversation_count: u64,
    pub conversation_revision: u64,
    pub conversation_available: bool,
    pub history: HistoryInfo,
    pub composer: ComposerInfo,
    pub approval: Option<ApprovalInfo>,
    pub question: Option<QuestionInfo>,
    pub response_phase: ResponsePhase,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub active_tool: Option<ToolActivityInfo>,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub turn_intent: Option<String>,
    pub agent_pause: AgentPauseStatus,
    pub desktop: DesktopInfo,
    pub failure: Option<FailureInfo>,
}

impl From<kite_app::Snapshot> for CoreSnapshot {
    fn from(s: kite_app::Snapshot) -> Self {
        let conversation_context = s.conversation_context();
        use kite_app::{ConnectionPhase as C, DesktopPhase as D, FailureCode as F};
        Self {
            revision: s.revision,
            initialized: s.initialized,
            notification_revision: s.notification_revision,
            notification_problem: s.notification_problem,
            pending_actions: s.pending_actions.into_iter().map(Into::into).collect(),
            pending_action_count: s.pending_action_count,
            unread_total: s.unread_total,
            control_room: s.control_room.into(),
            device_key: s.key.map(|k| DeviceKeyInfo {
                public_key_openssh: k.public_key,
                fingerprint: k.fingerprint,
            }),
            device_id: s.device_id,
            hosts: s.hosts.into_iter().map(Into::into).collect(),
            host_connections: s
                .host_connections
                .into_iter()
                .map(|h| HostConnectionInfo {
                    host_id: h.host_id,
                    connection: h.connection.into(),
                    terminal_backend: h.terminal_backend.into(),
                    resources: h.resources.map(Into::into),
                    sessions: h.sessions.into_iter().map(Into::into).collect(),
                    selected_session: h.selected_session,
                    providers: h.providers.into_iter().map(Into::into).collect(),
                    session_sort: h.session_sort.into(),
                })
                .collect(),
            workspace_session_order: s
                .workspace_session_order
                .into_iter()
                .map(|key| WorkspaceSessionKey {
                    host_id: key.host,
                    session_id: key.conversation,
                })
                .collect(),
            workspace_session_sort: s.workspace_session_sort.into(),
            session_sort: s.session_sort.into(),
            selected_host: s.selected_host,
            connection: match s.connection {
                C::Disconnected => ConnectionStatus::Disconnected,
                C::Connecting => ConnectionStatus::Connecting,
                C::Reconnecting => ConnectionStatus::Reconnecting,
                C::AwaitingTrust => ConnectionStatus::AwaitingTrust,
                C::Connected => ConnectionStatus::Connected,
                C::Failed => ConnectionStatus::Failed,
            },
            connection_step: match s.connection_step {
                kite_app::ConnectionStep::Idle => ConnectionStep::Idle,
                kite_app::ConnectionStep::Ssh => ConnectionStep::Ssh,
                kite_app::ConnectionStep::TerminalDiscovery => ConnectionStep::TerminalDiscovery,
                kite_app::ConnectionStep::TerminalApi => ConnectionStep::TerminalApi,
                kite_app::ConnectionStep::Ready => ConnectionStep::Ready,
                kite_app::ConnectionStep::Agent => ConnectionStep::Agent,
            },
            pending_host_key: s.pending_key.map(|k| HostKeyConfirmation {
                host_id: k.host_id,
                address: k.address,
                fingerprint: k.fingerprint,
            }),
            terminal_backend: s.terminal_backend.into(),
            terminal_version: s.terminal_version,
            terminal_path: s.terminal_path,
            capability: s.capability,
            host_key_fingerprint: s.host_key_fingerprint,
            host_resources: s.host_resources.map(Into::into),
            agents: s
                .agents
                .into_iter()
                .map(|a| AgentInfo {
                    can_pause: s
                        .providers
                        .iter()
                        .any(|p| Some(p.id.as_str()) == a.agent.as_deref() && p.pause),
                    launch_pending: a.launch_pending,
                    managed_ready: a.interactive_ready,
                    id: a.terminal_id,
                    name: a.name,
                    agent: a.agent,
                    title: a.title,
                    status: a.agent_status,
                    pane_id: a.pane_id,
                    cwd: a.cwd,
                })
                .collect(),
            providers: s.providers.into_iter().map(Into::into).collect(),
            selected_agent: s.selected_agent,
            sessions: s.sessions.into_iter().map(Into::into).collect(),
            selected_session: s.selected_session,
            agent_output: s.agent_output,
            conversation_context,
            conversation_count: s.conversation.len() as u64,
            conversation_available: s.conversation_available,
            conversation_revision: s.conversation_revision,
            history: s.history_status.into(),
            composer: s.composer.into(),
            question: s.question.map(Into::into),
            response_phase: s.response_activity.into(),
            active_tool: s.active_tool.map(Into::into),
            turn_intent: s.turn_intent,
            approval: s.approval.map(|a| ApprovalInfo {
                id: a.id,
                prompt: a.prompt,
                explanation: a.explanation,
                command: a.command,
                working_directory: a.working_directory,
                operation: a.operation,
                details: a
                    .details
                    .into_iter()
                    .map(|detail| ApprovalDetailInfo {
                        name: detail.name,
                        value: detail.value,
                    })
                    .collect(),
                choices: a
                    .choices
                    .into_iter()
                    .map(|c| ApprovalChoice { label: c.label })
                    .collect(),
            }),
            agent_pause: match s.agent_pause {
                kite_app::AgentPause::Running => AgentPauseStatus::Running,
                kite_app::AgentPause::Paused => AgentPauseStatus::Paused,
                kite_app::AgentPause::Unknown => AgentPauseStatus::Unknown,
            },
            desktop: DesktopInfo {
                status: match s.desktop.phase {
                    D::Idle => DesktopStatus::Idle,
                    D::Pairing => DesktopStatus::Pairing,
                    D::Starting => DesktopStatus::Starting,
                    D::Streaming => DesktopStatus::Streaming,
                    D::Stopping => DesktopStatus::Stopping,
                    D::Failed => DesktopStatus::Failed,
                },
                pin: s.desktop.pin,
                pairing_name: s.desktop.pairing_name,
                stage: s.desktop.stage,
                received_frames: s.desktop.received,
                rendered_frames: s.desktop.rendered,
                takeover: s.desktop.takeover,
                width: s.desktop.width,
                height: s.desktop.height,
                source_width: s.desktop.source_width,
                source_height: s.desktop.source_height,
                fps: s.desktop.fps,
            },
            failure: s.failure.map(|f| FailureInfo {
                kind: match f.code {
                    F::Connection => FailureKind::Connection,
                    F::HostNode => FailureKind::HostNode,
                    F::Authentication => FailureKind::Authentication,
                    F::HostKeyChanged => FailureKind::HostKeyChanged,
                    F::TerminalMissing => FailureKind::TerminalMissing,
                    F::TerminalUnsupported => FailureKind::TerminalUnsupported,
                    F::TerminalApi => FailureKind::TerminalApi,
                    F::Storage => FailureKind::Storage,
                    F::InvalidKey => FailureKind::InvalidKey,
                    F::InvalidConfiguration => FailureKind::InvalidConfiguration,
                    F::Stream => FailureKind::Stream,
                    F::AgentStart => FailureKind::AgentStart,
                },
                details: f.details,
                username: f.username,
                trusted_fingerprint: f.trusted,
                presented_fingerprint: f.presented,
            }),
        }
    }
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum SecretStoreError {
    #[error("secret storage: {details}")]
    Failure { details: String },
}
#[uniffi::export(callback_interface)]
pub trait SecretStore: Send + Sync {
    fn read(&self, name: String) -> Result<Option<Vec<u8>>, SecretStoreError>;
    fn write(&self, name: String, value: Vec<u8>) -> Result<(), SecretStoreError>;
}
#[uniffi::export(callback_interface)]
pub trait CoreObserver: Send + Sync {
    fn state_changed(&self, snapshot: CoreSnapshot);
}
struct Secrets(Box<dyn SecretStore>);
impl kite_app::SecretStorage for Secrets {
    fn read(&self, name: &str) -> Result<Option<Vec<u8>>, String> {
        self.0.read(name.to_owned()).map_err(|e| e.to_string())
    }
    fn write(&self, name: &str, value: &[u8]) -> Result<(), String> {
        self.0
            .write(name.to_owned(), value.to_vec())
            .map_err(|e| e.to_string())
    }
}
struct Observer(Box<dyn CoreObserver>);
impl kite_app::Observer for Observer {
    fn changed(&self, snapshot: kite_app::Snapshot) {
        self.0.state_changed(snapshot.into());
    }
}

#[derive(Clone, Copy, Debug, uniffi::Enum)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub enum SwarmStatusInfo {
    Empty,
    Ready,
    Unchanged,
    Unavailable,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SwarmGoalInfo {
    pub title: String,
    pub line: String,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SwarmPhaseInfo {
    pub label: String,
    pub index: u32,
    pub total: u32,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SwarmCountsInfo {
    pub active: u32,
    pub waiting: u32,
    pub killed: u32,
    pub done_tasks: u32,
    pub total_tasks: u32,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SwarmChannelInfo {
    pub name: String,
    pub topic: String,
    pub archived: bool,
    pub message_count: u32,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SwarmMemberInfo {
    pub name: String,
    pub conversation_id: String,
    pub role: String,
    pub status: String,
    pub waiting_on: Option<String>,
    pub parked: bool,
    pub wake_mode: String,
    pub model: String,
    pub workspace_mode: String,
    pub killed: bool,
    pub system_role: bool,
    pub task_title: String,
    pub steps: u32,
    pub posts: u32,
    pub unread: u32,
    pub last_read_seq: u32,
    pub last_post_seq: u32,
    pub last_post_time: String,
    pub activity: String,
    pub activity_kind: String,
    #[uniffi(default = None)]
    #[cfg_attr(feature = "windows-client", serde(default))]
    pub activity_tool: Option<ToolActivityInfo>,
    pub issue_kind: Option<String>,
    pub issue_detail: Option<String>,
    pub updated_ms: i64,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SwarmTaskInfo {
    pub id: String,
    pub title: String,
    pub owner: String,
    pub state: String,
    pub note: String,
    pub live_activity: Option<String>,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SwarmThreadInfo {
    pub id: String,
    pub title: String,
    pub goal: String,
    pub state: String,
    pub done_count: u32,
    pub total_count: u32,
    pub members: Vec<String>,
    pub tasks: Vec<SwarmTaskInfo>,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SwarmAlertInfo {
    pub id: String,
    pub kind: String,
    pub severity: String,
    pub title: String,
    pub detail: String,
    pub member: Option<String>,
    pub seq: Option<u32>,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SwarmMessageInfo {
    pub seq: u32,
    pub agent: String,
    pub text: String,
    pub time: String,
    pub time_ms: i64,
    pub channel: String,
    pub mentions: Vec<String>,
    pub is_broadcast: bool,
    pub is_done: bool,
    pub is_control: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SwarmEdgeInfo {
    pub from: String,
    pub to: String,
    pub count: u32,
    pub direct: u32,
    pub via_all: u32,
}

#[derive(Clone, Debug, uniffi::Record)]
#[cfg_attr(
    feature = "windows-client",
    derive(serde::Serialize, serde::Deserialize)
)]
pub struct SwarmSnapshotInfo {
    pub status: SwarmStatusInfo,
    pub etag: String,
    pub swarm_id: String,
    pub title: String,
    pub conversation_id: String,
    pub current_member: String,
    pub head_seq: u32,
    pub finished: bool,
    pub updated_ms: i64,
    pub goal: Option<SwarmGoalInfo>,
    pub headline: String,
    pub phase: Option<SwarmPhaseInfo>,
    pub counts: SwarmCountsInfo,
    pub channels: Vec<SwarmChannelInfo>,
    pub members: Vec<SwarmMemberInfo>,
    pub threads: Vec<SwarmThreadInfo>,
    pub alerts: Vec<SwarmAlertInfo>,
    pub messages: Vec<SwarmMessageInfo>,
    pub messages_offset: u32,
    pub total_messages: u32,
    pub unread_after_seq: u32,
    pub edges: Vec<SwarmEdgeInfo>,
}

#[derive(uniffi::Object)]
pub struct SwarmFeed {
    inner: kite_app::SwarmSubscription,
}

#[derive(uniffi::Object)]
pub struct WorkspaceFeed {
    inner: kite_app::WorkspaceSubscription,
}

#[uniffi::export]
impl WorkspaceFeed {
    pub fn cancel_subscription(&self) {
        self.inner.cancel_subscription();
    }
}

#[uniffi::export]
impl SwarmFeed {
    pub async fn next(&self) -> Option<SwarmSnapshotInfo> {
        self.inner.next().await.map(Into::into)
    }

    pub fn cancel_subscription(&self) {
        self.inner.close();
    }
}

impl From<kite_app::SwarmSnapshot> for SwarmSnapshotInfo {
    fn from(s: kite_app::SwarmSnapshot) -> Self {
        Self {
            status: match s.status {
                kite_app::SwarmStatus::Empty => SwarmStatusInfo::Empty,
                kite_app::SwarmStatus::Ready => SwarmStatusInfo::Ready,
                kite_app::SwarmStatus::Unchanged => SwarmStatusInfo::Unchanged,
                kite_app::SwarmStatus::Unavailable => SwarmStatusInfo::Unavailable,
            },
            etag: s.etag,
            swarm_id: s.swarm_id,
            title: s.title,
            conversation_id: s.conversation_id,
            current_member: s.current_member,
            head_seq: s.head_seq,
            finished: s.finished,
            updated_ms: s.updated_ms,
            goal: s.goal.map(|g| SwarmGoalInfo {
                title: g.title,
                line: g.line,
            }),
            headline: s.headline,
            phase: s.phase.map(|p| SwarmPhaseInfo {
                label: p.label,
                index: p.index,
                total: p.total,
            }),
            counts: SwarmCountsInfo {
                active: s.counts.active,
                waiting: s.counts.waiting,
                killed: s.counts.killed,
                done_tasks: s.counts.done_tasks,
                total_tasks: s.counts.total_tasks,
            },
            channels: s
                .channels
                .into_iter()
                .map(|c| SwarmChannelInfo {
                    name: c.name,
                    topic: c.topic,
                    archived: c.archived,
                    message_count: c.message_count,
                })
                .collect(),
            members: s
                .members
                .into_iter()
                .map(|m| SwarmMemberInfo {
                    name: m.name,
                    conversation_id: m.conversation_id,
                    role: m.role,
                    status: m.status,
                    waiting_on: m.waiting_on,
                    parked: m.parked,
                    wake_mode: m.wake_mode,
                    model: m.model,
                    workspace_mode: m.workspace_mode,
                    killed: m.killed,
                    system_role: m.system_role,
                    task_title: m.task_title,
                    steps: m.steps,
                    posts: m.posts,
                    unread: m.unread,
                    last_read_seq: m.last_read_seq,
                    last_post_seq: m.last_post_seq,
                    last_post_time: m.last_post_time,
                    activity: m.activity,
                    activity_kind: m.activity_kind,
                    activity_tool: m.activity_tool.map(Into::into),
                    issue_kind: m.issue_kind,
                    issue_detail: m.issue_detail,
                    updated_ms: m.updated_ms,
                })
                .collect(),
            threads: s
                .threads
                .into_iter()
                .map(|t| SwarmThreadInfo {
                    id: t.id,
                    title: t.title,
                    goal: t.goal,
                    state: t.state,
                    done_count: t.done_count,
                    total_count: t.total_count,
                    members: t.members,
                    tasks: t
                        .tasks
                        .into_iter()
                        .map(|task| SwarmTaskInfo {
                            id: task.id,
                            title: task.title,
                            owner: task.owner,
                            state: task.state,
                            note: task.note,
                            live_activity: task.live_activity,
                        })
                        .collect(),
                })
                .collect(),
            alerts: s
                .alerts
                .into_iter()
                .map(|a| SwarmAlertInfo {
                    id: a.id,
                    kind: a.kind,
                    severity: a.severity,
                    title: a.title,
                    detail: a.detail,
                    member: a.member,
                    seq: a.seq,
                })
                .collect(),
            messages: s
                .messages
                .into_iter()
                .map(|m| SwarmMessageInfo {
                    seq: m.seq,
                    agent: m.agent,
                    text: m.text,
                    time: m.time,
                    time_ms: m.time_ms,
                    channel: m.channel,
                    mentions: m.mentions,
                    is_broadcast: m.is_broadcast,
                    is_done: m.is_done,
                    is_control: m.is_control,
                })
                .collect(),
            messages_offset: s.messages_offset,
            total_messages: s.total_messages,
            unread_after_seq: s.unread_after_seq,
            edges: s
                .edges
                .into_iter()
                .map(|e| SwarmEdgeInfo {
                    from: e.from,
                    to: e.to,
                    count: e.count,
                    direct: e.direct,
                    via_all: e.via_all,
                })
                .collect(),
        }
    }
}

#[derive(uniffi::Object)]
pub struct KiteCore {
    inner: Arc<kite_app::ClientCore>,
}
#[uniffi::export]
impl KiteCore {
    #[uniffi::constructor]
    pub fn new(
        secret_store: Box<dyn SecretStore>,
        observer: Box<dyn CoreObserver>,
    ) -> Result<Arc<Self>, KiteError> {
        Ok(Arc::new(Self {
            inner: kite_app::ClientCore::new(
                Arc::new(Secrets(secret_store)),
                Arc::new(Observer(observer)),
            ),
        }))
    }
    pub async fn initialize(
        &self,
        data_directory: String,
        device_name: String,
        legacy: LegacyData,
    ) -> Result<(), KiteError> {
        self.inner
            .initialize(
                PathBuf::from(data_directory),
                device_name,
                kite_app::LegacyImport {
                    source: legacy.source,
                    host: legacy.host.map(Into::into),
                    trusted_keys: legacy
                        .trusted_keys
                        .into_iter()
                        .map(|k| (k.address, k.public_key))
                        .collect(),
                },
            )
            .await
            .map_err(Into::into)
    }
    pub fn snapshot(&self) -> Result<CoreSnapshot, KiteError> {
        Ok(self.inner.snapshot().into())
    }
    pub fn recommend_session_host(&self) -> Option<String> {
        self.inner.recommend_session_host()
    }

    pub async fn refresh_session_host_recommendation(&self) -> Option<String> {
        self.inner.refresh_session_host_recommendation().await
    }
    pub async fn register_push(
        &self,
        device_id: String,
        token: Option<String>,
        project_id: String,
    ) -> Result<bool, KiteError> {
        self.inner
            .register_push(device_id, token, project_id)
            .await
            .map_err(Into::into)
    }
    pub async fn register_push_channel(
        &self,
        request: PushRegistrationRequestInfo,
    ) -> Result<PushRegistrationStatusInfo, KiteError> {
        self.inner
            .register_push_channel(kite_app::PushRegistrationRequest {
                device_id: request.device_id,
                channel: request.channel.into(),
                token: request.token,
                project_id: request.project_id,
                endpoint: request.endpoint,
                privacy_mode: request.privacy_mode.into(),
            })
            .await
            .map(Into::into)
            .map_err(Into::into)
    }
    pub async fn receive_push(
        &self,
        id: String,
        kind: AgentNoticeKind,
        session_id: String,
        created_ms: i64,
    ) -> Result<AgentNoticeInfo, KiteError> {
        let kind = match kind {
            AgentNoticeKind::Completed => kite_app::AgentNoticeKind::Completed,
            AgentNoticeKind::Attention => kite_app::AgentNoticeKind::Attention,
            AgentNoticeKind::Question => kite_app::AgentNoticeKind::Question,
            AgentNoticeKind::Failed => kite_app::AgentNoticeKind::Failed,
        };
        self.inner
            .receive_push(id, kind, session_id, created_ms)
            .await
            .map(Into::into)
            .map_err(Into::into)
    }
    pub async fn receive_push_payload(
        &self,
        payload_json: String,
    ) -> Result<AgentNoticeInfo, KiteError> {
        self.inner
            .receive_push_payload(payload_json)
            .await
            .map(Into::into)
            .map_err(Into::into)
    }
    pub fn notifications(&self) -> Vec<AgentNoticeInfo> {
        self.inner
            .notifications()
            .into_iter()
            .map(Into::into)
            .collect()
    }
    pub fn notification_host(&self, id: String) -> Result<String, KiteError> {
        self.inner.notification_host(&id).map_err(Into::into)
    }
    pub async fn load_notification(&self, id: String) -> Result<AgentNoticeInfo, KiteError> {
        self.inner
            .load_notification(id)
            .await
            .map(Into::into)
            .map_err(Into::into)
    }
    pub async fn acknowledge_notification(
        &self,
        id: String,
        read: bool,
        alerted: bool,
    ) -> Result<(), KiteError> {
        self.inner
            .acknowledge_notification(id, read, alerted)
            .await
            .map_err(Into::into)
    }
    pub async fn acknowledge_notifications(
        &self,
        read_ids: Vec<String>,
        alerted_ids: Vec<String>,
    ) -> Result<(), KiteError> {
        self.inner
            .acknowledge_notifications(read_ids, alerted_ids)
            .await
            .map_err(Into::into)
    }
    pub async fn mark_all_notifications_read(&self) -> Result<(), KiteError> {
        self.inner
            .mark_all_notifications_read()
            .await
            .map_err(Into::into)
    }
    pub async fn mark_session_notifications_read(
        &self,
        host_id: String,
        session_id: String,
    ) -> Result<(), KiteError> {
        self.inner
            .mark_session_notifications_read(host_id, session_id)
            .await
            .map_err(Into::into)
    }
    pub async fn set_viewing(
        &self,
        host_id: String,
        session_id: String,
        visible: bool,
    ) -> Result<(), KiteError> {
        self.inner
            .set_viewing(host_id, session_id, visible)
            .await
            .map_err(Into::into)
    }
    pub async fn rename_session(
        &self,
        host_id: String,
        session_id: String,
        title: String,
    ) -> Result<(), KiteError> {
        self.inner
            .rename_session(host_id, session_id, title)
            .await
            .map_err(Into::into)
    }
    pub async fn save_host(&self, host: HostRecord) -> Result<String, KiteError> {
        self.inner.save_host(host.into()).await.map_err(Into::into)
    }
    pub async fn connect(&self, host_id: String) -> Result<(), KiteError> {
        self.inner.connect(host_id).await.map_err(Into::into)
    }
    pub async fn select_host(&self, host_id: String) -> Result<(), KiteError> {
        self.inner.select_host(host_id).await.map_err(Into::into)
    }
    pub async fn disconnect_host(&self, host_id: String) -> Result<(), KiteError> {
        self.inner
            .disconnect_host(host_id)
            .await
            .map_err(Into::into)
    }
    pub async fn disconnect_all(&self) -> Result<(), KiteError> {
        self.inner.disconnect_all().await.map_err(Into::into)
    }
    pub async fn shutdown(&self) -> Result<(), KiteError> {
        self.inner.shutdown().await.map_err(Into::into)
    }
    pub async fn set_session_sort(
        &self,
        host_id: String,
        order: SessionSortOrder,
    ) -> Result<(), KiteError> {
        self.inner
            .set_session_sort(host_id, order.into())
            .await
            .map_err(Into::into)
    }
    pub async fn restore_connection(&self) -> Result<(), KiteError> {
        self.inner.restore_connection().await.map_err(Into::into)
    }
    pub fn network_changed(&self, available: bool) -> Result<(), KiteError> {
        self.inner.network_changed(available);
        Ok(())
    }
    pub async fn refresh_host_resources(&self, host_id: String) -> Result<(), KiteError> {
        self.inner
            .refresh_host_resources(host_id)
            .await
            .map_err(Into::into)
    }
    pub fn subscribe_host_resources(
        &self,
        host_id: String,
    ) -> Result<Arc<WorkspaceFeed>, KiteError> {
        Ok(Arc::new(WorkspaceFeed {
            inner: self.inner.subscribe_host_resources(host_id)?,
        }))
    }
    pub async fn set_agent_memory_limit(
        &self,
        host_id: String,
        bytes: u64,
    ) -> Result<(), KiteError> {
        self.inner
            .set_agent_memory_limit(host_id, bytes)
            .await
            .map_err(Into::into)
    }
    pub async fn trust_host(&self, host_id: String, fingerprint: String) -> Result<(), KiteError> {
        self.inner
            .trust_host(host_id, fingerprint)
            .await
            .map_err(Into::into)
    }
    pub async fn forget_host(&self, host_id: String) -> Result<(), KiteError> {
        self.inner.forget_host(host_id).await.map_err(Into::into)
    }
    pub async fn remove_host(&self, host_id: String) -> Result<(), KiteError> {
        self.inner.remove_host(host_id).await.map_err(Into::into)
    }
    pub async fn disconnect(&self) -> Result<(), KiteError> {
        self.inner.disconnect().await.map_err(Into::into)
    }
    pub async fn ensure_agent(&self, host_id: String) -> Result<(), KiteError> {
        self.inner.ensure_agent(host_id).await.map_err(Into::into)
    }
    pub async fn create_session(
        &self,
        host_id: String,
        provider: String,
        cwd: String,
        title: String,
    ) -> Result<(), KiteError> {
        self.inner
            .create_session(host_id, provider, cwd, title)
            .await
            .map_err(Into::into)
    }
    pub async fn prepare_session_handoff(
        &self,
        host_id: String,
        session_id: String,
    ) -> Result<SessionHandoffBriefInfo, KiteError> {
        self.inner
            .prepare_session_handoff(host_id, session_id)
            .await
            .map(Into::into)
            .map_err(Into::into)
    }
    pub async fn execute_session_handoff(
        &self,
        request: ExecuteSessionHandoffRequestInfo,
    ) -> Result<SessionHandoffResultInfo, KiteError> {
        self.inner
            .execute_session_handoff(request.into())
            .await
            .map(Into::into)
            .map_err(Into::into)
    }
    pub async fn open_session(&self, host_id: String, session_id: String) -> Result<(), KiteError> {
        self.inner
            .open_session(host_id, session_id)
            .await
            .map_err(Into::into)
    }
    pub async fn open_workspace_session(
        &self,
        host_id: String,
        session_id: String,
    ) -> Result<(), KiteError> {
        self.inner
            .open_workspace_session(host_id, session_id)
            .await
            .map_err(Into::into)
    }
    pub async fn set_workspace_sort(&self, order: SessionSortOrder) -> Result<(), KiteError> {
        self.inner
            .set_workspace_sort(order.into())
            .await
            .map_err(Into::into)
    }
    pub async fn resume_session(
        &self,
        host_id: String,
        session_id: String,
    ) -> Result<(), KiteError> {
        self.inner
            .resume_session(host_id, session_id)
            .await
            .map_err(Into::into)
    }
    pub async fn archive_session(
        &self,
        host_id: String,
        session_id: String,
        archived: bool,
        preferred_next: Option<WorkspaceSessionKey>,
    ) -> Result<(), KiteError> {
        self.inner
            .archive_session(
                host_id,
                session_id,
                archived,
                preferred_next
                    .map(|key| kite_app::ConversationKey::new(key.host_id, key.session_id)),
            )
            .await
            .map_err(Into::into)
    }
    pub async fn delete_session(
        &self,
        host_id: String,
        session_id: String,
    ) -> Result<(), KiteError> {
        self.inner
            .delete_session(host_id, session_id)
            .await
            .map_err(Into::into)
    }
    pub async fn release_archived_sessions(
        &self,
        host_id: String,
    ) -> Result<SessionCleanupInfo, KiteError> {
        let result = self.inner.release_archived_sessions(host_id).await?;
        Ok(SessionCleanupInfo {
            reclaimed: result.reclaimed,
            retained: result.retained,
            failed: result.failed,
        })
    }
    pub async fn select_agent(&self, host_id: String, agent_id: String) -> Result<(), KiteError> {
        self.inner
            .select_agent(host_id, agent_id)
            .await
            .map_err(Into::into)
    }
    pub async fn prompt_agent(
        &self,
        host_id: String,
        agent_id: String,
        text: String,
    ) -> Result<(), KiteError> {
        self.inner
            .prompt_agent(host_id, agent_id, text)
            .await
            .map_err(Into::into)
    }
    pub async fn reload_composer(&self) -> Result<(), KiteError> {
        self.inner.reload_composer().await.map_err(Into::into)
    }
    pub async fn refresh_account_usage(&self) -> Result<(), KiteError> {
        self.inner.refresh_account_usage().await.map_err(Into::into)
    }
    pub async fn workspace_account_usage(&self) -> Result<Vec<HostAccountUsageInfo>, KiteError> {
        Ok(self
            .inner
            .workspace_account_usage()
            .await?
            .into_iter()
            .map(Into::into)
            .collect())
    }
    pub async fn refresh_control_room(&self) -> Result<ControlRoomSummaryInfo, KiteError> {
        self.inner
            .refresh_control_room()
            .await
            .map(Into::into)
            .map_err(Into::into)
    }
    pub async fn get_standalone_settings(&self) -> Result<StandaloneSettingsInfo, KiteError> {
        Ok(self.inner.standalone_settings(None).await?.into())
    }
    pub async fn set_standalone_defaults(
        &self,
        defaults: StandaloneDefaultsInfo,
    ) -> Result<StandaloneSettingsInfo, KiteError> {
        let update = kite_app::StandaloneDefaults {
            provider: defaults.provider,
            model: defaults.model,
            effort: defaults.effort,
            policy: defaults.policy,
        };
        Ok(self.inner.standalone_settings(Some(update)).await?.into())
    }
    pub async fn list_worktrees(
        &self,
        host_id: String,
    ) -> Result<WorktreeInventoryInfo, KiteError> {
        self.inner
            .list_worktrees(host_id)
            .await
            .map(Into::into)
            .map_err(Into::into)
    }
    pub async fn create_worktree(
        &self,
        host_id: String,
        request: CreateWorktreeRequestInfo,
    ) -> Result<WorktreeInfo, KiteError> {
        self.inner
            .create_worktree(host_id, request.into())
            .await
            .map(Into::into)
            .map_err(Into::into)
    }
    pub async fn remove_worktree(
        &self,
        host_id: String,
        path: String,
        force: bool,
    ) -> Result<(), KiteError> {
        self.inner
            .remove_worktree(host_id, path, force)
            .await
            .map_err(Into::into)
    }
    pub async fn refresh_skills(&self, agent_id: String) -> Result<(), KiteError> {
        self.inner
            .refresh_skills(agent_id)
            .await
            .map_err(Into::into)
    }
    pub async fn select_skill(
        &self,
        host_id: String,
        agent_id: String,
        path: String,
        selected: bool,
    ) -> Result<(), KiteError> {
        self.inner
            .select_skill(host_id, agent_id, path, selected)
            .await
            .map_err(Into::into)
    }
    pub async fn set_chat_model(
        &self,
        host_id: String,
        agent_id: String,
        model: String,
        effort: String,
    ) -> Result<(), KiteError> {
        self.inner
            .set_chat_model(host_id, agent_id, model, effort)
            .await
            .map_err(Into::into)
    }
    pub async fn chat_attachment(&self, context: String, id: String) -> Result<Vec<u8>, KiteError> {
        self.inner
            .chat_attachment(context, id)
            .await
            .map_err(Into::into)
    }
    pub async fn chat_thumbnail(&self, context: String, id: String) -> Result<Vec<u8>, KiteError> {
        self.inner
            .chat_thumbnail(context, id)
            .await
            .map_err(Into::into)
    }
    pub async fn set_chat_setting(
        &self,
        host_id: String,
        agent_id: String,
        setting: String,
        value: String,
    ) -> Result<(), KiteError> {
        self.inner
            .set_chat_setting(host_id, agent_id, setting, value)
            .await
            .map_err(Into::into)
    }
    pub async fn chat_image(&self, context: String, id: String) -> Result<Vec<u8>, KiteError> {
        self.inner.chat_image(context, id).await.map_err(Into::into)
    }
    pub async fn upload_attachment(
        &self,
        host_id: String,
        agent_id: String,
        local_path: String,
        name: String,
        mime: String,
        retry_id: Option<String>,
    ) -> Result<(), KiteError> {
        self.inner
            .upload_attachment(host_id, agent_id, local_path, name, mime, retry_id)
            .await
            .map_err(Into::into)
    }
    pub async fn remove_attachment(
        &self,
        host_id: String,
        agent_id: String,
        upload_id: String,
    ) -> Result<(), KiteError> {
        self.inner
            .remove_attachment(host_id, agent_id, upload_id)
            .await
            .map_err(Into::into)
    }
    pub async fn answer_question(
        &self,
        host_id: String,
        agent_id: String,
        request_id: String,
        answers: Vec<QuestionAnswerInfo>,
    ) -> Result<(), KiteError> {
        self.inner
            .answer_question(
                host_id,
                agent_id,
                request_id,
                answers
                    .into_iter()
                    .map(|a| kite_app::QuestionAnswer {
                        question_id: a.question_id,
                        value: a.value,
                    })
                    .collect(),
            )
            .await
            .map_err(Into::into)
    }
    pub async fn interrupt_agent(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<(), KiteError> {
        self.inner
            .interrupt_agent(host_id, agent_id)
            .await
            .map_err(Into::into)
    }
    pub async fn refresh_terminal_output(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<(), KiteError> {
        self.inner
            .refresh_terminal_output(host_id, agent_id)
            .await
            .map_err(Into::into)
    }

    pub fn subscribe_terminal_output(
        &self,
        host_id: String,
        agent_id: String,
    ) -> Result<Arc<WorkspaceFeed>, KiteError> {
        Ok(Arc::new(WorkspaceFeed {
            inner: self.inner.subscribe_terminal_output(host_id, agent_id)?,
        }))
    }

    pub async fn send_agent_key(
        &self,
        host_id: String,
        agent_id: String,
        key: String,
    ) -> Result<(), KiteError> {
        self.inner
            .send_agent_key(host_id, agent_id, key)
            .await
            .map_err(Into::into)
    }
    pub async fn respond_approval(
        &self,
        host_id: String,
        agent_id: String,
        request_id: String,
        choice: u32,
    ) -> Result<(), KiteError> {
        self.inner
            .respond_approval(host_id, agent_id, request_id, choice)
            .await
            .map_err(Into::into)
    }
    pub async fn set_agent_paused(
        &self,
        host_id: String,
        agent_id: String,
        paused: bool,
    ) -> Result<(), KiteError> {
        self.inner
            .set_agent_paused(host_id, agent_id, paused)
            .await
            .map_err(Into::into)
    }
    pub async fn clear_failure(&self) -> Result<(), KiteError> {
        self.inner.clear_failure().await.map_err(Into::into)
    }
    pub async fn start_desktop(&self, host_id: String, media_target: u64) -> Result<(), KiteError> {
        let sink = media_sink(media_target)?;
        self.inner
            .start_desktop(host_id, sink)
            .await
            .map_err(Into::into)
    }
    pub async fn approve_pairing(&self, host_id: String, pin: String) -> Result<(), KiteError> {
        self.inner
            .approve_pairing(host_id, pin)
            .await
            .map_err(Into::into)
    }
    pub async fn set_takeover(&self, host_id: String, enabled: bool) -> Result<(), KiteError> {
        self.inner
            .set_takeover(host_id, enabled)
            .await
            .map_err(Into::into)
    }
    pub async fn stop_desktop(&self, host_id: String) -> Result<(), KiteError> {
        self.inner.stop_desktop(host_id).await.map_err(Into::into)
    }
    pub async fn capture_desktop_handoff(
        &self,
        host_id: String,
    ) -> Result<DesktopHandoffInfo, KiteError> {
        self.inner
            .capture_desktop_handoff(host_id)
            .await
            .map(Into::into)
            .map_err(Into::into)
    }
    pub fn conversation_since(&self, context: String, revision: u64) -> ConversationDeltaInfo {
        let (delta, conversation, turn_active) = self
            .inner
            .conversation_since_with_context(&context, revision);
        let needs_tools = delta
            .edits
            .iter()
            .any(|edit| edit.items.iter().any(|item| item.tool().is_some()));
        let activities = if needs_tools {
            let full: Vec<kite_app::ChatItem> = conversation
                .iter()
                .map(|item| item.as_ref().clone())
                .collect();
            kite_app::project_tool_activities(&full, turn_active)
        } else {
            std::collections::HashMap::new()
        };
        ConversationDeltaInfo {
            context: delta.context,
            revision: delta.revision,
            reset: delta.reset,
            edits: delta
                .edits
                .into_iter()
                .map(|e| ConversationEditInfo {
                    at: e.at as u64,
                    remove: e.remove as u64,
                    items: e
                        .items
                        .iter()
                        .map(|item| ItemInfo::from_with_activities(item.as_ref(), &activities))
                        .collect(),
                })
                .collect(),
        }
    }
    pub async fn load_older_history(&self, context: String) -> Result<(), KiteError> {
        self.inner
            .load_older_history(context)
            .await
            .map_err(Into::into)
    }
    pub async fn retry_history(&self) -> Result<(), KiteError> {
        self.inner.retry_history().await.map_err(Into::into)
    }
    pub async fn inspect_subagent(
        &self,
        host_id: String,
        parent_id: String,
        child_id: String,
    ) -> Result<SubagentInspectionInfo, KiteError> {
        let inspection = self
            .inner
            .inspect_subagent(host_id, parent_id, child_id)
            .await?;
        let activities = kite_app::project_tool_activities(&inspection.items, false);
        Ok(SubagentInspectionInfo {
            items: inspection
                .items
                .iter()
                .map(|item| ItemInfo::from_with_activities(item, &activities))
                .collect(),
            has_older: inspection.has_older,
        })
    }
    pub async fn antigravity_swarm(
        &self,
        host_id: String,
        session_id: String,
        etag: Option<String>,
        before: Option<u32>,
    ) -> Result<SwarmSnapshotInfo, KiteError> {
        self.inner
            .antigravity_swarm(host_id, session_id, etag, before)
            .await
            .map(Into::into)
            .map_err(Into::into)
    }
    pub fn subscribe_swarm(
        &self,
        host_id: String,
        session_id: String,
        expanded: bool,
    ) -> Result<Option<Arc<SwarmFeed>>, KiteError> {
        Ok(self
            .inner
            .subscribe_swarm(host_id, session_id, expanded)?
            .map(|inner| Arc::new(SwarmFeed { inner })))
    }
    pub async fn inspect_swarm_member(
        &self,
        host_id: String,
        session_id: String,
        member_name: String,
    ) -> Result<SubagentInspectionInfo, KiteError> {
        let inspection = self
            .inner
            .inspect_swarm_member(host_id, session_id, member_name)
            .await?;
        let activities = kite_app::project_tool_activities(&inspection.items, false);
        Ok(SubagentInspectionInfo {
            items: inspection
                .items
                .iter()
                .map(|item| ItemInfo::from_with_activities(item, &activities))
                .collect(),
            has_older: inspection.has_older,
        })
    }

    pub async fn read_clipboard(&self, host_id: String) -> Result<RemoteClipboardInfo, KiteError> {
        let value = self.inner.read_clipboard(host_id).await?;
        Ok(RemoteClipboardInfo {
            text: value.text,
            platform: value.platform.into(),
        })
    }
    pub async fn write_clipboard(
        &self,
        host_id: String,
        text: String,
    ) -> Result<ClipboardPlatformInfo, KiteError> {
        Ok(self.inner.write_clipboard(host_id, text).await?.into())
    }
    pub async fn synchronize_clipboard(
        &self,
        host_id: String,
        local: Option<String>,
    ) -> Result<Option<String>, KiteError> {
        self.inner
            .synchronize_clipboard(host_id, local)
            .await
            .map_err(Into::into)
    }
}
fn media_sink(id: u64) -> Result<Arc<dyn kite_app::MediaSink>, KiteError> {
    #[cfg(target_os = "android")]
    {
        crate::android::media_sink(id).ok_or(KiteError::MediaUnavailable)
    }
    #[cfg(any(target_os = "macos", target_os = "ios", feature = "windows-client"))]
    {
        crate::media::media_sink(id).ok_or(KiteError::MediaUnavailable)
    }
    #[cfg(not(any(
        target_os = "android",
        target_os = "macos",
        target_os = "ios",
        feature = "windows-client"
    )))]
    {
        let _ = id;
        Err(KiteError::MediaUnavailable)
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn skill_context_reaches_native_as_a_separate_block_without_changing_the_record() {
        let raw = "<skill>\n<name>report</name>\n<path>/skills/report/SKILL.md</path>\n# Report\n\nWrite **clearly**.\n</skill>";
        let item = kite_app::ChatItem::new(
            "skill-context".into(),
            kite_app::ChatRole::User,
            vec![kite_app::ChatBlock::Text(raw.into())],
        );
        let displayed = super::ItemInfo::from(&item);
        assert_eq!(displayed.id, item.id);
        assert!(
            matches!(&displayed.blocks[..], [super::BlockInfo::SkillContext { name, path, content }]
            if name == "report" && path == "/skills/report/SKILL.md" && content == "# Report\n\nWrite **clearly**.")
        );
        assert_eq!(item.text(), raw);
    }
    use super::*;
    use kite_app::{ChatAttachment, ChatBlock, ChatItem, ChatItemOrigin, ChatReference, ChatRole};

    #[test]
    fn cached_worker_reports_reach_native_markdown_as_readable_text() {
        let message = ChatItem::new("worker-final".into(), ChatRole::Assistant, vec![ChatBlock::Text(
            r###"{"status":"completed","summary_markdown":"## 晨间查询\n\n**首要风险**\n\n- [查看 CI](https://example.test/ci)","deliverables":[],"risks":[],"followups":[]}"###.into()
        )]);
        let displayed = ItemInfo::from(&message);
        assert_eq!(displayed.id, message.id);
        assert!(matches!(displayed.role, ItemRole::Assistant));
        assert!(
            matches!(&displayed.blocks[..], [BlockInfo::Text { text }] if text == "## 晨间查询\n\n**首要风险**\n\n- [查看 CI](https://example.test/ci)")
        );
        assert!(message.text().contains("summary_markdown"));
    }

    #[test]
    fn cached_async_message_calls_reach_native_clients_as_assistant_text() {
        let message = ChatItem::new(
            "async-message".into(),
            ChatRole::Tool,
            vec![ChatBlock::Tool(kite_app::ChatTool {
                name: "send_message_to_user_async".into(),
                arguments: r#"{"message":"**Ready**. Continue working."}"#.into(),
                output: r#"{"accepted":true}"#.into(),
                complete: true,
                failed: false,
                computer: false,
                ..Default::default()
            })],
        );
        let displayed = ItemInfo::from(&message);
        assert_eq!(displayed.id, message.id);
        assert!(matches!(displayed.role, ItemRole::Assistant));
        assert!(
            matches!(&displayed.blocks[..], [BlockInfo::Text { text }] if text == "**Ready**. Continue working.")
        );
        assert!(!displayed.intermediate);
        assert!(message.tool().is_some());
    }

    #[test]
    fn native_tool_rows_keep_the_action_separate_from_literal_details() {
        let block = ChatBlock::Tool(kite_app::ChatTool {
            name: "Bash".into(),
            arguments: r#"{"command":"git diff -- private","description":"检查待提交的改动"}"#
                .into(),
            output: "private result".into(),
            complete: true,
            ..Default::default()
        });
        let BlockInfo::Tool { tool } = BlockInfo::from(&block) else {
            panic!("expected a tool block");
        };
        assert_eq!(tool.kind, ActivityKind::GitInspect);
        assert_eq!(tool.intent.as_deref(), Some("检查待提交的改动"));
        assert_eq!(tool.phase, ToolPhase::Completed);
        assert!(!tool.hidden);
        assert_eq!(tool.name, "Bash");
        assert!(tool.arguments.contains("git diff -- private"));
        assert_eq!(tool.output, "private result");
    }

    #[test]
    fn items_cross_the_boundary_as_typed_blocks() {
        let image = ChatAttachment {
            id: "abc".into(),
            name: "generated.png".into(),
            mime: "image/png".into(),
            size: 3,
            path: "kite-image:abc".into(),
        };
        let origin = ChatItemOrigin {
            conversation: "source".into(),
            item: "first".into(),
        };
        let mut item = ChatItem::new(
            "item".into(),
            ChatRole::Assistant,
            vec![
                ChatBlock::Text("body".into()),
                ChatBlock::Attachment(image),
                ChatBlock::Embed(ChatReference::Snapshot {
                    origin: origin.clone(),
                    captured_ms: 7,
                    blocks: vec![ChatBlock::Text("copied".into())],
                }),
            ],
        );
        item.intermediate = true;
        item.origin = Some(origin);
        let info = ItemInfo::from(&item);
        assert_eq!(info.id, "item");
        assert!(matches!(info.role, ItemRole::Assistant));
        assert!(info.intermediate);
        assert_eq!(info.origin.unwrap().item, "first");
        assert!(matches!(&info.blocks[0], BlockInfo::Text { text } if text == "body"));
        assert!(matches!(&info.blocks[1], BlockInfo::Attachment { file } if file.generated_image));
        let BlockInfo::Embed {
            reference: ReferenceInfo::Snapshot { blocks, .. },
        } = &info.blocks[2]
        else {
            panic!("snapshot reference expected");
        };
        assert!(matches!(&blocks[0], BlockInfo::Text { text } if text == "copied"));
    }

    #[test]
    fn unified_inbox_handoff_and_push_types_cross_ffi_cleanly() {
        let mut snapshot = kite_app::Snapshot::default();
        snapshot.unread_total = 3;
        snapshot.pending_action_count = 1;
        snapshot.pending_actions.push(kite_app::InboxPendingAction {
            host_id: "h1".into(),
            host_label: "wen-h255".into(),
            session_id: "s1".into(),
            session_title: "Deploy".into(),
            provider: "codex".into(),
            kind: kite_app::InboxPendingActionKind::Approval,
            summary: "cargo test".into(),
            updated_ms: 42,
        });
        let core_snapshot = CoreSnapshot::from(snapshot);
        assert_eq!(core_snapshot.unread_total, 3);
        assert_eq!(core_snapshot.pending_action_count, 1);
        assert_eq!(core_snapshot.pending_actions.len(), 1);
        assert_eq!(core_snapshot.pending_actions[0].host_label, "wen-h255");
        assert_eq!(
            core_snapshot.pending_actions[0].kind,
            InboxPendingActionKind::Approval
        );

        let handoff = DesktopHandoffInfo::from(kite_app::DesktopHandoffContext {
            host_id: "h1".into(),
            available: true,
            reason: None,
            backend: "x11".into(),
            display: Some(":10".into()),
            active_window_title: Some("Browser".into()),
            width: 1920,
            height: 1080,
            screenshot_png: Some(b"\x89PNG\r\n\x1a\n".to_vec()),
            screenshot_sha256: Some("a".repeat(64)),
            captured_ms: 99,
        });
        assert!(handoff.available);
        assert_eq!(handoff.active_window_title.as_deref(), Some("Browser"));
        assert_eq!(handoff.screenshot_png.as_ref().map(Vec::len), Some(8));

        let status = PushRegistrationStatusInfo::from(kite_app::PushRegistrationStatus {
            configured: true,
            registered: true,
            channel: kite_app::PushChannel::UnifiedPush,
            privacy_mode: kite_app::PushPrivacyMode::Generic,
        });
        assert_eq!(status.channel, PushChannelKind::UnifiedPush);
        assert_eq!(status.privacy_mode, PushPrivacyMode::Generic);
    }

    #[test]
    fn wave2_control_room_worktree_and_terminal_backend_types_cross_ffi_cleanly() {
        let mut snapshot = kite_app::Snapshot::default();
        snapshot.terminal_backend = kite_app::TerminalBackendKind::HerdrCore;
        snapshot.control_room = kite_app::ControlRoomSummary {
            connected_hosts: 1,
            total_hosts: 2,
            working_sessions: 2,
            blocked_sessions: 1,
            pending_action_count: 1,
            unread_count: 3,
            recommended_host_id: Some("h1".into()),
            hosts: vec![kite_app::ControlRoomHostSummary {
                host_id: "h1".into(),
                host_label: "wen-h255".into(),
                address: "100.68.139.34:22".into(),
                connection: kite_app::ConnectionPhase::Connected,
                terminal_backend: kite_app::TerminalBackendKind::HerdrCore,
                active_sessions: 3,
                working_sessions: 2,
                blocked_sessions: 1,
                pending_action_count: 1,
                unread_count: 3,
                placement_score: Some(612),
                telemetry: Some(kite_app::ControlRoomTelemetrySummary {
                    available: true,
                    sampled_at_ms: 1234,
                    cpu_percent: Some(24.5),
                    memory_used_bytes: 8_000_000_000,
                    memory_total_bytes: 32_000_000_000,
                    agent_memory_used_bytes: 1_000_000_000,
                    agent_memory_limit_bytes: 10_000_000_000,
                    memory_pressure: kite_app::resources::MemoryPressure::Normal,
                    can_start_agents: true,
                    cpu_temp_c: Some(58.0),
                    gpu_percent: Some(12.0),
                    gpu_temp_c: Some(46.0),
                    package_power_watts: Some(15.5),
                    profile_label: Some("balanced".into()),
                }),
                account_usage_status: kite_app::HostAccountUsageStatus::Ready,
                providers_usage: vec![kite_app::AccountUsageRow {
                    provider: "claude".into(),
                    account_label: Some("Work Max".into()),
                    usage: kite_app::AccountUsage {
                        status: kite_app::UsageStatus::Unavailable,
                        unavailable: kite_app::UsageUnavailable::NoData,
                        plan: Some("max".into()),
                        ..Default::default()
                    },
                }],
                usage_updated_ms: Some(1733640000000),
            }],
        };
        snapshot.sessions.push(kite_app::ConversationSession {
            id: "s1".into(),
            provider: "codex".into(),
            title: "Wave 2".into(),
            preview: String::new(),
            cwd: Some("/home/user/Kite-wt".into()),
            archived: false,
            updated_ms: 10,
            created_ms: 5,
            agent_id: Some("hc:t1".into()),
            status: "working".into(),
            recorded: true,
            subagents: Vec::new(),
            associated_tasks: Vec::new(),
            subagents_error: false,
            delegation: None,
            delegated_child: false,
            git_workspace: Some(kite_app::GitWorkspace {
                repo_name: "Kite".into(),
                repo_root: "/home/user/Kite".into(),
                branch: "feat/wave2".into(),
                linked: true,
                write_locked: true,
            }),
            handoff: None,
            workflow_summary: None,
            unread_count: 2,
        });
        let ffi_snapshot = CoreSnapshot::from(snapshot);
        assert_eq!(
            ffi_snapshot.terminal_backend,
            TerminalBackendKind::HerdrCore
        );
        assert_eq!(ffi_snapshot.control_room.connected_hosts, 1);
        assert_eq!(
            ffi_snapshot.control_room.recommended_host_id.as_deref(),
            Some("h1")
        );
        assert_eq!(
            ffi_snapshot.control_room.hosts[0].providers_usage[0]
                .account_label
                .as_deref(),
            Some("Work Max")
        );
        assert_eq!(
            ffi_snapshot.sessions[0].git_workspace.as_ref().map(|w| (
                w.repo_name.as_str(),
                w.branch.as_str(),
                w.write_locked
            )),
            Some(("Kite", "feat/wave2", true))
        );

        let inv = WorktreeInventoryInfo::from(kite_app::WorktreeInventory {
            host_id: "h1".into(),
            roots: vec!["/home/user/workspace".into()],
            repos: vec![kite_app::WorktreeRepo {
                repo_root: "/home/user/workspace/Kite".into(),
                repo_name: "Kite".into(),
                worktrees: vec![kite_app::Worktree {
                    path: "/home/user/workspace/Kite-wt".into(),
                    branch: "feat/wave2".into(),
                    head_sha: "e494561".into(),
                    linked: true,
                    dirty: false,
                    active_session_ids: vec!["s1".into()],
                    write_locked_by: Some("s1".into()),
                }],
            }],
        });
        assert_eq!(inv.repos[0].worktrees[0].branch, "feat/wave2");
    }

    #[test]
    fn wave3_delegation_workflow_and_session_handoff_types_cross_ffi_cleanly() {
        let mut snapshot = kite_app::Snapshot::default();
        snapshot.sessions.push(kite_app::ConversationSession {
            id: "s-parent".into(),
            provider: "codex".into(),
            title: "Wave 3".into(),
            preview: String::new(),
            cwd: Some("/home/user/Kite".into()),
            archived: false,
            updated_ms: 50,
            created_ms: 10,
            agent_id: Some("hc:t1".into()),
            status: "working".into(),
            recorded: true,
            subagents: Vec::new(),
            associated_tasks: vec![kite_app::AssociatedTask {
                activity: kite_app::Subagent {
                    id: "delegated/h2/child-1".into(),
                    parent_id: "s-parent".into(),
                    name: "Build core".into(),
                    task: "builder".into(),
                    status: "blocked".into(),
                    updated_ms: 49,
                },
                session: Some(kite_app::AssociatedSession {
                    host_id: "h2".into(),
                    session_id: "child-1".into(),
                    machine: "wen-mini".into(),
                    provider: "antigravity".into(),
                    connected: true,
                }),
                delegation_policy: Some("auto".into()),
                inherited_from_parent: true,
                role: Some("builder".into()),
                label: Some("Build core".into()),
            }],
            subagents_error: false,
            delegation: Some(kite_app::SessionDelegation {
                parent: None,
                spawned_by: None,
                label: Some("Coordinator".into()),
                role: Some("lead".into()),
                policy: kite_app::DelegationPolicy::HumanInTheLoop,
                worktree_isolated: Some(true),
                write_lock: Some(false),
                inherited_from_parent: Some(false),
            }),
            delegated_child: false,
            git_workspace: None,
            handoff: Some(kite_app::SessionHandoffOrigin {
                from_host_id: Some("h0".into()),
                from_machine: Some("wen-h255".into()),
                from_session_id: "s-prev".into(),
                from_provider: "claude".into(),
                from_title: Some("Initial research".into()),
                handed_off_at_ms: 1733640000000,
            }),
            workflow_summary: Some(kite_app::WorkflowStageSummary {
                total: 1,
                running: 0,
                waiting_approval: 1,
                waiting_question: 0,
                completed: 0,
                failed: 0,
            }),
            unread_count: 0,
        });
        let ffi_snapshot = CoreSnapshot::from(snapshot);
        let session = &ffi_snapshot.sessions[0];
        assert_eq!(
            session.delegation_policy.as_deref(),
            Some("human_in_the_loop")
        );
        assert!(!session.inherited_from_parent);
        assert_eq!(session.role.as_deref(), Some("lead"));
        assert_eq!(session.label.as_deref(), Some("Coordinator"));
        assert_eq!(
            session.handoff_origin.as_ref().map(|h| (
                h.from_host_id.as_deref(),
                h.from_session_id.as_str(),
                h.from_provider.as_str(),
                h.handed_off_at_ms
            )),
            Some((Some("h0"), "s-prev", "claude", 1733640000000))
        );
        assert_eq!(
            session.workflow_summary,
            Some(WorkflowStageSummaryInfo {
                total: 1,
                running: 0,
                waiting_approval: 1,
                waiting_question: 0,
                completed: 0,
                failed: 0,
            })
        );
        let sub = &session.subagents[0];
        assert_eq!(sub.delegation_policy.as_deref(), Some("auto"));
        assert!(sub.inherited_from_parent);
        assert_eq!(sub.role.as_deref(), Some("builder"));
        assert_eq!(sub.label.as_deref(), Some("Build core"));
        assert_eq!(sub.host_id.as_deref(), Some("h2"));
        assert_eq!(sub.session_id.as_deref(), Some("child-1"));

        let brief = SessionHandoffBriefInfo::from(kite_app::SessionHandoffBrief {
            source_host_id: "h1".into(),
            source_host_label: "wen-h255".into(),
            source_session_id: "s1".into(),
            source_provider: "codex".into(),
            title: "Wave 3".into(),
            cwd: Some("/repo".into()),
            git_workspace: None,
            git_status_summary: Some("M a.rs".into()),
            git_diff_stat: Some("1 file changed".into()),
            recent_summary: "Recent".into(),
            suggested_prompt: "Continue".into(),
            captured_ms: 42,
        });
        assert_eq!(brief.source_host_label, "wen-h255");
        assert_eq!(brief.suggested_prompt, "Continue");

        let req = kite_app::ExecuteSessionHandoffRequest::from(ExecuteSessionHandoffRequestInfo {
            source_host_id: "h1".into(),
            source_session_id: "s1".into(),
            target_host_id: "h2".into(),
            target_provider: "claude".into(),
            target_cwd: Some("/repo".into()),
            title: Some("Continued".into()),
            prompt: "Finish tests".into(),
            send_immediately: false,
        });
        assert!(!req.send_immediately);
        assert_eq!(req.target_provider, "claude");

        let res = SessionHandoffResultInfo::from(kite_app::SessionHandoffResult {
            host_id: "h2".into(),
            session_id: "s2".into(),
            initial_draft: "Finish tests".into(),
            sent: false,
        });
        assert_eq!(res.host_id, "h2");
        assert_eq!(res.initial_draft, "Finish tests");
        assert!(!res.sent);
    }

    #[test]
    fn conversation_level_tool_projection_and_live_activity_cross_ffi() {
        let exec = ChatItem::new(
            "call-1".into(),
            ChatRole::Tool,
            vec![ChatBlock::Tool(kite_app::ChatTool {
                name: "exec_command".into(),
                arguments: r#"{"cmd":"cargo test -p kite-app"}"#.into(),
                output: "Process running with session ID 7\n".into(),
                complete: true,
                ..Default::default()
            })],
        );
        let poll = ChatItem::new(
            "call-2".into(),
            ChatRole::Tool,
            vec![ChatBlock::Tool(kite_app::ChatTool {
                name: "write_stdin".into(),
                arguments: r#"{"session_id":7,"chars":""}"#.into(),
                complete: false,
                ..Default::default()
            })],
        );
        let items = vec![exec, poll];
        let active_map = kite_app::project_tool_activities(&items, true);
        let poll_running = ItemInfo::from_with_activities(&items[1], &active_map);
        let BlockInfo::Tool { tool } = &poll_running.blocks[0] else {
            panic!("expected tool block");
        };
        assert_eq!(tool.kind, ActivityKind::WaitCommand);
        assert_eq!(tool.waits_for.as_deref(), Some("call-1"));
        assert_eq!(tool.origin_kind, Some(ActivityKind::Test));
        assert_eq!(tool.target.as_deref(), Some("kite-app"));
        assert_eq!(tool.phase, ToolPhase::Running);

        // When turn is no longer active, incomplete call becomes Interrupted.
        let idle_map = kite_app::project_tool_activities(&items, false);
        let poll_interrupted = ItemInfo::from_with_activities(&items[1], &idle_map);
        let BlockInfo::Tool { tool } = &poll_interrupted.blocks[0] else {
            panic!("expected tool block");
        };
        assert_eq!(tool.phase, ToolPhase::Interrupted);

        // CoreSnapshot projects active_tool, turn_intent, unread_total, and HistoryInfo gap fields.
        let mut snapshot = kite_app::Snapshot::default();
        snapshot.unread_total = 5;
        snapshot.active_tool = Some(kite_app::ToolActivity {
            kind: kite_app::ActivityKind::Test,
            intent: None,
            target: Some("kite-app".into()),
            extra_target: None,
            target_total: 0,
            detail: None,
            phase: kite_app::ToolPhase::Running,
            waits_for: None,
            origin_kind: None,
            step_total: 0,
            hidden: false,
        });
        snapshot.turn_intent = Some("正在修复未读计数".into());
        snapshot.history_status.has_interior_gap = true;
        snapshot.history_status.interior_gap_failed = true;
        snapshot.history_status.interior_gap_index = Some(12);
        let ffi = CoreSnapshot::from(snapshot);
        assert_eq!(ffi.unread_total, 5);
        assert_eq!(ffi.active_tool.as_ref().unwrap().kind, ActivityKind::Test);
        assert_eq!(ffi.turn_intent.as_deref(), Some("正在修复未读计数"));
        assert!(ffi.history.has_interior_gap);
        assert!(ffi.history.interior_gap_failed);
        assert_eq!(ffi.history.interior_gap_index, Some(12));
    }
}
