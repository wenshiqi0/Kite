//! Pure-Rust zero-subprocess Linux host telemetry collector.
//!
//! Reads kernel virtual filesystems (`/proc`, `/sys/class/hwmon`, `/sys/class/drm`,
//! `/sys/devices/system/cpu`, `/sys/firmware/acpi`, `/sys/fs/cgroup`) directly in-process
//! without spawning any child processes.
use crate::types::{
    GpuTelemetry, MAX_THERMAL_SENSORS, MAX_TOP_PROCESSES, PowerProfile, RawHostSample,
    RawProcessSample, ThermalSensor, ThermalTelemetry,
};
use serde::Deserialize;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

const SLICE: &str = "kite-agents.slice";

/// Injectable filesystem roots for deterministic unit testing.
#[derive(Clone, Debug)]
pub struct LinuxPaths {
    pub proc_root: PathBuf,
    pub sys_root: PathBuf,
    pub cgroup_root: PathBuf,
    pub kite_state_dir: PathBuf,
    pub kite_data_dir: PathBuf,
    pub uid: u32,
}

impl LinuxPaths {
    pub fn system() -> Self {
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/root"));
        let uid = current_uid();
        Self {
            proc_root: PathBuf::from("/proc"),
            sys_root: PathBuf::from("/sys"),
            cgroup_root: PathBuf::from("/sys/fs/cgroup"),
            kite_state_dir: home.join(".local/state/kite"),
            kite_data_dir: home.join(".local/share/kite"),
            uid,
        }
    }
}

#[cfg(unix)]
fn current_uid() -> u32 {
    use std::os::unix::fs::MetadataExt;
    fs::metadata("/proc/self").map(|m| m.uid()).unwrap_or(0)
}

#[cfg(not(unix))]
fn current_uid() -> u32 {
    0
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}

fn read_trimmed(path: &Path) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    let trimmed = text.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

fn read_u64(path: &Path) -> Option<u64> {
    read_trimmed(path)?.parse::<u64>().ok()
}

fn read_i64(path: &Path) -> Option<i64> {
    read_trimmed(path)?.parse::<i64>().ok()
}

fn round1(value: f64) -> f64 {
    (value * 10.0).round() / 10.0
}

fn parse_key_values(path: &Path) -> HashMap<String, u64> {
    let mut map = HashMap::new();
    let Ok(text) = fs::read_to_string(path) else {
        return map;
    };
    for line in text.lines() {
        let mut parts = line.split_whitespace();
        if let (Some(k), Some(v)) = (parts.next(), parts.next())
            && let Ok(n) = v.parse::<u64>()
        {
            map.insert(k.to_owned(), n);
        }
    }
    map
}

/// Keep resident mappings, tmpfs and pending writes charged to the budget.
/// Matches `@kite/platform`'s `reclaimableMemory` formula verbatim.
pub fn reclaimable_memory(current: u64, stats: &HashMap<String, u64>) -> u64 {
    let file = stats
        .get("file")
        .copied()
        .unwrap_or(0)
        .saturating_sub(stats.get("shmem").copied().unwrap_or(0))
        .saturating_sub(stats.get("file_mapped").copied().unwrap_or(0))
        .saturating_sub(stats.get("file_dirty").copied().unwrap_or(0))
        .saturating_sub(stats.get("file_writeback").copied().unwrap_or(0));
    let slab = stats.get("slab_reclaimable").copied().unwrap_or(0);
    current.min(file.saturating_add(slab))
}

pub fn read_power_profile(paths: &LinuxPaths) -> Option<PowerProfile> {
    let cpufreq = paths.sys_root.join("devices/system/cpu/cpu0/cpufreq");
    let driver = read_trimmed(&cpufreq.join("scaling_driver"));
    let governor = read_trimmed(&cpufreq.join("scaling_governor"));
    let epp = read_trimmed(&cpufreq.join("energy_performance_preference"));
    let platform_profile = read_trimmed(&paths.sys_root.join("firmware/acpi/platform_profile"));
    let boost = read_u64(&paths.sys_root.join("devices/system/cpu/cpufreq/boost"))
        .or_else(|| read_u64(&cpufreq.join("boost")))
        .map(|v| v != 0);
    let profile = PowerProfile {
        driver,
        governor,
        epp,
        platform_profile,
        boost,
    };
    (!profile.is_empty()).then_some(profile)
}

pub fn read_cpu_freq_mhz(paths: &LinuxPaths) -> Option<u32> {
    let cpu_root = paths.sys_root.join("devices/system/cpu");
    let entries = fs::read_dir(&cpu_root).ok()?;
    let mut sum_khz: u64 = 0;
    let mut count: u64 = 0;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        let Some(rest) = name.strip_prefix("cpu") else {
            continue;
        };
        if rest.is_empty() || !rest.bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        if let Some(khz) = read_u64(&entry.path().join("cpufreq/scaling_cur_freq"))
            && khz > 0
        {
            sum_khz = sum_khz.saturating_add(khz);
            count += 1;
        }
    }
    (count > 0).then(|| ((sum_khz / count) / 1000).min(u32::MAX as u64) as u32)
}

fn sane_temp_c(millideg: i64) -> Option<f64> {
    let c = millideg as f64 / 1000.0;
    ((-40.0..=200.0).contains(&c) && c.is_finite()).then(|| round1(c))
}

fn sane_threshold_c(millideg: i64) -> Option<f64> {
    let c = millideg as f64 / 1000.0;
    ((0.0..=180.0).contains(&c) && c.is_finite()).then(|| round1(c))
}

fn read_hwmon_power_watts(hwmon_dir: &Path) -> Option<f64> {
    // Prefer smoothed average PPT over instantaneous spike when available.
    let microwatts = read_u64(&hwmon_dir.join("power1_average"))
        .or_else(|| read_u64(&hwmon_dir.join("power1_input")))?;
    let watts = microwatts as f64 / 1_000_000.0;
    ((0.0..=1000.0).contains(&watts) && watts.is_finite()).then(|| round1(watts))
}

pub fn read_thermal(paths: &LinuxPaths) -> ThermalTelemetry {
    read_thermal_with_gpu(paths, None)
}

