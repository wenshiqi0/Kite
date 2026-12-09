//! Lightweight one-shot host telemetry probe and timing benchmark.
#[cfg(target_os = "linux")]
use std::time::Instant;

fn main() {
    #[cfg(target_os = "linux")]
    {
        let start = Instant::now();
        let sample = kite_telemetry::sample_linux_host().expect("linux telemetry sample");
        let elapsed_us = start.elapsed().as_micros();
        let out = serde_json::json!({
            "elapsed_us": elapsed_us,
            "sampled_at_ms": sample.sampled_at_ms,
            "cpu_cores": sample.cpu_cores,
            "cpu_threads": sample.cpu_threads,
            "cpu_freq_mhz": sample.cpu_freq_mhz,
            "load_average": sample.load_average,
            "memory_total_bytes": sample.memory_total_bytes,
            "memory_available_bytes": sample.memory_available_bytes,
            "agent_current_bytes": sample.agent_current_bytes,
            "agent_reclaimable_bytes": sample.agent_reclaimable_bytes,
            "agent_effective_limit_bytes": sample.agent_effective_limit_bytes,
            "agent_process_count": sample.agent_process_count,
            "enforced": sample.enforced,
            "power_profile": sample.power_profile,
            "gpu": sample.gpu,
            "thermal": sample.thermal,
            "top_processes": sample.processes.len(),
        });
        println!("{}", serde_json::to_string_pretty(&out).unwrap());
    }
    #[cfg(not(target_os = "linux"))]
    {
        eprintln!("snapshot probe currently supports Linux");
    }
}
