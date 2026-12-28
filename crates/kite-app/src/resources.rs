//! Shared host resource facts, thermal/GPU/power telemetry, and memory admission policy.
pub use kite_telemetry::{
    GpuTelemetry, PowerProfile, TelemetryPoint, ThermalSensor, ThermalTelemetry,
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::time::Duration;

pub const GIB: u64 = 1024 * 1024 * 1024;
pub const DEFAULT_AGENT_MEMORY_LIMIT: u64 = 10 * GIB;
pub const STARTUP_RESERVATION: u64 = GIB;
pub(crate) const PLACEMENT_SAMPLE_MAX_AGE: Duration = Duration::from_secs(15);

pub fn default_agent_memory_limit() -> u64 {
    DEFAULT_AGENT_MEMORY_LIMIT
}

fn default_true() -> bool {
    true
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MemoryPressure {
    #[default]
    Unknown,
    Normal,
    Warning,
    Critical,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ResourceReason {
    None,
    HostMemory,
    AgentBudget,
    StartupReservation,
    MemoryStall,
    RecentOom,
    #[default]
    EnforcementUnavailable,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ProcessResource {
    pub pid: u32,
    pub name: String,
    pub memory_bytes: u64,
    pub cpu_percent: Option<f64>,
    pub managed: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct HostResources {
    pub available: bool,
    pub problem: Option<String>,
    pub sampled_at_ms: u64,
    pub cpu_percent: Option<f64>,
    pub cpu_cores: u32,
    #[serde(default)]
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
    #[serde(default = "default_true")]
    pub budget_supported: bool,
    pub limit_enforced: bool,
    pub memory_pressure: MemoryPressure,
    pub reason: ResourceReason,
    pub can_start_agents: bool,
    pub processes: Vec<ProcessResource>,
    #[serde(default)]
    pub power_profile: Option<PowerProfile>,
    #[serde(default)]
    pub cpu_freq_mhz: Option<u32>,
    #[serde(default)]
    pub cpu_temp_c: Option<f64>,
    #[serde(default)]
    pub gpu: Option<GpuTelemetry>,
    #[serde(default)]
    pub storage_temp_c: Option<f64>,
    #[serde(default)]
    pub wifi_temp_c: Option<f64>,
    #[serde(default)]
    pub package_power_watts: Option<f64>,
    #[serde(default)]
    pub sensors: Vec<ThermalSensor>,
    #[serde(default)]
    pub history: Vec<TelemetryPoint>,
}

impl Default for HostResources {
    fn default() -> Self {
        Self {
            available: false,
            problem: None,
            sampled_at_ms: 0,
            cpu_percent: None,
            cpu_cores: 0,
            cpu_threads: 0,
            load_one: 0.0,
            load_five: 0.0,
            load_fifteen: 0.0,
            memory_total_bytes: 0,
            memory_available_bytes: 0,
            swap_total_bytes: 0,
            swap_used_bytes: 0,
            memory_pressure_some: 0.0,
            memory_pressure_full: 0.0,
            agent_memory_used_bytes: 0,
            agent_reclaimable_bytes: 0,
            agent_memory_limit_bytes: 0,
            agent_migration_reserved_bytes: 0,
            agent_startup_reserved_bytes: 0,
            agent_kernel_limit_bytes: 0,
            agent_cpu_percent: None,
            agent_process_count: 0,
            agent_oom_kills: 0,
            budget_supported: true,
            limit_enforced: false,
            memory_pressure: MemoryPressure::default(),
            reason: ResourceReason::default(),
            can_start_agents: false,
            processes: Vec::new(),
            power_profile: None,
            cpu_freq_mhz: None,
            cpu_temp_c: None,
            gpu: None,
            storage_temp_c: None,
            wifi_temp_c: None,
            package_power_watts: None,
            sensors: Vec::new(),
            history: Vec::new(),
        }
    }
}

impl HostResources {
    pub fn to_telemetry_point(&self) -> TelemetryPoint {
        let used = self
            .memory_total_bytes
            .saturating_sub(self.memory_available_bytes.min(self.memory_total_bytes));
        TelemetryPoint {
            sampled_at_ms: self.sampled_at_ms,
            profile_label: self
                .power_profile
                .as_ref()
                .and_then(PowerProfile::compact_label),
            cpu_percent: self.cpu_percent,
            cpu_freq_mhz: self.cpu_freq_mhz,
            load_one: self.load_one,
            memory_used_bytes: used,
            memory_total_bytes: self.memory_total_bytes,
            agent_memory_used_bytes: self.agent_memory_used_bytes,
            gpu_percent: self.gpu.as_ref().and_then(|g| g.utilization_percent),
            gpu_temp_c: self.gpu.as_ref().and_then(|g| g.temperature_c).or_else(|| {
                self.sensors
                    .iter()
                    .find(|s| {
                        s.source.eq_ignore_ascii_case("amdgpu")
                            || (s.source.eq_ignore_ascii_case("smc")
                                && s.label.eq_ignore_ascii_case("gpu"))
                    })
                    .map(|s| s.temp_c)
            }),
            cpu_temp_c: self.cpu_temp_c,
            storage_temp_c: self.storage_temp_c,
            package_power_watts: self.package_power_watts,
        }
    }

    /// Lower scores are preferred. Admission remains the responsibility of the host.
    pub fn placement_score(&self) -> Option<u32> {
        let pressure = match self.memory_pressure {
            MemoryPressure::Normal => 0,
            MemoryPressure::Warning => 3_000,
            _ => return None,
        };
        if !self.available
            || !self.can_start_agents
            || self.sampled_at_ms == 0
            || self.cpu_cores == 0
            || self.memory_total_bytes == 0
            || self.memory_available_bytes > self.memory_total_bytes
        {
            return None;
        }
        if self.budget_supported && (!self.limit_enforced || self.agent_memory_limit_bytes == 0) {
            return None;
        }
        if self.cpu_temp_c.is_some_and(|temp| temp >= 92.0) {
            return None;
        }
        let cpu = self.cpu_percent.filter(|cpu| (0.0..95.0).contains(cpu))?;
        let host_used = 1.0 - self.memory_available_bytes as f64 / self.memory_total_bytes as f64;
        let memory = if self.budget_supported {
            let agent_used =
                self.agent_memory_used_bytes
                    .saturating_add(self.agent_startup_reserved_bytes) as f64
                    / self.agent_memory_limit_bytes as f64;
            if agent_used >= 1.0 {
                return None;
            }
            host_used.max(agent_used)
        } else {
            host_used
        };
        let thermal_penalty = self
            .cpu_temp_c
            .filter(|&temp| temp >= 82.0)
            .map_or(0, |temp| ((temp - 80.0) * 150.0).round() as u32);
        Some(
            pressure
                + thermal_penalty
                + (cpu * 10.0).round() as u32
                + (memory * 1_000.0).round() as u32
                + self.agent_process_count.min(100),
        )
    }
}

#[derive(Clone, Debug, Deserialize)]
pub struct RawProcessResource {
    pub pid: u32,
    pub name: String,
    pub started: String,
    pub cpu_ticks: u64,
    pub memory_bytes: u64,
    pub managed: bool,
}

#[derive(Clone, Debug, Deserialize)]
pub struct RawResources {
    pub sampled_at_ms: u64,
    pub cpu_total_ticks: u64,
    pub cpu_idle_ticks: u64,
    pub cpu_cores: u32,
    #[serde(default)]
    pub cpu_threads: u32,
    pub load_average: [f64; 3],
    pub memory_total_bytes: u64,
    pub memory_available_bytes: u64,
    pub swap_total_bytes: u64,
    pub swap_used_bytes: u64,
    pub memory_pressure_some: f64,
    pub memory_pressure_full: f64,
    pub agent_current_bytes: u64,
    pub agent_reclaimable_bytes: u64,
    pub agent_reserved_bytes: u64,
    pub agent_effective_limit_bytes: u64,
    pub agent_cpu_usage_usec: u64,
    pub agent_process_count: u32,
    pub agent_oom_kills: u64,
    #[serde(default = "default_true")]
    pub budget_supported: bool,
    pub enforced: bool,
    pub uncontained_owners: u32,
    pub processes: Vec<RawProcessResource>,
    #[serde(default)]
    pub power_profile: Option<PowerProfile>,
    #[serde(default)]
    pub cpu_freq_mhz: Option<u32>,
    #[serde(default)]
    pub gpu: Option<GpuTelemetry>,
    #[serde(default)]
    pub thermal: ThermalTelemetry,
}

impl From<kite_telemetry::RawHostSample> for RawResources {
    fn from(raw: kite_telemetry::RawHostSample) -> Self {
        Self {
            sampled_at_ms: raw.sampled_at_ms,
            cpu_total_ticks: raw.cpu_total_ticks,
            cpu_idle_ticks: raw.cpu_idle_ticks,
            cpu_cores: raw.cpu_cores,
            cpu_threads: raw.cpu_threads,
            load_average: raw.load_average,
            memory_total_bytes: raw.memory_total_bytes,
            memory_available_bytes: raw.memory_available_bytes,
            swap_total_bytes: raw.swap_total_bytes,
            swap_used_bytes: raw.swap_used_bytes,
            memory_pressure_some: raw.memory_pressure_some,
            memory_pressure_full: raw.memory_pressure_full,
            agent_current_bytes: raw.agent_current_bytes,
            agent_reclaimable_bytes: raw.agent_reclaimable_bytes,
            agent_reserved_bytes: raw.agent_reserved_bytes,
            agent_effective_limit_bytes: raw.agent_effective_limit_bytes,
            agent_cpu_usage_usec: raw.agent_cpu_usage_usec,
            agent_process_count: raw.agent_process_count,
            agent_oom_kills: raw.agent_oom_kills,
            budget_supported: raw.budget_supported,
            enforced: raw.enforced,
            uncontained_owners: raw.uncontained_owners,
            processes: raw
                .processes
                .into_iter()
                .map(|p| RawProcessResource {
                    pid: p.pid,
                    name: p.name,
                    started: p.started,
                    cpu_ticks: p.cpu_ticks,
                    memory_bytes: p.memory_bytes,
                    managed: p.managed,
                })
                .collect(),
            power_profile: raw.power_profile,
            cpu_freq_mhz: raw.cpu_freq_mhz,
            gpu: raw.gpu,
            thermal: raw.thermal,
        }
    }
}

#[derive(Default)]
pub struct ResourceTracker {
    previous: Option<RawResources>,
    pressure: MemoryPressure,
    healthy_samples: u8,
    last_oom_ms: Option<u64>,
}

fn ratio(current: u64, previous: u64, total: u64) -> Option<f64> {
    let difference = current.checked_sub(previous)?;
    (total > 0).then(|| (difference as f64 * 100.0 / total as f64).clamp(0.0, 100.0))
}

impl ResourceTracker {
    pub fn observe(
        &mut self,
        raw: RawResources,
        limit: u64,
        startup_reserved: u64,
        configured: bool,
    ) -> HostResources {
        if raw.memory_total_bytes == 0
            || raw.memory_available_bytes > raw.memory_total_bytes
            || raw.cpu_cores == 0
            || raw.processes.len() > 16
        {
            return HostResources::default();
        }
        let previous = self.previous.as_ref();
        let total_delta = previous
            .and_then(|old| raw.cpu_total_ticks.checked_sub(old.cpu_total_ticks))
            .unwrap_or(0);
        let cpu_percent = previous.and_then(|old| {
            let idle = raw.cpu_idle_ticks.checked_sub(old.cpu_idle_ticks)?;
            (total_delta > 0 && idle <= total_delta)
                .then(|| 100.0 * (total_delta - idle) as f64 / total_delta as f64)
        });
        let cpu_threads = raw.cpu_threads.max(raw.cpu_cores);
        let agent_cpu_percent = previous.and_then(|old| {
            let elapsed = raw.sampled_at_ms.checked_sub(old.sampled_at_ms)?;
            ratio(
                raw.agent_cpu_usage_usec,
                old.agent_cpu_usage_usec,
                elapsed
                    .saturating_mul(1000)
                    .saturating_mul(cpu_threads as u64),
            )
        });
        let old_processes: BTreeMap<_, _> = previous
            .map(|old| old.processes.iter().map(|p| (p.pid, p)).collect())
            .unwrap_or_default();
        let processes = raw
            .processes
            .iter()
            .map(|process| ProcessResource {
                pid: process.pid,
                name: process.name.chars().take(64).collect(),
                memory_bytes: process.memory_bytes,
                managed: process.managed,
                cpu_percent: old_processes.get(&process.pid).and_then(|old| {
                    (old.started == process.started)
                        .then(|| ratio(process.cpu_ticks, old.cpu_ticks, total_delta))
                        .flatten()
                }),
            })
            .collect();
        if previous.is_some_and(|old| raw.agent_oom_kills > old.agent_oom_kills) {
            self.last_oom_ms = Some(raw.sampled_at_ms);
        }
        let budget_supported = raw.budget_supported;
        let used = raw
            .agent_current_bytes
            .saturating_sub(raw.agent_reclaimable_bytes)
            .saturating_add(raw.agent_reserved_bytes);
        let effective_limit = if budget_supported { limit } else { 0 };
        let allocated = used.saturating_add(if budget_supported {
            startup_reserved
        } else {
            0
        });
        let enforced = budget_supported
            && configured
            && raw.enforced
            && raw.uncontained_owners == 0
            && raw.agent_effective_limit_bytes > 0
            && raw
                .agent_effective_limit_bytes
                .saturating_add(raw.agent_reserved_bytes)
                <= limit;
        let available_fraction = raw.memory_available_bytes as f64 / raw.memory_total_bytes as f64;
        let budget_fraction = if budget_supported {
            allocated as f64 / limit.max(1) as f64
        } else {
            0.0
        };
        let host_critical =
            raw.memory_available_bytes < 512 * 1024 * 1024 || available_fraction < 0.05;
        let host_warning = available_fraction < 0.15;
        let budget_critical = budget_supported && budget_fraction >= 0.90;
        let budget_warning = budget_supported && budget_fraction >= 0.80;
        let stalled = raw.memory_pressure_full >= 1.0 || raw.memory_pressure_some >= 10.0;
        let severe_stall = raw.memory_pressure_full >= 10.0;
        let recent_oom = budget_supported
            && self
                .last_oom_ms
                .is_some_and(|time| raw.sampled_at_ms.saturating_sub(time) < 60_000);
        let (requested, reason) = if budget_supported && !enforced {
            (
                MemoryPressure::Unknown,
                ResourceReason::EnforcementUnavailable,
            )
        } else if host_critical {
            (MemoryPressure::Critical, ResourceReason::HostMemory)
        } else if budget_critical {
            (MemoryPressure::Critical, ResourceReason::AgentBudget)
        } else if severe_stall {
            (MemoryPressure::Critical, ResourceReason::MemoryStall)
        } else if recent_oom {
            (MemoryPressure::Warning, ResourceReason::RecentOom)
        } else if host_warning {
            (MemoryPressure::Warning, ResourceReason::HostMemory)
        } else if budget_warning {
            (MemoryPressure::Warning, ResourceReason::AgentBudget)
        } else if stalled {
            (MemoryPressure::Warning, ResourceReason::MemoryStall)
        } else {
            (MemoryPressure::Normal, ResourceReason::None)
        };
        // Pressure escalates immediately; recovery needs three healthy samples.
        if requested == MemoryPressure::Normal
            && matches!(
                self.pressure,
                MemoryPressure::Warning | MemoryPressure::Critical
            )
        {
            self.healthy_samples = self.healthy_samples.saturating_add(1);
            if self.healthy_samples >= 3 {
                self.pressure = requested;
            }
        } else {
            self.healthy_samples = 0;
            self.pressure = requested;
        }
        let startup = STARTUP_RESERVATION.min(raw.memory_total_bytes / 4);
        let host_headroom = (raw.memory_total_bytes / 10).max(512 * 1024 * 1024);
        let can_start = if budget_supported {
            enforced
                && self.pressure != MemoryPressure::Critical
                && raw.memory_available_bytes >= host_headroom.saturating_add(startup)
                && allocated.saturating_add(startup) <= limit
        } else {
            self.pressure != MemoryPressure::Critical
                && raw.memory_available_bytes >= host_headroom.saturating_add(startup)
        };
        let reason = if !can_start && reason == ResourceReason::None {
            if budget_supported {
                ResourceReason::StartupReservation
            } else {
                ResourceReason::HostMemory
            }
        } else {
            reason
        };
        let result = HostResources {
            available: true,
            problem: None,
            sampled_at_ms: raw.sampled_at_ms,
            cpu_percent,
            cpu_cores: raw.cpu_cores,
            cpu_threads,
            load_one: raw.load_average[0],
            load_five: raw.load_average[1],
            load_fifteen: raw.load_average[2],
            memory_total_bytes: raw.memory_total_bytes,
            memory_available_bytes: raw.memory_available_bytes,
            swap_total_bytes: raw.swap_total_bytes,
            swap_used_bytes: raw.swap_used_bytes,
            memory_pressure_some: raw.memory_pressure_some,
            memory_pressure_full: raw.memory_pressure_full,
            agent_memory_used_bytes: used,
            agent_reclaimable_bytes: raw.agent_reclaimable_bytes,
            agent_memory_limit_bytes: effective_limit,
            agent_migration_reserved_bytes: raw.agent_reserved_bytes,
            agent_startup_reserved_bytes: if budget_supported {
                startup_reserved
            } else {
                0
            },
            agent_kernel_limit_bytes: if budget_supported {
                raw.agent_effective_limit_bytes
            } else {
                0
            },
            agent_cpu_percent,
            agent_process_count: raw.agent_process_count,
            agent_oom_kills: raw.agent_oom_kills,
            budget_supported,
            limit_enforced: enforced,
            memory_pressure: self.pressure,
            reason,
            can_start_agents: can_start,
            processes,
            power_profile: raw.power_profile.clone(),
            cpu_freq_mhz: raw.cpu_freq_mhz,
            cpu_temp_c: raw.thermal.cpu_temp_c,
            gpu: raw.gpu.clone(),
            storage_temp_c: raw.thermal.storage_temp_c,
            wifi_temp_c: raw.thermal.wifi_temp_c,
            package_power_watts: raw.thermal.package_power_watts,
            sensors: raw.thermal.sensors.clone(),
            history: Vec::new(),
        };
        self.previous = Some(raw);
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn raw() -> RawResources {
        RawResources {
            sampled_at_ms: 1000,
            cpu_total_ticks: 100,
            cpu_idle_ticks: 50,
            cpu_cores: 4,
            cpu_threads: 4,
            load_average: [1.0, 0.5, 0.2],
            memory_total_bytes: 20 * GIB,
            memory_available_bytes: 10 * GIB,
            swap_total_bytes: 4 * GIB,
            swap_used_bytes: GIB,
            memory_pressure_some: 0.0,
            memory_pressure_full: 0.0,
            agent_current_bytes: GIB,
            agent_reclaimable_bytes: 0,
            agent_reserved_bytes: 0,
            agent_effective_limit_bytes: 10 * GIB,
            agent_cpu_usage_usec: 1_000_000,
            agent_process_count: 4,
            agent_oom_kills: 0,
            budget_supported: true,
            enforced: true,
            uncontained_owners: 0,
            processes: vec![RawProcessResource {
                pid: 42,
                name: "codex".into(),
                started: "7".into(),
                cpu_ticks: 10,
                memory_bytes: GIB / 2,
                managed: true,
            }],
            power_profile: None,
            cpu_freq_mhz: None,
            gpu: None,
            thermal: ThermalTelemetry::default(),
        }
    }

    #[test]
    fn cpu_uses_counter_deltas_and_does_not_invent_a_first_sample() {
        let mut tracker = ResourceTracker::default();
        let first = tracker.observe(raw(), 10 * GIB, 0, true);
        assert!(first.cpu_percent.is_none());
        assert!(first.processes[0].cpu_percent.is_none());
        let mut next = raw();
        next.sampled_at_ms = 2000;
        next.cpu_total_ticks = 140;
        next.cpu_idle_ticks = 60;
        next.agent_cpu_usage_usec = 3_000_000;
        next.processes[0].cpu_ticks = 14;
        let second = tracker.observe(next, 10 * GIB, 0, true);
        assert_eq!(second.cpu_percent, Some(75.0));
        assert_eq!(second.processes[0].cpu_percent, Some(10.0));
        assert_eq!(second.agent_cpu_percent, Some(50.0));
    }

    #[test]
    fn placement_uses_cpu_and_the_tighter_memory_budget() {
        let mut profile = ResourceTracker::default().observe(raw(), 10 * GIB, 0, true);
        assert_eq!(profile.placement_score(), None);
        profile.cpu_percent = Some(30.0);
        assert_eq!(profile.placement_score(), Some(804));
        profile.cpu_percent = Some(10.0);
        assert_eq!(profile.placement_score(), Some(604));
        profile.agent_memory_used_bytes = 6 * GIB;
        profile.agent_startup_reserved_bytes = GIB;
        assert_eq!(profile.placement_score(), Some(804));
        profile.memory_pressure = MemoryPressure::Warning;
        assert_eq!(profile.placement_score(), Some(3804));
        profile.cpu_percent = Some(95.0);
        assert_eq!(profile.placement_score(), None);
        profile.cpu_percent = Some(4.0);
        profile.can_start_agents = false;
        assert_eq!(profile.placement_score(), None);
    }

    #[test]
    fn reclaimable_memory_is_available_and_host_pressure_blocks_new_starts() {
        let mut tracker = ResourceTracker::default();
        let healthy = tracker.observe(raw(), 10 * GIB, 0, true);
        assert_eq!(healthy.memory_pressure, MemoryPressure::Normal);
        assert!(healthy.can_start_agents);
        let mut low = raw();
        low.memory_available_bytes = 400 * 1024 * 1024;
        let critical = tracker.observe(low, 10 * GIB, 0, true);
        assert_eq!(critical.reason, ResourceReason::HostMemory);
        assert!(!critical.can_start_agents);
        for index in 0..3 {
            let profile = tracker.observe(raw(), 10 * GIB, 0, true);
            assert_eq!(profile.can_start_agents, index == 2);
        }
    }

    #[test]
    fn agent_budget_includes_migration_and_parallel_startup_reservations() {
        let mut tracker = ResourceTracker::default();
        let mut value = raw();
        value.agent_current_bytes = 5 * GIB;
        value.agent_reserved_bytes = 3 * GIB;
        value.agent_effective_limit_bytes = 7 * GIB;
        let warning = tracker.observe(value.clone(), 10 * GIB, 0, true);
        assert_eq!(warning.agent_memory_used_bytes, 8 * GIB);
        assert_eq!(warning.memory_pressure, MemoryPressure::Warning);
        assert!(warning.can_start_agents);
        let blocked = tracker.observe(value, 10 * GIB, GIB, true);
        assert_eq!(blocked.memory_pressure, MemoryPressure::Critical);
        assert!(!blocked.can_start_agents);
    }

    #[test]
    fn displayed_usage_and_admission_exclude_cache_exactly_once() {
        let mut tracker = ResourceTracker::default();
        let mut value = raw();
        value.agent_current_bytes = 9 * GIB;
        value.agent_reclaimable_bytes = 6 * GIB;
        value.agent_reserved_bytes = GIB;
        value.agent_effective_limit_bytes = 9 * GIB;
        let profile = tracker.observe(value.clone(), 10 * GIB, GIB, true);
        assert_eq!(profile.agent_memory_used_bytes, 4 * GIB);
        assert_eq!(profile.agent_reclaimable_bytes, 6 * GIB);
        assert_eq!(profile.memory_pressure, MemoryPressure::Normal);
        assert!(profile.limit_enforced);
        assert!(profile.can_start_agents);

        value.agent_reclaimable_bytes = GIB;
        let profile = tracker.observe(value, 10 * GIB, 0, true);
        assert_eq!(profile.agent_memory_used_bytes, 9 * GIB);
        assert_eq!(profile.memory_pressure, MemoryPressure::Critical);
        assert!(!profile.can_start_agents);
    }

    #[test]
    fn cache_counter_skew_cannot_discount_migration_reservations() {
        let mut tracker = ResourceTracker::default();
        let mut value = raw();
        value.agent_reclaimable_bytes = 2 * GIB;
        value.agent_reserved_bytes = GIB;
        value.agent_effective_limit_bytes = 9 * GIB;
        let profile = tracker.observe(value, 10 * GIB, 0, true);
        assert_eq!(profile.agent_memory_used_bytes, GIB);
    }

    #[test]
    fn missing_or_looser_kernel_limits_never_claim_enforcement() {
        let mut tracker = ResourceTracker::default();
        for effective in [0, 11 * GIB] {
            let mut value = raw();
            value.agent_effective_limit_bytes = effective;
            let result = tracker.observe(value, 10 * GIB, 0, true);
            assert!(!result.limit_enforced);
            assert!(!result.can_start_agents);
        }
        let result = tracker.observe(raw(), 10 * GIB, 0, false);
        assert!(!result.limit_enforced);
    }

    #[test]
    fn pid_reuse_and_counter_resets_do_not_make_spurious_cpu_spikes() {
        let mut tracker = ResourceTracker::default();
        tracker.observe(raw(), 10 * GIB, 0, true);
        let mut next = raw();
        next.cpu_total_ticks = 150;
        next.processes[0].started = "new-process".into();
        next.processes[0].cpu_ticks = 999999;
        assert!(
            tracker.observe(next, 10 * GIB, 0, true).processes[0]
                .cpu_percent
                .is_none()
        );
        let mut reset = raw();
        reset.cpu_total_ticks = 0;
        assert!(
            tracker
                .observe(reset, 10 * GIB, 0, true)
                .cpu_percent
                .is_none()
        );
    }

    #[test]
    fn stalls_and_a_new_oom_are_visible_even_with_free_host_memory() {
        let mut tracker = ResourceTracker::default();
        tracker.observe(raw(), 10 * GIB, 0, true);
        let mut stalled = raw();
        stalled.memory_pressure_full = 12.0;
        assert!(!tracker.observe(stalled, 10 * GIB, 0, true).can_start_agents);
        let mut killed = raw();
        killed.agent_oom_kills = 1;
        assert_eq!(
            tracker.observe(killed, 10 * GIB, 0, true).reason,
            ResourceReason::RecentOom
        );
    }

    #[test]
    fn thermal_telemetry_propagates_and_steers_placement_away_from_hot_hosts() {
        let mut tracker = ResourceTracker::default();
        let mut sample = raw();
        sample.power_profile = Some(PowerProfile {
            driver: Some("amd-pstate-epp".into()),
            governor: Some("powersave".into()),
            epp: Some("balance_performance".into()),
            platform_profile: Some("balanced".into()),
            boost: Some(true),
        });
        sample.cpu_freq_mhz = Some(3100);
        sample.thermal = ThermalTelemetry {
            cpu_temp_c: Some(58.0),
            gpu_temp_c: Some(46.0),
            storage_temp_c: Some(39.0),
            wifi_temp_c: Some(48.0),
            package_power_watts: Some(14.5),
            sensors: vec![],
        };
        let mut profile = tracker.observe(sample, 10 * GIB, 0, true);
        profile.cpu_percent = Some(20.0);
        let cool = profile.placement_score().unwrap();
        let point = profile.to_telemetry_point();
        assert_eq!(point.cpu_temp_c, Some(58.0));
        assert_eq!(point.cpu_freq_mhz, Some(3100));
        assert_eq!(
            point.profile_label.as_deref(),
            Some("balanced/balance_performance")
        );

        profile.cpu_temp_c = Some(86.0);
        let warm = profile.placement_score().unwrap();
        assert!(warm > cool + 500);

        profile.cpu_temp_c = Some(93.0);
        assert_eq!(profile.placement_score(), None);
    }

    #[test]
    fn agent_cpu_percent_uses_logical_threads_while_preserving_physical_core_count() {
        let mut tracker = ResourceTracker::default();
        let mut first = raw();
        first.cpu_cores = 8;
        first.cpu_threads = 16;
        first.agent_cpu_usage_usec = 1_000_000;
        let first_profile = tracker.observe(first, 10 * GIB, 0, true);
        assert_eq!(first_profile.cpu_cores, 8);
        assert_eq!(first_profile.cpu_threads, 16);

        let mut next = raw();
        next.sampled_at_ms = 2000;
        next.cpu_cores = 8;
        next.cpu_threads = 16;
        // 8 logical-CPU-seconds of cgroup execution in 1 wall-second on a 16-thread host = 50%.
        next.agent_cpu_usage_usec = 9_000_000;
        let second_profile = tracker.observe(next, 10 * GIB, 0, true);
        assert_eq!(second_profile.cpu_cores, 8);
        assert_eq!(second_profile.cpu_threads, 16);
        assert_eq!(second_profile.agent_cpu_percent, Some(50.0));

        // Legacy payload without cpu_threads falls back to cpu_cores.
        let mut legacy_tracker = ResourceTracker::default();
        let mut legacy = raw();
        legacy.cpu_cores = 6;
        legacy.cpu_threads = 0;
        let legacy_profile = legacy_tracker.observe(legacy, 10 * GIB, 0, true);
        assert_eq!(legacy_profile.cpu_cores, 6);
        assert_eq!(legacy_profile.cpu_threads, 6);
    }

    #[test]
    fn host_without_cgroup_budgets_reports_host_pressure_and_scores_placement() {
        let mut tracker = ResourceTracker::default();
        let mut mac_raw = raw();
        mac_raw.budget_supported = false;
        mac_raw.enforced = false;
        mac_raw.agent_effective_limit_bytes = 0;
        mac_raw.memory_total_bytes = 16 * GIB;
        mac_raw.memory_available_bytes = 8 * GIB;
        mac_raw.agent_current_bytes = 2 * GIB;
        mac_raw.agent_process_count = 3;

        let first = tracker.observe(mac_raw.clone(), 0, 0, false);
        assert!(first.available);
        assert!(!first.budget_supported);
        assert!(!first.limit_enforced);
        assert_eq!(first.agent_memory_limit_bytes, 0);
        assert_eq!(first.agent_memory_used_bytes, 2 * GIB);
        assert_eq!(first.memory_pressure, MemoryPressure::Normal);
        assert_eq!(first.reason, ResourceReason::None);
        assert!(first.can_start_agents);
        // No CPU delta on first sample yet -> not scored yet.
        assert_eq!(first.placement_score(), None);

        let mut second_raw = mac_raw.clone();
        second_raw.sampled_at_ms = 2000;
        second_raw.cpu_total_ticks = 200;
        second_raw.cpu_idle_ticks = 130; // 20% CPU used (100 - 80/100)
        let second = tracker.observe(second_raw, 0, 0, false);
        assert_eq!(second.cpu_percent, Some(20.0));
        // 0 (Normal) + 200 (CPU 20%) + 500 (50% host RAM used) + 3 (agent procs) = 703
        assert_eq!(second.placement_score(), Some(703));

        // Thermal penalty & thermal exclusion still apply on hosts without cgroup budgets.
        let mut warm = second.clone();
        warm.cpu_temp_c = Some(86.0);
        assert_eq!(warm.placement_score(), Some(703 + 900));
        warm.cpu_temp_c = Some(92.0);
        assert_eq!(warm.placement_score(), None);

        // Severe macOS VM pressure blocks new starts and removes placement score.
        let mut pressured = mac_raw.clone();
        pressured.sampled_at_ms = 3000;
        pressured.cpu_total_ticks = 300;
        pressured.cpu_idle_ticks = 220;
        pressured.memory_pressure_some = 100.0;
        pressured.memory_pressure_full = 100.0;
        let critical = tracker.observe(pressured, 0, 0, false);
        assert_eq!(critical.memory_pressure, MemoryPressure::Critical);
        assert_eq!(critical.reason, ResourceReason::MemoryStall);
        assert!(!critical.can_start_agents);
        assert_eq!(critical.placement_score(), None);

        // Recovery requires 3 healthy samples.
        for i in 0..3 {
            let mut healthy = mac_raw.clone();
            healthy.sampled_at_ms = 4000 + i * 1000;
            healthy.cpu_total_ticks = 400 + i * 100;
            healthy.cpu_idle_ticks = 300 + i * 80;
            let observed = tracker.observe(healthy, 0, 0, false);
            assert_eq!(observed.can_start_agents, i == 2);
        }
    }
}
