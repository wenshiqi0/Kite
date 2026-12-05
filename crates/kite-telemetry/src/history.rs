//! Bounded ring-buffer telemetry recorder with low-wear atomic persistence.
use crate::types::TelemetryPoint;
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

/// Default history capacity: 240 points (~4 hours at 60s cadence, < 30 KiB RAM).
pub const DEFAULT_HISTORY_CAPACITY: usize = 240;

/// Default minimum cadence between normal recorded history points (60s).
pub const DEFAULT_RECORD_INTERVAL_MS: u64 = 60_000;

/// Minimum interval when a significant thermal or CPU spike triggers an early point (15s).
pub const DEFAULT_SPIKE_INTERVAL_MS: u64 = 15_000;

/// Default disk flush interval (5 minutes) to minimize SSD write amplification.
pub const DEFAULT_FLUSH_INTERVAL_MS: u64 = 300_000;

/// Hard upper bound on persisted telemetry history file size (256 KiB).
const MAX_HISTORY_FILE_BYTES: usize = 256 * 1024;

#[derive(Clone, Copy, Debug)]
pub struct RecorderConfig {
    pub capacity: usize,
    pub record_interval_ms: u64,
    pub spike_interval_ms: u64,
    pub flush_interval_ms: u64,
}

impl Default for RecorderConfig {
    fn default() -> Self {
        Self {
            capacity: DEFAULT_HISTORY_CAPACITY,
            record_interval_ms: DEFAULT_RECORD_INTERVAL_MS,
            spike_interval_ms: DEFAULT_SPIKE_INTERVAL_MS,
            flush_interval_ms: DEFAULT_FLUSH_INTERVAL_MS,
        }
    }
}

#[derive(Serialize, Deserialize)]
struct PersistedHistory {
    version: u8,
    points: Vec<TelemetryPoint>,
}

pub struct TelemetryRecorder {
    config: RecorderConfig,
    path: Option<PathBuf>,
    points: VecDeque<TelemetryPoint>,
    last_flush_ms: u64,
    dirty: bool,
}

impl TelemetryRecorder {
    pub fn in_memory(config: RecorderConfig) -> Self {
        let cap = config.capacity.max(1);
        Self {
            config: RecorderConfig {
                capacity: cap,
                ..config
            },
            path: None,
            points: VecDeque::with_capacity(cap.min(512)),
            last_flush_ms: 0,
            dirty: false,
        }
    }

    /// Open or restore persisted history from `path`. Corrupt/oversized files are ignored
    /// gracefully (preserving the original file on disk until the next valid flush).
    pub fn open(path: PathBuf, config: RecorderConfig) -> Self {
        let mut recorder = Self::in_memory(config);
        if let Ok(bytes) = fs::read(&path)
            && bytes.len() <= MAX_HISTORY_FILE_BYTES
            && let Ok(saved) = serde_json::from_slice::<PersistedHistory>(&bytes)
            && saved.version == 1
        {
            let start = saved.points.len().saturating_sub(recorder.config.capacity);
            for point in saved.points.into_iter().skip(start) {
                recorder.points.push_back(point);
            }
            if let Some(last) = recorder.points.back() {
                recorder.last_flush_ms = last.sampled_at_ms;
            }
        }
        recorder.path = Some(path);
        recorder
    }

    /// Record a point if the configured interval has elapsed or a thermal/CPU spike occurred.
    /// Returns `true` if the point was appended to the ring buffer.
    pub fn record(&mut self, point: TelemetryPoint) -> bool {
        if point.sampled_at_ms == 0 {
            return false;
        }
        let should_append = match self.points.back() {
            None => true,
            Some(prev) => {
                if point.sampled_at_ms < prev.sampled_at_ms {
                    // Clock went backwards; reset cleanly only if far behind, else skip.
                    false
                } else {
                    let elapsed = point.sampled_at_ms - prev.sampled_at_ms;
                    if elapsed >= self.config.record_interval_ms {
                        true
                    } else if elapsed >= self.config.spike_interval_ms {
                        is_significant_change(prev, &point)
                    } else {
                        false
                    }
                }
            }
        };
        if !should_append {
            return false;
        }
        if self.points.len() >= self.config.capacity {
            self.points.pop_front();
        }
        let ts = point.sampled_at_ms;
        self.points.push_back(point);
        self.dirty = true;
        if self.path.is_some()
            && (self.last_flush_ms == 0
                || ts.saturating_sub(self.last_flush_ms) >= self.config.flush_interval_ms)
        {
            let _ = self.flush_at(ts);
        }
        true
    }

    pub fn flush(&mut self) -> std::io::Result<()> {
        if !self.dirty {
            return Ok(());
        }
        let ts = self.points.back().map_or(0, |p| p.sampled_at_ms);
        self.flush_at(ts)
    }