fn read_thermal_with_gpu(paths: &LinuxPaths, gpu: Option<&GpuTelemetry>) -> ThermalTelemetry {
    let mut telemetry = ThermalTelemetry::default();
    let hwmon_root = paths.sys_root.join("class/hwmon");
    let mut cpu_priority: u8 = 0;
    let mut gpu_priority: u8 = 0;
    let mut power_priority: u8 = 0;

    if let Ok(entries) = fs::read_dir(&hwmon_root) {
        let mut dirs: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
        dirs.sort();
        for dir in dirs {
            let source = match read_trimmed(&dir.join("name")) {
                Some(name) => name,
                None => continue,
            };
            let source_lc = source.to_ascii_lowercase();

            // Check package/APU power on relevant sensors.
            // Reuse the already-sampled amdgpu power reading so GPU and package PPT stay
            // consistent within one snapshot and we avoid a duplicate SMU mailbox read.
            let pwr_prio = if source_lc == "amdgpu" {
                3
            } else if source_lc.contains("zenpower") || source_lc.contains("zenergy") {
                4
            } else if source_lc.contains("rapl") || source_lc.contains("power") {
                2
            } else {
                0
            };
            if pwr_prio > power_priority {
                let watts = if source_lc == "amdgpu" {
                    gpu.filter(|g| g.driver == "amdgpu")
                        .and_then(|g| g.power_watts)
                        .or_else(|| read_hwmon_power_watts(&dir))
                } else {
                    read_hwmon_power_watts(&dir)
                };
                if let Some(watts) = watts {
                    telemetry.package_power_watts = Some(watts);
                    power_priority = pwr_prio;
                }
            }

            let Ok(files) = fs::read_dir(&dir) else {
                continue;
            };
            let mut indices: Vec<u32> = Vec::new();
            for f in files.flatten() {
                let fname = f.file_name();
                let Some(s) = fname.to_str() else { continue };
                if let Some(mid) = s
                    .strip_prefix("temp")
                    .and_then(|rest| rest.strip_suffix("_input"))
                    && let Ok(idx) = mid.parse::<u32>()
                {
                    indices.push(idx);
                }
            }
            indices.sort_unstable();
            for idx in indices {
                let Some(raw) = read_i64(&dir.join(format!("temp{idx}_input"))) else {
                    continue;
                };
                let Some(temp_c) = sane_temp_c(raw) else {
                    continue;
                };
                let label = read_trimmed(&dir.join(format!("temp{idx}_label")))
                    .unwrap_or_else(|| format!("temp{idx}"));
                let high_c =
                    read_i64(&dir.join(format!("temp{idx}_max"))).and_then(sane_threshold_c);
                let crit_c =
                    read_i64(&dir.join(format!("temp{idx}_crit"))).and_then(sane_threshold_c);
                let label_lc = label.to_ascii_lowercase();

                // Classify CPU temperature.
                let prio = if source_lc == "k10temp" || source_lc == "zenpower" {
                    if label_lc == "tdie" {
                        5
                    } else if label_lc == "tctl" {
                        4
                    } else {
                        3
                    }
                } else if source_lc == "coretemp" {
                    if label_lc.starts_with("package") {
                        5
                    } else if label_lc.starts_with("core") {
                        3
                    } else {
                        2
                    }
                } else if source_lc.contains("cpu") || source_lc == "fam15h_power" {
                    2
                } else {
                    0
                };
                if prio > cpu_priority {
                    cpu_priority = prio;
                    telemetry.cpu_temp_c = Some(temp_c);
                } else if prio == cpu_priority && prio > 0 && source_lc == "coretemp" && prio == 3 {
                    telemetry.cpu_temp_c =
                        Some(telemetry.cpu_temp_c.map_or(temp_c, |old| old.max(temp_c)));
                }

                // Classify GPU temperature.
                if matches!(
                    source_lc.as_str(),
                    "amdgpu" | "nouveau" | "radeon" | "xe" | "i915"
                ) {
                    let gprio = if label_lc == "edge" {
                        3
                    } else if label_lc == "junction" {
                        2
                    } else {
                        1
                    };
                    if gprio > gpu_priority {
                        gpu_priority = gprio;
                        telemetry.gpu_temp_c = Some(temp_c);
                    }
                }

                // Classify NVMe / drive storage temperature.
                if (source_lc == "nvme" || source_lc == "drivetemp")
                    && (label_lc == "composite" || label_lc == "temp1")
                {
                    telemetry.storage_temp_c = Some(
                        telemetry
                            .storage_temp_c
                            .map_or(temp_c, |old| old.max(temp_c)),
                    );
                }

                // Classify Wi-Fi module temperature.
                if source_lc.starts_with("iwlwifi")
                    || source_lc.starts_with("mt79")
                    || source_lc.starts_with("ath")
                {
                    telemetry.wifi_temp_c =
                        Some(telemetry.wifi_temp_c.map_or(temp_c, |old| old.max(temp_c)));
                }

                // Skip dummy constant ACPI 20.0°C if we want compact meaningful sensors,
                // still keeping genuine sensors bounded by MAX_THERMAL_SENSORS.
                if telemetry.sensors.len() < MAX_THERMAL_SENSORS {
                    telemetry.sensors.push(ThermalSensor {
                        source: source.clone(),
                        label,
                        temp_c,
                        high_c,
                        crit_c,
                    });
                }
            }
        }
    }

    // Fallback to thermal_zone only if hwmon had no CPU temperature.
    if telemetry.cpu_temp_c.is_none()
        && let Ok(entries) = fs::read_dir(paths.sys_root.join("class/thermal"))
    {
        let mut zones: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| {
                p.file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n.starts_with("thermal_zone"))
            })
            .collect();
        zones.sort();
        for zone in zones {
            let kind = read_trimmed(&zone.join("type")).unwrap_or_default();
            let kind_lc = kind.to_ascii_lowercase();
            let Some(temp_c) = read_i64(&zone.join("temp")).and_then(sane_temp_c) else {
                continue;
            };
            if kind_lc == "x86_pkg_temp" || kind_lc.contains("cpu") {
                telemetry.cpu_temp_c = Some(temp_c);
                if telemetry.sensors.len() < MAX_THERMAL_SENSORS {
                    telemetry.sensors.push(ThermalSensor {
                        source: "thermal_zone".into(),
                        label: kind,
                        temp_c,
                        high_c: None,
                        crit_c: None,
                    });
                }
                break;
            }
        }
    }

    telemetry
}

