//! Shared host operating-condition (profile, CPU, GPU, thermal, memory) data types.
use serde::{Deserialize, Serialize};

/// Maximum number of individual thermal sensors returned in a single snapshot.
pub const MAX_THERMAL_SENSORS: usize = 16;

/// Maximum number of top processes returned in a single snapshot.
pub const MAX_TOP_PROCESSES: usize = 8;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PowerProfile {
    #[serde(default)]
    pub driver: Option<String>,
    #[serde(default)]
    pub governor: Option<String>,
    #[serde(default)]
    pub epp: Option<String>,
    #[serde(default)]
    pub platform_profile: Option<String>,
    #[serde(default)]
    pub boost: Option<bool>,
}

impl PowerProfile {
    pub fn is_empty(&self) -> bool {
        self.driver.is_none()
            && self.governor.is_none()
            && self.epp.is_none()
            && self.platform_profile.is_none()
            && self.boost.is_none()
    }

    /// Compact single-line summary for history points and status displays.
    pub fn compact_label(&self) -> Option<String> {
        let mut parts = Vec::with_capacity(3);
        if let Some(profile) = self.platform_profile.as_deref() {
            parts.push(profile);
        }
        if let Some(epp) = self.epp.as_deref() {
            if !parts.contains(&epp) {
                parts.push(epp);
            }
        } else if let Some(gov) = self.governor.as_deref()
            && !parts.contains(&gov)
        {
            parts.push(gov);
        }
        if parts.is_empty() {
            self.driver.clone()
        } else {
            Some(parts.join("/"))
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct GpuTelemetry {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub driver: String,
    #[serde(default)]
    pub utilization_percent: Option<f64>,
    #[serde(default)]
    pub temperature_c: Option<f64>,
    #[serde(default)]
    pub power_watts: Option<f64>,
    #[serde(default)]
    pub vram_used_bytes: Option<u64>,
    #[serde(default)]
    pub vram_total_bytes: Option<u64>,
    #[serde(default)]
    pub clock_mhz: Option<u32>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ThermalSensor {
    #[serde(default)]
    pub source: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub temp_c: f64,
    #[serde(default)]
    pub high_c: Option<f64>,
    #[serde(default)]
    pub crit_c: Option<f64>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ThermalTelemetry {
    #[serde(default)]
    pub cpu_temp_c: Option<f64>,
    #[serde(default)]
    pub gpu_temp_c: Option<f64>,
    #[serde(default)]
    pub storage_temp_c: Option<f64>,
    #[serde(default)]
    pub wifi_temp_c: Option<f64>,
    #[serde(default)]
    pub package_power_watts: Option<f64>,
    #[serde(default)]
    pub sensors: Vec<ThermalSensor>,
}

/// Compact fixed-cadence operating-condition sample kept in a bounded ring buffer.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct TelemetryPoint {
    pub sampled_at_ms: u64,
    #[serde(default)]
    pub profile_label: Option<String>,
    #[serde(default)]
    pub cpu_percent: Option<f64>,
    #[serde(default)]
    pub cpu_freq_mhz: Option<u32>,
    #[serde(default)]
    pub load_one: f64,
    #[serde(default)]
    pub memory_used_bytes: u64,
    #[serde(default)]
    pub memory_total_bytes: u64,
    #[serde(default)]
    pub agent_memory_used_bytes: u64,
    #[serde(default)]
    pub gpu_percent: Option<f64>,
    #[serde(default)]
    pub gpu_temp_c: Option<f64>,
    #[serde(default)]
    pub cpu_temp_c: Option<f64>,
    #[serde(default)]
    pub storage_temp_c: Option<f64>,
    #[serde(default)]
    pub package_power_watts: Option<f64>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RawProcessSample {
    pub pid: u32,
    pub name: String,
    pub started: String,
    pub cpu_ticks: u64,
    pub memory_bytes: u64,
    pub managed: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RawHostSample {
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
    pub processes: Vec<RawProcessSample>,
    #[serde(default)]
    pub power_profile: Option<PowerProfile>,
    #[serde(default)]
    pub cpu_freq_mhz: Option<u32>,
    #[serde(default)]
    pub gpu: Option<GpuTelemetry>,
    #[serde(default)]
    pub thermal: ThermalTelemetry,
}

impl Default for RawHostSample {
    fn default() -> Self {
        Self {
            sampled_at_ms: 0,
            cpu_total_ticks: 0,
            cpu_idle_ticks: 0,
            cpu_cores: 0,
            cpu_threads: 0,
            load_average: [0.0; 3],
            memory_total_bytes: 0,
            memory_available_bytes: 0,
            swap_total_bytes: 0,
            swap_used_bytes: 0,
            memory_pressure_some: 0.0,
            memory_pressure_full: 0.0,
            agent_current_bytes: 0,
            agent_reclaimable_bytes: 0,
            agent_reserved_bytes: 0,
            agent_effective_limit_bytes: 0,
            agent_cpu_usage_usec: 0,
            agent_process_count: 0,
            agent_oom_kills: 0,
            budget_supported: true,
            enforced: false,
            uncontained_owners: 0,
            processes: Vec::new(),
            power_profile: None,
            cpu_freq_mhz: None,
            gpu: None,
            thermal: ThermalTelemetry::default(),
        }
    }
}
