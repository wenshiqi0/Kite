//! Lightweight host operating-condition telemetry (profile, CPU, GPU, thermal, memory)
//! and bounded fixed-cadence ring-buffer recorder for Kite.
pub mod history;
#[cfg(target_os = "linux")]
pub mod linux;
#[cfg(target_os = "macos")]
pub mod macos;
pub mod types;

pub use history::{
    DEFAULT_FLUSH_INTERVAL_MS, DEFAULT_HISTORY_CAPACITY, DEFAULT_RECORD_INTERVAL_MS,
    DEFAULT_SPIKE_INTERVAL_MS, RecorderConfig, TelemetryRecorder,
};
pub use types::{
    GpuTelemetry, MAX_THERMAL_SENSORS, MAX_TOP_PROCESSES, PowerProfile, RawHostSample,
    RawProcessSample, TelemetryPoint, ThermalSensor, ThermalTelemetry,
};

#[cfg(target_os = "linux")]
pub fn sample_linux_host() -> std::io::Result<RawHostSample> {
    linux::sample_host(&linux::LinuxPaths::system())
}

#[cfg(target_os = "macos")]
pub fn sample_macos_host() -> std::io::Result<RawHostSample> {
    macos::sample_host()
}