fn parse_uevent_field(path: &Path, key: &str) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    let prefix = format!("{key}=");
    for line in text.lines() {
        if let Some(val) = line.strip_prefix(&prefix) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_owned());
            }
        }
    }
    None
}

pub fn read_gpu(paths: &LinuxPaths) -> Option<GpuTelemetry> {
    let drm_root = paths.sys_root.join("class/drm");
    let entries = fs::read_dir(&drm_root).ok()?;
    let mut cards: Vec<(String, PathBuf)> = entries
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name().into_string().ok()?;
            let rest = name.strip_prefix("card")?;
            if rest.is_empty() || !rest.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            Some((name, entry.path()))
        })
        .collect();
    cards.sort_by(|a, b| a.0.cmp(&b.0));

    let mut best: Option<(u8, GpuTelemetry)> = None;
    for (card_name, card_path) in cards {
        let device = card_path.join("device");
        if !device.exists() {
            continue;
        }
        let uevent = device.join("uevent");
        let driver = fs::read_link(device.join("driver"))
            .ok()
            .and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
            .or_else(|| parse_uevent_field(&uevent, "DRIVER"))
            .unwrap_or_else(|| "drm".into());
        let pci_id = parse_uevent_field(&uevent, "PCI_ID");
        let name = read_trimmed(&device.join("product_name")).unwrap_or_else(|| match pci_id {
            Some(id) => format!("{driver} ({id})"),
            None => format!("{driver} ({card_name})"),
        });

        let utilization_percent = read_u64(&device.join("gpu_busy_percent"))
            .filter(|&v| v <= 100)
            .map(|v| v as f64);
        let vram_used_bytes = read_u64(&device.join("mem_info_vram_used"));
        let vram_total_bytes = read_u64(&device.join("mem_info_vram_total"));

        let mut temperature_c = None;
        let mut power_watts = None;
        let mut clock_mhz = None;

        if let Ok(hwmons) = fs::read_dir(device.join("hwmon")) {
            let mut dirs: Vec<PathBuf> = hwmons.flatten().map(|e| e.path()).collect();
            dirs.sort();
            for h in dirs {
                if temperature_c.is_none() {
                    temperature_c = read_i64(&h.join("temp1_input")).and_then(sane_temp_c);
                }
                if power_watts.is_none() {
                    power_watts = read_hwmon_power_watts(&h);
                }
                if clock_mhz.is_none()
                    && let Some(hz) = read_u64(&h.join("freq1_input"))
                    && hz > 0
                {
                    clock_mhz = Some((hz / 1_000_000).min(u32::MAX as u64) as u32);
                }
            }
        }

        // Intel i915 / xe clock fallback directly under cardN/ or device/drm/cardN/.
        if clock_mhz.is_none() {
            let candidates = [
                card_path.join("gt_act_freq_mhz"),
                card_path.join("gt_cur_freq_mhz"),
                device.join("drm").join(&card_name).join("gt_act_freq_mhz"),
                device.join("drm").join(&card_name).join("gt_cur_freq_mhz"),
            ];
            for path in candidates {
                if let Some(mhz) = read_u64(&path) {
                    clock_mhz = Some(mhz.min(u32::MAX as u64) as u32);
                    if mhz > 0 {
                        break;
                    }
                }
            }
        }

        let gpu = GpuTelemetry {
            name,
            driver,
            utilization_percent,
            temperature_c,
            power_watts,
            vram_used_bytes,
            vram_total_bytes,
            clock_mhz,
        };
        let richness = u8::from(gpu.utilization_percent.is_some()) * 4
            + u8::from(gpu.temperature_c.is_some()) * 2
            + u8::from(gpu.vram_total_bytes.is_some())
            + u8::from(gpu.clock_mhz.is_some());
        if best.as_ref().is_none_or(|(score, _)| richness > *score) {
            best = Some((richness, gpu));
        }
    }
    best.map(|(_, gpu)| gpu)
}

#[derive(Deserialize, Default)]
struct BudgetLedger {
    #[serde(default)]
    legacy: BTreeMap<String, BudgetReservation>,
    #[serde(default)]
    units: BTreeMap<String, BudgetUnit>,
}

#[derive(Deserialize)]
struct BudgetReservation {
    pid: u32,
    started: String,
    reserved: u64,
}

#[derive(Deserialize)]
struct BudgetUnit {
    pid: u32,
    started: String,
}

#[derive(Deserialize)]
struct SavedCatalog {
    #[serde(default)]
    sessions: Vec<SavedSession>,
}

#[derive(Deserialize)]
struct SavedSession {
    #[serde(default)]
    provider: String,
    #[serde(default)]
    pane_id: Option<String>,
}

#[derive(Deserialize)]
struct CodexRegistry {
    pane: String,
    pid: u32,
    start_ticks: String,
}

fn read_proc_self_manager_cgroup(paths: &LinuxPaths) -> Option<String> {
    if let Some(line) = read_trimmed(&paths.proc_root.join("self/cgroup")) {
        let cg = line
            .lines()
            .next()
            .unwrap_or("")
            .trim()
            .strip_prefix("0::")
            .unwrap_or(line.trim());
        if let Some(idx) = cg.find("/app.slice/") {
            return Some(cg[..idx].to_owned());
        }
        if let Some(idx) = cg.find("/kite.slice/") {
            return Some(cg[..idx].to_owned());
        }
        if cg.ends_with(".service") && cg.contains("/user@") {
            return Some(cg.to_owned());
        }
    }
    let fallback = format!("/user.slice/user-{0}.slice/user@{0}.service", paths.uid);
    let candidate = paths
        .cgroup_root
        .join(fallback.trim_start_matches('/'))
        .join("kite.slice")
        .join(SLICE);
    if candidate.exists() {
        return Some(fallback);
    }
    None
}

struct ProcEntry {
    pid: u32,
    started: String,
    name: String,
    ticks: u64,
    rss: u64,
    managed: bool,
}

