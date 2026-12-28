//! Lightweight one-shot host telemetry probe and timing benchmark.
#[cfg(any(target_os = "linux", target_os = "macos"))]
use std::time::Instant;

fn main() {
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    {
        #[cfg(target_os = "macos")]
        {
            // Prime stateful IOReport/CPU delta sampler briefly so one-shot output shows live frequency/power too.
            let _ = kite_telemetry::sample_macos_host();
            std::thread::sleep(std::time::Duration::from_millis(200));
        }
        let start = Instant::now();
        #[cfg(target_os = "linux")]
        let sample = kite_telemetry::sample_linux_host().expect("linux telemetry sample");
        #[cfg(target_os = "macos")]
        let sample = kite_telemetry::sample_macos_host().expect("macos telemetry sample");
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
            "swap_total_bytes": sample.swap_total_bytes,
            "swap_used_bytes": sample.swap_used_bytes,
            "memory_pressure_some": sample.memory_pressure_some,
            "memory_pressure_full": sample.memory_pressure_full,
            "agent_current_bytes": sample.agent_current_bytes,
            "agent_reclaimable_bytes": sample.agent_reclaimable_bytes,
            "agent_effective_limit_bytes": sample.agent_effective_limit_bytes,
            "agent_process_count": sample.agent_process_count,
            "budget_supported": sample.budget_supported,
            "enforced": sample.enforced,
            "power_profile": sample.power_profile,
            "gpu": sample.gpu,
            "thermal": sample.thermal,
            "top_processes": sample.processes,
        });
        println!("{}", serde_json::to_string_pretty(&out).unwrap());
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        eprintln!("snapshot probe currently supports Linux and macOS");
    }
}