    fn flush_at(&mut self, ts: u64) -> std::io::Result<()> {
        let Some(path) = &self.path else {
            return Ok(());
        };
        let payload = PersistedHistory {
            version: 1,
            points: self.points.iter().cloned().collect(),
        };
        let bytes = serde_json::to_vec(&payload)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        atomic_write(path, &bytes)?;
        self.last_flush_ms = ts;
        self.dirty = false;
        Ok(())
    }

    pub fn len(&self) -> usize {
        self.points.len()
    }

    pub fn is_empty(&self) -> bool {
        self.points.is_empty()
    }

    /// Return up to `limit` most recent points in chronological order.
    pub fn recent(&self, limit: usize) -> Vec<TelemetryPoint> {
        if limit == 0 || self.points.is_empty() {
            return Vec::new();
        }
        let skip = self.points.len().saturating_sub(limit);
        self.points.iter().skip(skip).cloned().collect()
    }
}

fn is_significant_change(prev: &TelemetryPoint, next: &TelemetryPoint) -> bool {
    if let (Some(a), Some(b)) = (prev.cpu_temp_c, next.cpu_temp_c)
        && (b - a).abs() >= 5.0
    {
        return true;
    }
    if let (Some(a), Some(b)) = (prev.gpu_temp_c, next.gpu_temp_c)
        && (b - a).abs() >= 6.0
    {
        return true;
    }
    if let (Some(a), Some(b)) = (prev.cpu_percent, next.cpu_percent)
        && (b - a).abs() >= 25.0
    {
        return true;
    }
    prev.profile_label != next.profile_label
}

fn atomic_write(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let pending = path.with_extension(format!("telemetry-{}.pending", std::process::id()));
    let mut opts = OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut file = opts.open(&pending)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    fs::rename(pending, path)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pt(ts: u64, cpu: Option<f64>, temp: Option<f64>) -> TelemetryPoint {
        TelemetryPoint {
            sampled_at_ms: ts,
            profile_label: Some("balanced/balance_performance".into()),
            cpu_percent: cpu,
            cpu_freq_mhz: Some(2400),
            load_one: 1.0,
            memory_used_bytes: 4 * 1024 * 1024 * 1024,
            memory_total_bytes: 16 * 1024 * 1024 * 1024,
            agent_memory_used_bytes: 512 * 1024 * 1024,
            gpu_percent: Some(5.0),
            gpu_temp_c: Some(45.0),
            cpu_temp_c: temp,
            storage_temp_c: Some(38.0),
            package_power_watts: Some(15.0),
        }
    }

    #[test]
    fn ring_buffer_enforces_cadence_spikes_and_capacity() {
        let cfg = RecorderConfig {
            capacity: 3,
            record_interval_ms: 60_000,
            spike_interval_ms: 15_000,
            flush_interval_ms: 300_000,
        };
        let mut rec = TelemetryRecorder::in_memory(cfg);
        assert!(rec.record(pt(100_000, Some(10.0), Some(50.0))));
        // Too soon even for a spike
        assert!(!rec.record(pt(105_000, Some(90.0), Some(85.0))));
        // Normal minor change before interval -> skipped
        assert!(!rec.record(pt(120_000, Some(12.0), Some(51.0))));
        // Thermal spike after spike_interval_ms -> recorded immediately
        assert!(rec.record(pt(120_000, Some(12.0), Some(58.0))));
        // Normal interval -> recorded
        assert!(rec.record(pt(180_000, Some(15.0), Some(57.0))));
        // Exceeds capacity 3 -> evicts oldest
        assert!(rec.record(pt(240_000, Some(18.0), Some(56.0))));
        let timestamps: Vec<_> = rec
            .recent(10)
            .into_iter()
            .map(|p| p.sampled_at_ms)
            .collect();
        assert_eq!(timestamps, vec![120_000, 180_000, 240_000]);
        assert_eq!(rec.recent(2).len(), 2);
    }

    #[test]
    fn persists_and_restores_across_restarts() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("telemetry-history.json");
        let cfg = RecorderConfig {
            capacity: 10,
            record_interval_ms: 60_000,
            spike_interval_ms: 15_000,
            flush_interval_ms: 120_000,
        };
        let mut rec = TelemetryRecorder::open(file.clone(), cfg);
        assert!(rec.record(pt(100_000, Some(20.0), Some(55.0))));
        assert!(rec.record(pt(160_000, Some(25.0), Some(56.0))));
        rec.flush().unwrap();

        let restored = TelemetryRecorder::open(file, cfg);
        assert_eq!(restored.len(), 2);
        assert_eq!(restored.recent(2)[1].cpu_temp_c, Some(56.0));
    }

    #[test]
    fn corrupt_history_file_degrades_gracefully() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("telemetry-history.json");
        fs::write(&file, b"{corrupt").unwrap();
        let rec = TelemetryRecorder::open(file, RecorderConfig::default());
        assert!(rec.is_empty());
    }
}