fn read_proc_entry(proc_dir: &Path, pid: u32) -> Option<ProcEntry> {
    // Skip kthreadd itself immediately.
    if pid == 2 {
        return None;
    }
    let stat_text = fs::read_to_string(proc_dir.join("stat")).ok()?;
    let after_comm = stat_text.rsplit_once(") ")?.1;
    let fields: Vec<&str> = after_comm.split_whitespace().collect();
    if fields.len() <= 19 {
        return None;
    }
    // Skip kernel threads (children of kthreadd, ppid == 2): zero RSS, never in kite cgroups.
    if fields[1] == "2" {
        return None;
    }
    let utime = fields[11].parse::<u64>().ok()?;
    let stime = fields[12].parse::<u64>().ok()?;
    let started = fields[19].to_owned();

    let status_text = fs::read_to_string(proc_dir.join("status")).ok()?;
    let mut name = String::new();
    let mut rss: u64 = 0;
    for line in status_text.lines() {
        if let Some(rest) = line.strip_prefix("Name:") {
            name = rest.trim().chars().take(64).collect();
        } else if let Some(rest) = line.strip_prefix("VmRSS:")
            && let Some(kb) = rest
                .split_whitespace()
                .next()
                .and_then(|s| s.parse::<u64>().ok())
        {
            rss = kb.saturating_mul(1024);
        }
    }
    let cgroup = fs::read_to_string(proc_dir.join("cgroup")).unwrap_or_default();
    let managed = cgroup.contains(&format!("/{SLICE}/"));
    Some(ProcEntry {
        pid,
        started,
        name,
        ticks: utime.saturating_add(stime),
        rss,
        managed,
    })
}

fn parse_meminfo(path: &Path) -> (u64, u64, u64, u64) {
    let mut total = 0u64;
    let mut avail = 0u64;
    let mut swap_total = 0u64;
    let mut swap_free = 0u64;
    let Ok(text) = fs::read_to_string(path) else {
        return (0, 0, 0, 0);
    };
    for line in text.lines() {
        let Some((key, rest)) = line.split_once(':') else {
            continue;
        };
        let Some(kb) = rest
            .split_whitespace()
            .next()
            .and_then(|v| v.parse::<u64>().ok())
        else {
            continue;
        };
        let bytes = kb.saturating_mul(1024);
        match key {
            "MemTotal" => total = bytes,
            "MemAvailable" => avail = bytes,
            "SwapTotal" => swap_total = bytes,
            "SwapFree" => swap_free = bytes,
            _ => {}
        }
    }
    (
        total,
        avail,
        swap_total,
        swap_total.saturating_sub(swap_free),
    )
}

fn parse_cpu_stat(path: &Path) -> (u64, u64, u32) {
    let Ok(text) = fs::read_to_string(path) else {
        return (0, 0, 1);
    };
    let mut total_ticks = 0u64;
    let mut idle_ticks = 0u64;
    let mut logical_cpus = 0u32;
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix("cpu ") {
            let nums: Vec<u64> = rest
                .split_whitespace()
                .take(8)
                .filter_map(|s| s.parse::<u64>().ok())
                .collect();
            total_ticks = nums.iter().copied().sum();
            idle_ticks = nums.get(3).copied().unwrap_or(0) + nums.get(4).copied().unwrap_or(0);
        } else if let Some(rest) = line.strip_prefix("cpu") {
            let prefix = rest.split_whitespace().next().unwrap_or("");
            if !prefix.is_empty() && prefix.bytes().all(|b| b.is_ascii_digit()) {
                logical_cpus = logical_cpus.saturating_add(1);
            }
        }
    }
    (total_ticks, idle_ticks, logical_cpus.max(1))
}

fn parse_cpulist(text: &str) -> Option<Vec<u32>> {
    let mut ids = Vec::new();
    for part in text.trim().split(',') {
        let token = part.trim();
        if token.is_empty() {
            continue;
        }
        if let Some((start, end)) = token.split_once('-') {
            let s = start.trim().parse::<u32>().ok()?;
            let e = end.trim().parse::<u32>().ok()?;
            if e < s || e.saturating_sub(s) > 4096 {
                return None;
            }
            ids.extend(s..=e);
        } else {
            ids.push(token.parse::<u32>().ok()?);
        }
    }
    if ids.is_empty() {
        return None;
    }
    ids.sort_unstable();
    ids.dedup();
    Some(ids)
}

fn read_physical_cores_sysfs(sys_root: &Path) -> Option<u32> {
    let cpu_root = sys_root.join("devices/system/cpu");
    let entries = fs::read_dir(&cpu_root).ok()?;
    let mut sibling_groups: HashSet<Vec<u32>> = HashSet::new();
    let mut core_tuples: HashSet<(String, String, String, String)> = HashSet::new();

    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(s) = name.to_str() else { continue };
        let Some(rest) = s.strip_prefix("cpu") else {
            continue;
        };
        if rest.is_empty() || !rest.bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        let dir = entry.path();
        if read_trimmed(&dir.join("online")).as_deref() == Some("0") {
            continue;
        }
        let topo = dir.join("topology");
        if let Some(list) = read_trimmed(&topo.join("core_cpus_list"))
            .or_else(|| read_trimmed(&topo.join("thread_siblings_list")))
            .and_then(|value| parse_cpulist(&value))
        {
            sibling_groups.insert(list);
        }
        if let Some(core_id) = read_trimmed(&topo.join("core_id")) {
            let pkg =
                read_trimmed(&topo.join("physical_package_id")).unwrap_or_else(|| "0".to_owned());
            let die = read_trimmed(&topo.join("die_id")).unwrap_or_else(|| "0".to_owned());
            let cluster = read_trimmed(&topo.join("cluster_id")).unwrap_or_else(|| "0".to_owned());
            core_tuples.insert((pkg, die, cluster, core_id));
        }
    }

    if !sibling_groups.is_empty() {
        Some(sibling_groups.len() as u32)
    } else if !core_tuples.is_empty() {
        Some(core_tuples.len() as u32)
    } else {
        None
    }
}

fn read_physical_cores_cpuinfo(proc_root: &Path) -> Option<u32> {
    let text = fs::read_to_string(proc_root.join("cpuinfo")).ok()?;
    let mut core_pairs: HashSet<(String, String)> = HashSet::new();
    let mut socket_cores: HashMap<String, u32> = HashMap::new();

    let flush = |phys: &mut Option<String>,
                 core: &mut Option<String>,
                 cpu_cores: &mut Option<u32>,
                 core_pairs: &mut HashSet<(String, String)>,
                 socket_cores: &mut HashMap<String, u32>| {
        let pkg = phys.take().unwrap_or_else(|| "0".to_owned());
        if let Some(core_id) = core.take() {
            core_pairs.insert((pkg.clone(), core_id));
        }
        if let Some(count) = cpu_cores.take()
            && count > 0
        {
            socket_cores.entry(pkg).or_insert(count);
        }
    };

    let mut phys: Option<String> = None;
    let mut core: Option<String> = None;
    let mut cpu_cores: Option<u32> = None;

    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            flush(
                &mut phys,
                &mut core,
                &mut cpu_cores,
                &mut core_pairs,
                &mut socket_cores,
            );
            continue;
        }
        let Some((key, val)) = trimmed.split_once(':') else {
            continue;
        };
        let key = key.trim();
        let val = val.trim();
        match key {
            "physical id" if !val.is_empty() => phys = Some(val.to_owned()),
            "core id" if !val.is_empty() => core = Some(val.to_owned()),
            "cpu cores" => {
                if let Ok(n) = val.parse::<u32>() {
                    cpu_cores = Some(n);
                }
            }
            _ => {}
        }
    }
    flush(
        &mut phys,
        &mut core,
        &mut cpu_cores,
        &mut core_pairs,
        &mut socket_cores,
    );

    if !core_pairs.is_empty() {
        Some(core_pairs.len() as u32)
    } else if !socket_cores.is_empty() {
        let sum: u32 = socket_cores.values().copied().sum();
        (sum > 0).then_some(sum)
    } else {
        None
    }
}

fn read_physical_cpu_cores(paths: &LinuxPaths, logical_cpus: u32) -> u32 {
    let max_threads = logical_cpus.max(1);
    read_physical_cores_sysfs(&paths.sys_root)
        .or_else(|| read_physical_cores_cpuinfo(&paths.proc_root))
        .unwrap_or(max_threads)
        .clamp(1, max_threads)
}

fn parse_loadavg(path: &Path) -> [f64; 3] {
    let Ok(text) = fs::read_to_string(path) else {
        return [0.0, 0.0, 0.0];
    };
    let mut parts = text.split_whitespace();
    let a = parts
        .next()
        .and_then(|s| s.parse::<f64>().ok())
        .unwrap_or(0.0);
    let b = parts
        .next()
        .and_then(|s| s.parse::<f64>().ok())
        .unwrap_or(0.0);
    let c = parts
        .next()
        .and_then(|s| s.parse::<f64>().ok())
        .unwrap_or(0.0);
    [a, b, c]
}

fn parse_memory_pressure(path: &Path) -> (f64, f64) {
    let Ok(text) = fs::read_to_string(path) else {
        return (0.0, 0.0);
    };
    let mut some = 0.0;
    let mut full = 0.0;
    for line in text.lines() {
        let mut parts = line.split_whitespace();
        let Some(kind) = parts.next() else { continue };
        for kv in parts {
            if let Some(val) = kv.strip_prefix("avg10=")
                && let Ok(n) = val.parse::<f64>()
            {
                if kind == "some" {
                    some = n;
                } else if kind == "full" {
                    full = n;
                }
            }
        }
    }
    (some, full)
}

/// Sample complete Linux host resources + telemetry in-process with zero child processes.
pub fn sample_host(paths: &LinuxPaths) -> std::io::Result<RawHostSample> {
    let (memory_total_bytes, memory_available_bytes, swap_total_bytes, swap_used_bytes) =
        parse_meminfo(&paths.proc_root.join("meminfo"));
    if memory_total_bytes == 0 {
        return Err(std::io::Error::new(
            std::io::ErrorKind::NotFound,
            "host /proc/meminfo unavailable",
        ));
    }
    let (cpu_total_ticks, cpu_idle_ticks, cpu_threads) =
        parse_cpu_stat(&paths.proc_root.join("stat"));
    let cpu_cores = read_physical_cpu_cores(paths, cpu_threads);
    let load_average = parse_loadavg(&paths.proc_root.join("loadavg"));
    let (memory_pressure_some, memory_pressure_full) =
        parse_memory_pressure(&paths.proc_root.join("pressure/memory"));

    let mut proc_table: HashMap<u32, ProcEntry> = HashMap::new();
    if let Ok(entries) = fs::read_dir(&paths.proc_root) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(s) = name.to_str() else { continue };
            if !s.bytes().all(|b| b.is_ascii_digit()) {
                continue;
            }
            let Ok(pid) = s.parse::<u32>() else { continue };
            if let Some(info) = read_proc_entry(&entry.path(), pid) {
                proc_table.insert(pid, info);
            }
        }
    }

    let ledger: BudgetLedger = fs::read(paths.kite_state_dir.join("resources/budget.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default();

    let agent_reserved_bytes: u64 = ledger
        .legacy
        .values()
        .filter(|r| {
            proc_table
                .get(&r.pid)
                .is_some_and(|p| p.started == r.started)
        })
        .map(|r| r.reserved)
        .sum();

    let mut uncontained: HashSet<u32> = HashSet::new();
    for owner in ledger.units.values() {
        if let Some(p) = proc_table.get(&owner.pid)
            && p.started == owner.started
            && !p.managed
        {
            uncontained.insert(p.pid);
        }
    }

    // Check active codex registries referenced by the session catalog.
    let catalog_panes: HashSet<String> = fs::read(paths.kite_data_dir.join("sessions.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<SavedCatalog>(&bytes).ok())
        .map(|cat| {
            cat.sessions
                .into_iter()
                .filter(|s| s.provider == "codex")
                .filter_map(|s| s.pane_id)
                .collect()
        })
        .unwrap_or_default();
    if !catalog_panes.is_empty()
        && let Ok(entries) = fs::read_dir(paths.kite_state_dir.join("codex"))
    {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            if let Ok(bytes) = fs::read(&path)
                && let Ok(reg) = serde_json::from_slice::<CodexRegistry>(&bytes)
                && catalog_panes.contains(&reg.pane)
                && let Some(p) = proc_table.get(&reg.pid)
                && p.started == reg.start_ticks
                && !p.managed
            {
                uncontained.insert(p.pid);
            }
        }
    }

    let budget_dir = read_proc_self_manager_cgroup(paths).map(|mgr| {
        paths
            .cgroup_root
            .join(mgr.trim_start_matches('/'))
            .join("kite.slice")
            .join(SLICE)
    });
    let (
        agent_current_bytes,
        agent_reclaimable_bytes,
        agent_effective_limit_bytes,
        agent_cpu_usage_usec,
        agent_oom_kills,
        enforced,
    ) = if let Some(ref dir) = budget_dir
        && dir.exists()
    {
        let current = read_u64(&dir.join("memory.current")).unwrap_or(0);
        let max_limit = read_u64(&dir.join("memory.max")).unwrap_or(0);
        let mem_stat = parse_key_values(&dir.join("memory.stat"));
        let mem_events = parse_key_values(&dir.join("memory.events"));
        let cpu_stat = parse_key_values(&dir.join("cpu.stat"));
        (
            current,
            reclaimable_memory(current, &mem_stat),
            max_limit,
            cpu_stat.get("usage_usec").copied().unwrap_or(0),
            mem_events.get("oom_kill").copied().unwrap_or(0),
            max_limit > 0,
        )
    } else {
        (0, 0, 0, 0, 0, false)
    };

    let agent_process_count = proc_table.values().filter(|p| p.managed).count() as u32;
    let mut ranked: Vec<&ProcEntry> = proc_table.values().collect();
    ranked.sort_unstable_by(|a, b| b.rss.cmp(&a.rss).then_with(|| a.pid.cmp(&b.pid)));
    let processes: Vec<RawProcessSample> = ranked
        .into_iter()
        .take(MAX_TOP_PROCESSES)
        .map(|p| RawProcessSample {
            pid: p.pid,
            name: p.name.clone(),
            started: p.started.clone(),
            cpu_ticks: p.ticks,
            memory_bytes: p.rss,
            managed: p.managed,
        })
        .collect();

    let power_profile = read_power_profile(paths);
    let cpu_freq_mhz = read_cpu_freq_mhz(paths);
    let gpu = read_gpu(paths);
    let mut thermal = read_thermal_with_gpu(paths, gpu.as_ref());
    if thermal.gpu_temp_c.is_none()
        && let Some(ref g) = gpu
    {
        thermal.gpu_temp_c = g.temperature_c;
    }
    if thermal.package_power_watts.is_none()
        && let Some(ref g) = gpu
    {
        thermal.package_power_watts = g.power_watts;
    }

    Ok(RawHostSample {
        sampled_at_ms: now_ms(),
        cpu_total_ticks,
        cpu_idle_ticks,
        cpu_cores,
        cpu_threads,
        load_average,
        memory_total_bytes,
        memory_available_bytes,
        swap_total_bytes,
        swap_used_bytes,
        memory_pressure_some,
        memory_pressure_full,
        agent_current_bytes,
        agent_reclaimable_bytes,
        agent_reserved_bytes,
        agent_effective_limit_bytes,
        agent_cpu_usage_usec,
        agent_process_count,
        agent_oom_kills,
        budget_supported: true,
        enforced,
        uncontained_owners: uncontained.len() as u32,
        processes,
        power_profile,
        cpu_freq_mhz,
        gpu,
        thermal,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write_file(path: &Path, content: &str) {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(path, content).unwrap();
    }

    #[test]
    fn collects_full_linux_telemetry_and_memory_from_synthetic_sysfs() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let paths = LinuxPaths {
            proc_root: root.join("proc"),
            sys_root: root.join("sys"),
            cgroup_root: root.join("cgroup"),
            kite_state_dir: root.join("state"),
            kite_data_dir: root.join("share"),
            uid: 1000,
        };

        // /proc fixtures
        write_file(
            &paths.proc_root.join("meminfo"),
            "MemTotal:       20971520 kB\nMemAvailable:   12582912 kB\nSwapTotal:       4194304 kB\nSwapFree:        3145728 kB\n",
        );
        write_file(
            &paths.proc_root.join("stat"),
            "cpu  100 10 50 400 20 5 5 0 0 0\ncpu0 25 2 12 100 5 1 1 0 0 0\ncpu1 25 2 12 100 5 1 1 0 0 0\ncpu2 25 3 13 100 5 1 1 0 0 0\ncpu3 25 3 13 100 5 2 2 0 0 0\n",
        );
        write_file(
            &paths.proc_root.join("loadavg"),
            "1.25 0.90 0.75 1/200 999\n",
        );
        write_file(
            &paths.proc_root.join("pressure/memory"),
            "some avg10=0.50 avg60=0.10 avg300=0.00 total=100\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n",
        );
        write_file(
            &paths.proc_root.join("self/cgroup"),
            "0::/user.slice/user-1000.slice/user@1000.service/app.slice/kite-node.service\n",
        );
        // Two processes: one managed agent, one external
        write_file(
            &paths.proc_root.join("101/stat"),
            "101 (codex) S 1 101 101 0 -1 0 0 0 0 0 30 10 0 0 20 0 1 0 7777 0 0\n",
        );
        write_file(
            &paths.proc_root.join("101/status"),
            "Name:\tcodex\nVmRSS:\t524288 kB\n",
        );
        write_file(
            &paths.proc_root.join("101/cgroup"),
            "0::/user.slice/user-1000.slice/user@1000.service/kite.slice/kite-agents.slice/kite-agent-101-7777.scope\n",
        );
        write_file(
            &paths.proc_root.join("202/stat"),
            "202 (chrome) S 1 202 202 0 -1 0 0 0 0 0 80 20 0 0 20 0 1 0 8888 0 0\n",
        );
        write_file(
            &paths.proc_root.join("202/status"),
            "Name:\tchrome\nVmRSS:\t1048576 kB\n",
        );
        write_file(
            &paths.proc_root.join("202/cgroup"),
            "0::/user.slice/user-1000.slice/user@1000.service/app.slice/chrome.scope\n",
        );

        // cgroup budget fixtures
        let budget = paths
            .cgroup_root
            .join("user.slice/user-1000.slice/user@1000.service/kite.slice/kite-agents.slice");
        write_file(&budget.join("memory.current"), "2147483648\n");
        write_file(&budget.join("memory.max"), "10737418240\n");
        write_file(
            &budget.join("memory.stat"),
            "file 1073741824\nshmem 0\nfile_mapped 0\nfile_dirty 0\nfile_writeback 0\nslab_reclaimable 0\n",
        );
        write_file(&budget.join("memory.events"), "oom_kill 0\n");
        write_file(&budget.join("cpu.stat"), "usage_usec 4500000\n");

        // Power profile & cpu freq fixtures
        let cpufreq0 = paths.sys_root.join("devices/system/cpu/cpu0/cpufreq");
        write_file(&cpufreq0.join("scaling_driver"), "amd-pstate-epp\n");
        write_file(&cpufreq0.join("scaling_governor"), "powersave\n");
        write_file(
            &cpufreq0.join("energy_performance_preference"),
            "balance_performance\n",
        );
        write_file(&cpufreq0.join("scaling_cur_freq"), "2800000\n");
        write_file(
            &paths
                .sys_root
                .join("devices/system/cpu/cpu1/cpufreq/scaling_cur_freq"),
            "3200000\n",
        );
        write_file(
            &paths.sys_root.join("devices/system/cpu/cpufreq/boost"),
            "1\n",
        );
        write_file(
            &paths.sys_root.join("firmware/acpi/platform_profile"),
            "balanced\n",
        );

        // Thermal hwmon fixtures (including NVMe 65261.8C sentinel filter check)
        let hw0 = paths.sys_root.join("class/hwmon/hwmon0");
        write_file(&hw0.join("name"), "k10temp\n");
        write_file(&hw0.join("temp1_label"), "Tctl\n");
        write_file(&hw0.join("temp1_input"), "58375\n");
        let hw1 = paths.sys_root.join("class/hwmon/hwmon1");
        write_file(&hw1.join("name"), "nvme\n");
        write_file(&hw1.join("temp1_label"), "Composite\n");
        write_file(&hw1.join("temp1_input"), "39850\n");
        write_file(&hw1.join("temp1_max"), "80850\n");
        write_file(&hw1.join("temp1_crit"), "81850\n");
        write_file(&hw1.join("temp2_label"), "Sensor 1\n");
        write_file(&hw1.join("temp2_input"), "40850\n");
        write_file(&hw1.join("temp2_max"), "65261850\n"); // sentinel must be filtered
        let hw2 = paths.sys_root.join("class/hwmon/hwmon2");
        write_file(&hw2.join("name"), "amdgpu\n");
        write_file(&hw2.join("temp1_label"), "edge\n");
        write_file(&hw2.join("temp1_input"), "45000\n");
        write_file(&hw2.join("power1_average"), "14500000\n");

        // DRM GPU fixture
        let card0 = paths.sys_root.join("class/drm/card0/device");
        write_file(&card0.join("uevent"), "DRIVER=amdgpu\nPCI_ID=1002:1900\n");
        write_file(&card0.join("gpu_busy_percent"), "12\n");
        write_file(&card0.join("mem_info_vram_used"), "268435456\n");
        write_file(&card0.join("mem_info_vram_total"), "2147483648\n");
        let drm_hw = card0.join("hwmon/hwmon2");
        write_file(&drm_hw.join("temp1_input"), "45000\n");
        write_file(&drm_hw.join("power1_average"), "14500000\n");
        write_file(&drm_hw.join("freq1_input"), "800000000\n");

        let sample = sample_host(&paths).unwrap();
        assert_eq!(sample.cpu_cores, 4);
        assert_eq!(sample.cpu_threads, 4);
        assert_eq!(sample.cpu_total_ticks, 590);
        assert_eq!(sample.cpu_idle_ticks, 420);
        assert_eq!(sample.cpu_freq_mhz, Some(3000));
        assert_eq!(sample.memory_total_bytes, 20 * 1024 * 1024 * 1024);
        assert_eq!(sample.memory_available_bytes, 12 * 1024 * 1024 * 1024);
        assert_eq!(sample.swap_used_bytes, 1024 * 1024 * 1024);
        assert_eq!(sample.agent_current_bytes, 2 * 1024 * 1024 * 1024);
        assert_eq!(sample.agent_reclaimable_bytes, 1024 * 1024 * 1024);
        assert_eq!(sample.agent_process_count, 1);
        assert!(sample.enforced);
        assert_eq!(sample.processes.len(), 2);
        assert_eq!(sample.processes[0].name, "chrome");
        assert!(!sample.processes[0].managed);
        assert_eq!(sample.processes[1].name, "codex");
        assert!(sample.processes[1].managed);

        let profile = sample.power_profile.unwrap();
        assert_eq!(profile.driver.as_deref(), Some("amd-pstate-epp"));
        assert_eq!(profile.epp.as_deref(), Some("balance_performance"));
        assert_eq!(profile.platform_profile.as_deref(), Some("balanced"));
        assert_eq!(profile.boost, Some(true));
        assert_eq!(
            profile.compact_label().as_deref(),
            Some("balanced/balance_performance")
        );

        assert_eq!(sample.thermal.cpu_temp_c, Some(58.4));
        assert_eq!(sample.thermal.gpu_temp_c, Some(45.0));
        assert_eq!(sample.thermal.storage_temp_c, Some(39.9));
        assert_eq!(sample.thermal.package_power_watts, Some(14.5));
        let nvme_s1 = sample
            .thermal
            .sensors
            .iter()
            .find(|s| s.label == "Sensor 1")
            .unwrap();
        assert_eq!(nvme_s1.high_c, None);

        let gpu = sample.gpu.unwrap();
        assert_eq!(gpu.driver, "amdgpu");
        assert_eq!(gpu.utilization_percent, Some(12.0));
        assert_eq!(gpu.temperature_c, Some(45.0));
        assert_eq!(gpu.power_watts, Some(14.5));
        assert_eq!(gpu.clock_mhz, Some(800));
        assert_eq!(gpu.vram_used_bytes, Some(268_435_456));
        assert_eq!(gpu.vram_total_bytes, Some(2_147_483_648));
    }

    #[test]
    fn samples_real_linux_host_fast_and_non_empty() {
        if !Path::new("/proc/meminfo").exists() {
            return;
        }
        let started = std::time::Instant::now();
        let sample = sample_host(&LinuxPaths::system()).unwrap();
        let elapsed = started.elapsed();
        assert!(sample.memory_total_bytes > 0);
        assert!(sample.cpu_cores >= 1);
        assert!(sample.cpu_threads >= sample.cpu_cores);
        assert!(sample.sampled_at_ms > 0);
        // Zero-subprocess sampling should be fast (< 250ms even on heavily loaded machines).
        assert!(
            elapsed < std::time::Duration::from_millis(250),
            "sample took {elapsed:?}"
        );
    }

    #[test]
    fn distinguishes_physical_cores_from_logical_threads_via_sysfs_and_cpuinfo() {
        // 1. SMT via sysfs core_cpus_list (e.g. 8 cores / 16 threads like Ryzen 7 255)
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let paths = LinuxPaths {
            proc_root: root.join("proc"),
            sys_root: root.join("sys"),
            cgroup_root: root.join("cgroup"),
            kite_state_dir: root.join("state"),
            kite_data_dir: root.join("share"),
            uid: 1000,
        };
        write_file(
            &paths.proc_root.join("meminfo"),
            "MemTotal: 16777216 kB\nMemAvailable: 8388608 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n",
        );
        let mut stat = String::from("cpu  1600 0 0 1600 0 0 0 0 0 0\n");
        for cpu in 0..16u32 {
            stat.push_str(&format!("cpu{cpu} 100 0 0 100 0 0 0 0 0 0\n"));
            let core = cpu % 8;
            let sibling_list = format!("{core},{}", core + 8);
            let topo = paths
                .sys_root
                .join(format!("devices/system/cpu/cpu{cpu}/topology"));
            write_file(&topo.join("core_cpus_list"), &format!("{sibling_list}\n"));
            write_file(&topo.join("physical_package_id"), "0\n");
            write_file(&topo.join("core_id"), &format!("{core}\n"));
        }
        write_file(&paths.proc_root.join("stat"), &stat);
        let sample = sample_host(&paths).unwrap();
        assert_eq!(sample.cpu_cores, 8);
        assert_eq!(sample.cpu_threads, 16);

        // 2. Hybrid P+E topology with offline CPU skipped (2 P-cores x 2 threads + 2 E-cores x 1 thread = 4 cores / 6 threads)
        let hybrid_dir = tempfile::tempdir().unwrap();
        let hybrid = LinuxPaths {
            proc_root: hybrid_dir.path().join("proc"),
            sys_root: hybrid_dir.path().join("sys"),
            cgroup_root: hybrid_dir.path().join("cgroup"),
            kite_state_dir: hybrid_dir.path().join("state"),
            kite_data_dir: hybrid_dir.path().join("share"),
            uid: 1000,
        };
        for (cpu, siblings) in [
            (0, "0-1"),
            (1, "0-1"),
            (2, "2,3"),
            (3, "3,2"),
            (4, "4"),
            (5, "5"),
        ] {
            write_file(
                &hybrid.sys_root.join(format!(
                    "devices/system/cpu/cpu{cpu}/topology/thread_siblings_list"
                )),
                &format!("{siblings}\n"),
            );
        }
        write_file(
            &hybrid.sys_root.join("devices/system/cpu/cpu6/online"),
            "0\n",
        );
        write_file(
            &hybrid
                .sys_root
                .join("devices/system/cpu/cpu6/topology/thread_siblings_list"),
            "6\n",
        );
        assert_eq!(read_physical_cpu_cores(&hybrid, 6), 4);

        // 3. Multi-socket / multi-die via core_id when sibling lists are absent
        let multi_dir = tempfile::tempdir().unwrap();
        let multi = LinuxPaths {
            proc_root: multi_dir.path().join("proc"),
            sys_root: multi_dir.path().join("sys"),
            cgroup_root: multi_dir.path().join("cgroup"),
            kite_state_dir: multi_dir.path().join("state"),
            kite_data_dir: multi_dir.path().join("share"),
            uid: 1000,
        };
        for (cpu, pkg, die, core) in [
            (0, 0, 0, 0),
            (1, 0, 0, 0),
            (2, 0, 1, 0),
            (3, 0, 1, 0),
            (4, 1, 0, 0),
            (5, 1, 0, 0),
        ] {
            let topo = multi
                .sys_root
                .join(format!("devices/system/cpu/cpu{cpu}/topology"));
            write_file(&topo.join("physical_package_id"), &format!("{pkg}\n"));
            write_file(&topo.join("die_id"), &format!("{die}\n"));
            write_file(&topo.join("core_id"), &format!("{core}\n"));
        }
        assert_eq!(read_physical_cpu_cores(&multi, 6), 3);

        // 4. /proc/cpuinfo fallback when sysfs topology is unavailable (6 cores / 12 threads like Ryzen 5 PRO 5650GE)
        let cpuinfo_dir = tempfile::tempdir().unwrap();
        let cpuinfo_paths = LinuxPaths {
            proc_root: cpuinfo_dir.path().join("proc"),
            sys_root: cpuinfo_dir.path().join("sys"),
            cgroup_root: cpuinfo_dir.path().join("cgroup"),
            kite_state_dir: cpuinfo_dir.path().join("state"),
            kite_data_dir: cpuinfo_dir.path().join("share"),
            uid: 1000,
        };
        let mut cpuinfo = String::new();
        for cpu in 0..12u32 {
            let core = cpu % 6;
            cpuinfo.push_str(&format!(
                "processor\t: {cpu}\nphysical id\t: 0\nsiblings\t: 12\ncore id\t\t: {core}\ncpu cores\t: 6\n\n"
            ));
        }
        write_file(&cpuinfo_paths.proc_root.join("cpuinfo"), &cpuinfo);
        assert_eq!(read_physical_cpu_cores(&cpuinfo_paths, 12), 6);

        // 5. /proc/cpuinfo fallback when only `cpu cores` is present
        let cores_only_dir = tempfile::tempdir().unwrap();
        let cores_only = LinuxPaths {
            proc_root: cores_only_dir.path().join("proc"),
            sys_root: cores_only_dir.path().join("sys"),
            cgroup_root: cores_only_dir.path().join("cgroup"),
            kite_state_dir: cores_only_dir.path().join("state"),
            kite_data_dir: cores_only_dir.path().join("share"),
            uid: 1000,
        };
        write_file(
            &cores_only.proc_root.join("cpuinfo"),
            "processor\t: 0\nphysical id\t: 0\ncpu cores\t: 6\n\nprocessor\t: 1\nphysical id\t: 1\ncpu cores\t: 6\n",
        );
        assert_eq!(read_physical_cpu_cores(&cores_only, 24), 12);
    }
}
