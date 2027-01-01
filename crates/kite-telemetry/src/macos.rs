//! Pure-Rust zero-subprocess macOS host telemetry collector.
//!
//! Reads Darwin kernel statistics directly in-process via Mach (`host_processor_info`,
//! `host_statistics64`), BSD (`sysctlbyname`, `getloadavg`, `libproc`), IOKit
//! (`IOAccelerator`, `AppleSMC`, `pmgr`), and dynamically loaded `libIOReport` /
//! `IOHIDEventSystemClient` / `NSProcessInfo` without spawning child processes or
//! requiring elevated privileges.
use crate::types::{
    GpuTelemetry, MAX_THERMAL_SENSORS, MAX_TOP_PROCESSES, PowerProfile, RawHostSample,
    RawProcessSample, ThermalSensor, ThermalTelemetry,
};
use serde::Deserialize;
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString, c_char, c_double, c_int, c_long, c_void};
use std::fs;
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

// Mach / BSD / libproc constants verified against macOS 14+ arm64/x86_64 SDK headers.
const KERN_SUCCESS: c_int = 0;
const PROCESSOR_CPU_LOAD_INFO: c_int = 2;
const CPU_STATE_MAX: usize = 4;
const HOST_VM_INFO64: c_int = 4;
const HOST_VM_INFO64_COUNT: u32 = 62;
const PROC_ALL_PIDS: u32 = 1;
const PROC_PIDTBSDINFO: c_int = 3;
const PROC_PIDTASKINFO: c_int = 4;
const RUSAGE_INFO_V4: c_int = 4;
const SC_CLK_TCK: c_int = 3;
const SZOMB: u32 = 5;
const RTLD_LAZY: c_int = 1;
const KCF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
const KCF_NUMBER_SINT64_TYPE: c_long = 4;
const KCF_NUMBER_INT_TYPE: c_long = 9;
const KIO_MAIN_PORT_DEFAULT: u32 = 0;
const SMC_CMD_READ_BYTES: u8 = 5;
const SMC_CMD_READ_INDEX: u8 = 8;
const SMC_CMD_READ_KEYINFO: u8 = 9;
const SMC_SELECTOR_CALL: u32 = 2;
const MIN_IOREPORT_DELTA: Duration = Duration::from_millis(50);

type CFTypeRef = *const c_void;
type CFStringRef = *const c_void;
type CFDictionaryRef = *const c_void;
type CFMutableDictionaryRef = *mut c_void;
type CFArrayRef = *const c_void;
type CFNumberRef = *const c_void;
type CFDataRef = *const c_void;
type CFAllocatorRef = *const c_void;
type CFIndex = isize;
type CFTypeID = usize;

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct MachTimebaseInfo {
    numer: u32,
    denom: u32,
}

#[repr(C, align(8))]
struct AlignedBuf<const N: usize>([u8; N]);

impl<const N: usize> AlignedBuf<N> {
    fn zeroed() -> Self {
        Self([0u8; N])
    }

    fn read_u32(&self, offset: usize) -> u32 {
        u32::from_ne_bytes(self.0[offset..offset + 4].try_into().unwrap())
    }

    fn read_u64(&self, offset: usize) -> u64 {
        u64::from_ne_bytes(self.0[offset..offset + 8].try_into().unwrap())
    }
}

unsafe extern "C" {
    fn sysctlbyname(
        name: *const c_char,
        oldp: *mut c_void,
        oldlenp: *mut usize,
        newp: *mut c_void,
        newlen: usize,
    ) -> c_int;
    fn getloadavg(loadavg: *mut c_double, nelem: c_int) -> c_int;
    fn sysconf(name: c_int) -> c_long;
    fn getuid() -> u32;
    fn dlopen(path: *const c_char, mode: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;

    fn mach_host_self() -> u32;
    fn mach_task_self() -> u32;
    fn mach_port_deallocate(task: u32, name: u32) -> c_int;
    fn mach_timebase_info(info: *mut MachTimebaseInfo) -> c_int;
    fn host_processor_info(
        host: u32,
        flavor: c_int,
        out_processor_count: *mut u32,
        out_processor_info: *mut *mut c_int,
        out_processor_info_cnt: *mut u32,
    ) -> c_int;
    fn vm_deallocate(target_task: u32, address: usize, size: usize) -> c_int;
    fn host_statistics64(
        host_priv: u32,
        flavor: c_int,
        host_info_out: *mut c_void,
        host_info_out_cnt: *mut u32,
    ) -> c_int;

    fn proc_listpids(r#type: u32, typeinfo: u32, buffer: *mut c_void, buffersize: c_int) -> c_int;
    fn proc_pidinfo(
        pid: c_int,
        flavor: c_int,
        arg: u64,
        buffer: *mut c_void,
        buffersize: c_int,
    ) -> c_int;
    fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *mut c_void) -> c_int;
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    static kCFAllocatorDefault: CFAllocatorRef;
    static kCFTypeDictionaryKeyCallBacks: c_void;
    static kCFTypeDictionaryValueCallBacks: c_void;

    fn CFRelease(cf: CFTypeRef);
    fn CFGetTypeID(cf: CFTypeRef) -> CFTypeID;
    fn CFStringGetTypeID() -> CFTypeID;
    fn CFDictionaryGetTypeID() -> CFTypeID;
    fn CFArrayGetTypeID() -> CFTypeID;
    fn CFNumberGetTypeID() -> CFTypeID;
    fn CFDataGetTypeID() -> CFTypeID;

    fn CFStringCreateWithCString(
        alloc: CFAllocatorRef,
        c_str: *const c_char,
        encoding: u32,
    ) -> CFStringRef;
    fn CFStringGetCString(
        the_string: CFStringRef,
        buffer: *mut c_char,
        buffer_size: CFIndex,
        encoding: u32,
    ) -> u8;

    fn CFDictionaryCreate(
        allocator: CFAllocatorRef,
        keys: *const *const c_void,
        values: *const *const c_void,
        num_values: CFIndex,
        key_callbacks: *const c_void,
        value_callbacks: *const c_void,
    ) -> CFDictionaryRef;
    fn CFDictionaryCreateMutableCopy(
        allocator: CFAllocatorRef,
        capacity: CFIndex,
        the_dict: CFDictionaryRef,
    ) -> CFMutableDictionaryRef;
    fn CFDictionaryGetValue(the_dict: CFDictionaryRef, key: *const c_void) -> *const c_void;

    fn CFArrayGetCount(the_array: CFArrayRef) -> CFIndex;
    fn CFArrayGetValueAtIndex(the_array: CFArrayRef, idx: CFIndex) -> *const c_void;

    fn CFNumberCreate(
        allocator: CFAllocatorRef,
        the_type: c_long,
        value_ptr: *const c_void,
    ) -> CFNumberRef;
    fn CFNumberGetValue(number: CFNumberRef, the_type: c_long, value_ptr: *mut c_void) -> u8;

    fn CFDataGetLength(the_data: CFDataRef) -> CFIndex;
    fn CFDataGetBytePtr(the_data: CFDataRef) -> *const u8;
}

#[link(name = "IOKit", kind = "framework")]
unsafe extern "C" {
    fn IOServiceMatching(name: *const c_char) -> CFMutableDictionaryRef;
    fn IOServiceNameMatching(name: *const c_char) -> CFMutableDictionaryRef;
    fn IOServiceGetMatchingService(main_port: u32, matching: CFDictionaryRef) -> u32;
    fn IOServiceGetMatchingServices(
        main_port: u32,
        matching: CFDictionaryRef,
        existing: *mut u32,
    ) -> c_int;
    fn IOIteratorNext(iterator: u32) -> u32;
    fn IOObjectGetClass(object: u32, class_name: *mut c_char) -> c_int;
    fn IOObjectRelease(object: u32) -> c_int;
    fn IORegistryEntryCreateCFProperties(
        entry: u32,
        properties: *mut CFMutableDictionaryRef,
        allocator: CFAllocatorRef,
        options: u32,
    ) -> c_int;
    fn IORegistryEntryCreateCFProperty(
        entry: u32,
        key: CFStringRef,
        allocator: CFAllocatorRef,
        options: u32,
    ) -> CFTypeRef;
    fn IOServiceOpen(service: u32, owning_task: u32, r#type: u32, connect: *mut u32) -> c_int;
    fn IOServiceClose(connect: u32) -> c_int;
    fn IOConnectCallStructMethod(
        connection: u32,
        selector: u32,
        input_struct: *const c_void,
        input_struct_cnt: usize,
        output_struct: *mut c_void,
        output_struct_cnt: *mut usize,
    ) -> c_int;
}

struct CfGuard(CFTypeRef);
impl CfGuard {
    fn new(ptr: CFTypeRef) -> Option<Self> {
        (!ptr.is_null()).then_some(Self(ptr))
    }

    fn as_ptr(&self) -> CFTypeRef {
        self.0
    }
}
impl Drop for CfGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { CFRelease(self.0) };
        }
    }
}

struct SendCf(CFTypeRef);
// SAFETY: Immutable CF objects held exclusively inside a Mutex-guarded sampler state.
unsafe impl Send for SendCf {}
impl Drop for SendCf {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { CFRelease(self.0) };
        }
    }
}

struct SendPtr(*mut c_void);
// SAFETY: Opaque IOReport subscription handle accessed exclusively under Mutex.
unsafe impl Send for SendPtr {}

struct IoGuard(u32);
impl IoGuard {
    fn new(obj: u32) -> Option<Self> {
        (obj != 0).then_some(Self(obj))
    }
}
impl Drop for IoGuard {
    fn drop(&mut self) {
        if self.0 != 0 {
            unsafe { IOObjectRelease(self.0) };
        }
    }
}

struct SmcConnGuard(u32);
impl Drop for SmcConnGuard {
    fn drop(&mut self) {
        if self.0 != 0 {
            unsafe { IOServiceClose(self.0) };
        }
    }
}

struct MachHostPort(u32);
impl MachHostPort {
    fn acquire() -> Self {
        Self(unsafe { mach_host_self() })
    }
}
impl Drop for MachHostPort {
    fn drop(&mut self) {
        if self.0 != 0 {
            unsafe { mach_port_deallocate(mach_task_self(), self.0) };
        }
    }
}

fn cf_string(s: &str) -> Option<CfGuard> {
    let c = CString::new(s).ok()?;
    CfGuard::new(unsafe {
        CFStringCreateWithCString(kCFAllocatorDefault, c.as_ptr(), KCF_STRING_ENCODING_UTF8)
    })
}

fn cf_to_string(ptr: CFTypeRef) -> Option<String> {
    if ptr.is_null() || unsafe { CFGetTypeID(ptr) != CFStringGetTypeID() } {
        return None;
    }
    let mut buf = [0u8; 256];
    let ok = unsafe {
        CFStringGetCString(
            ptr,
            buf.as_mut_ptr().cast::<c_char>(),
            buf.len() as CFIndex,
            KCF_STRING_ENCODING_UTF8,
        )
    };
    if ok == 0 {
        return None;
    }
    let cstr = unsafe { CStr::from_ptr(buf.as_ptr().cast::<c_char>()) };
    let text = cstr.to_string_lossy().trim().to_owned();
    (!text.is_empty()).then_some(text)
}

fn cf_dict_i64(dict: CFDictionaryRef, key: &str) -> Option<i64> {
    let cf_key = cf_string(key)?;
    let val = unsafe { CFDictionaryGetValue(dict, cf_key.as_ptr()) };
    if val.is_null() || unsafe { CFGetTypeID(val) != CFNumberGetTypeID() } {
        return None;
    }
    let mut out: i64 = 0;
    let ok =
        unsafe { CFNumberGetValue(val, KCF_NUMBER_SINT64_TYPE, (&raw mut out).cast::<c_void>()) };
    (ok != 0).then_some(out)
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}

fn round1(value: f64) -> f64 {
    (value * 10.0).round() / 10.0
}

fn sysctl_u64(name: &str) -> Option<u64> {
    let cname = CString::new(name).ok()?;
    let mut val_u64: u64 = 0;
    let mut len = std::mem::size_of::<u64>();
    let rc = unsafe {
        sysctlbyname(
            cname.as_ptr(),
            (&raw mut val_u64).cast::<c_void>(),
            &raw mut len,
            ptr::null_mut(),
            0,
        )
    };
    if rc == 0 {
        return match len {
            8 => Some(val_u64),
            4 => Some(u32::from_ne_bytes(val_u64.to_ne_bytes()[..4].try_into().unwrap()) as u64),
            _ => None,
        };
    }
    // Retry as 32-bit integer in case kernel rejects an 8-byte buffer for a 4-byte sysctl.
    let mut val_u32: u32 = 0;
    let mut len32 = std::mem::size_of::<u32>();
    let rc32 = unsafe {
        sysctlbyname(
            cname.as_ptr(),
            (&raw mut val_u32).cast::<c_void>(),
            &raw mut len32,
            ptr::null_mut(),
            0,
        )
    };
    (rc32 == 0 && len32 == 4).then_some(val_u32 as u64)
}

fn sysctl_i32(name: &str) -> Option<i32> {
    let cname = CString::new(name).ok()?;
    let mut val: i32 = 0;
    let mut len = std::mem::size_of::<i32>();
    let rc = unsafe {
        sysctlbyname(
            cname.as_ptr(),
            (&raw mut val).cast::<c_void>(),
            &raw mut len,
            ptr::null_mut(),
            0,
        )
    };
    (rc == 0 && len == 4).then_some(val)
}

fn read_swap_usage() -> (u64, u64) {
    let Ok(cname) = CString::new("vm.swapusage") else {
        return (0, 0);
    };
    let mut buf = AlignedBuf::<32>::zeroed();
    let mut len = buf.0.len();
    let rc = unsafe {
        sysctlbyname(
            cname.as_ptr(),
            buf.0.as_mut_ptr().cast::<c_void>(),
            &raw mut len,
            ptr::null_mut(),
            0,
        )
    };
    if rc != 0 || len < 24 {
        return (0, 0);
    }
    (buf.read_u64(0), buf.read_u64(16))
}

fn read_load_average() -> [f64; 3] {
    let mut avg = [0.0f64; 3];
    let n = unsafe { getloadavg(avg.as_mut_ptr(), 3) };
    if n < 3 {
        return [0.0, 0.0, 0.0];
    }
    for v in &mut avg {
        if !v.is_finite() || *v < 0.0 {
            *v = 0.0;
        }
    }
    avg
}

/// Compute macOS available memory matching Activity Monitor's "Memory Used" formula:
/// `used = (internal - purgeable + wired + compressor) * page_size`, `available = total - used`.
pub(crate) fn compute_macos_available_bytes(
    total_bytes: u64,
    page_size: u64,
    internal_pages: u64,
    purgeable_pages: u64,
    wire_pages: u64,
    compressor_pages: u64,
) -> u64 {
    let app_pages = internal_pages.saturating_sub(purgeable_pages);
    let used_pages = app_pages
        .saturating_add(wire_pages)
        .saturating_add(compressor_pages);
    let used_bytes = used_pages.saturating_mul(page_size);
    total_bytes.saturating_sub(used_bytes).min(total_bytes)
}

/// Map `kern.memorystatus_vm_pressure_level` (1=normal, 2=warn, 4=critical) and
/// fallback `vm.memory_pressure` into the shared `(some, full)` stall metrics.
pub(crate) fn map_macos_pressure_level(
    vm_pressure_level: Option<i32>,
    vm_memory_pressure: Option<i32>,
) -> (f64, f64) {
    match vm_pressure_level {
        Some(level) if level >= 4 => (100.0, 100.0),
        Some(level) if level >= 2 => (15.0, 0.0),
        Some(_) => (0.0, 0.0),
        None => {
            if vm_memory_pressure.is_some_and(|v| v > 0) {
                (15.0, 0.0)
            } else {
                (0.0, 0.0)
            }
        }
    }
}

/// Normalize Apple Silicon `pmgr` `voltage-states*-sram` frequency tables into MHz.
/// M1–M3 encode CPU/GPU tables in Hz (`>= 100_000_000`); M4 encodes CPU tables in kHz.
pub(crate) fn parse_pmgr_mhz_table(bytes: &[u8]) -> Vec<u32> {
    let mut freqs = Vec::new();
    for chunk in bytes.as_chunks::<8>().0 {
        let raw = u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
        if raw == 0 {
            continue;
        }
        let mhz = if raw >= 100_000_000 {
            raw / 1_000_000
        } else if raw >= 100_000 {
            raw / 1_000
        } else {
            raw
        };
        if (50..=10_000).contains(&mhz) {
            freqs.push(mhz);
        }
    }
    freqs
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SmcSensorKind {
    CpuE,
    CpuP,
    CpuGeneric,
    Gpu,
    Storage,
    Wifi,
    SystemPower,
}

fn classify_smc_key(key: &str) -> Option<SmcSensorKind> {
    let bytes = key.as_bytes();
    if bytes.len() != 4 {
        return None;
    }
    if key == "PSTR" {
        return Some(SmcSensorKind::SystemPower);
    }
    if bytes[0] != b'T' {
        return None;
    }
    match bytes[1] {
        b'e' => Some(SmcSensorKind::CpuE),
        b'p' => Some(SmcSensorKind::CpuP),
        b'C' => Some(SmcSensorKind::CpuGeneric),
        b'g' | b'G' => Some(SmcSensorKind::Gpu),
        b'H' => Some(SmcSensorKind::Storage),
        b'W' => Some(SmcSensorKind::Wifi),
        _ => None,
    }
}

fn fourcc(s: &str) -> u32 {
    let b = s.as_bytes();
    ((b[0] as u32) << 24) | ((b[1] as u32) << 16) | ((b[2] as u32) << 8) | (b[3] as u32)
}

fn unfourcc(v: u32) -> [u8; 4] {
    [
        ((v >> 24) & 0xff) as u8,
        ((v >> 16) & 0xff) as u8,
        ((v >> 8) & 0xff) as u8,
        (v & 0xff) as u8,
    ]
}

fn smc_call(conn: u32, input: &AlignedBuf<80>, output: &mut AlignedBuf<80>) -> bool {
    let mut out_size = output.0.len();
    output.0.fill(0);
    let kr = unsafe {
        IOConnectCallStructMethod(
            conn,
            SMC_SELECTOR_CALL,
            input.0.as_ptr().cast::<c_void>(),
            input.0.len(),
            output.0.as_mut_ptr().cast::<c_void>(),
            &raw mut out_size,
        )
    };
    kr == KERN_SUCCESS
}

fn smc_read_key(conn: u32, key: u32) -> Option<(u32, u32, [u8; 32])> {
    let mut input = AlignedBuf::<80>::zeroed();
    let mut info = AlignedBuf::<80>::zeroed();
    input.0[0..4].copy_from_slice(&key.to_ne_bytes());
    input.0[42] = SMC_CMD_READ_KEYINFO;
    if !smc_call(conn, &input, &mut info) || info.0[40] != 0 {
        return None;
    }
    let data_size = info.read_u32(28);
    let data_type = info.read_u32(32);
    if data_size == 0 || data_size > 32 {
        return None;
    }
    input.0[28..32].copy_from_slice(&data_size.to_ne_bytes());
    input.0[42] = SMC_CMD_READ_BYTES;
    let mut val = AlignedBuf::<80>::zeroed();
    if !smc_call(conn, &input, &mut val) || val.0[40] != 0 {
        return None;
    }
    let mut bytes = [0u8; 32];
    bytes.copy_from_slice(&val.0[48..80]);
    Some((data_size, data_type, bytes))
}

fn decode_smc_value(data_size: u32, data_type: u32, bytes: &[u8; 32]) -> Option<f64> {
    let dt = unfourcc(data_type);
    let val = match (&dt, data_size) {
        (b"flt ", 4) => f32::from_le_bytes(bytes[0..4].try_into().unwrap()) as f64,
        (b"sp78", 2) => {
            let raw = i16::from_be_bytes([bytes[0], bytes[1]]);
            raw as f64 / 256.0
        }
        (b"fpe2", 2) => {
            let raw = u16::from_be_bytes([bytes[0], bytes[1]]);
            raw as f64 / 4.0
        }
        _ => return None,
    };
    val.is_finite().then_some(val)
}

fn open_smc() -> Option<(IoGuard, SmcConnGuard)> {
    let matching = unsafe { IOServiceMatching(c"AppleSMC".as_ptr()) };
    if matching.is_null() {
        return None;
    }
    let svc =
        IoGuard::new(unsafe { IOServiceGetMatchingService(KIO_MAIN_PORT_DEFAULT, matching) })?;
    let mut conn: u32 = 0;
    let kr = unsafe { IOServiceOpen(svc.0, mach_task_self(), 0, &raw mut conn) };
    if kr != KERN_SUCCESS || conn == 0 {
        return None;
    }
    Some((svc, SmcConnGuard(conn)))
}

fn discover_smc_keys(conn: u32) -> Vec<(u32, SmcSensorKind)> {
    let Some((size, _, bytes)) = smc_read_key(conn, fourcc("#KEY")) else {
        return Vec::new();
    };
    if size < 4 {
        return Vec::new();
    }
    let total = u32::from_be_bytes(bytes[0..4].try_into().unwrap()).min(4096);
    let mut found = Vec::new();
    let mut input = AlignedBuf::<80>::zeroed();
    let mut out = AlignedBuf::<80>::zeroed();
    for index in 0..total {
        input.0.fill(0);
        input.0[42] = SMC_CMD_READ_INDEX;
        input.0[44..48].copy_from_slice(&index.to_ne_bytes());
        if !smc_call(conn, &input, &mut out) {
            continue;
        }
        let key = out.read_u32(0);
        let name_bytes = unfourcc(key);
        let Ok(name) = std::str::from_utf8(&name_bytes) else {
            continue;
        };
        if let Some(kind) = classify_smc_key(name) {
            found.push((key, kind));
        }
    }
    found
}

fn read_smc_thermal(keys: &[(u32, SmcSensorKind)]) -> (ThermalTelemetry, Option<f64>) {
    let mut thermal = ThermalTelemetry::default();
    if keys.is_empty() {
        return (thermal, None);
    }
    let Some((_svc, conn)) = open_smc() else {
        return (thermal, None);
    };

    let mut cpu_e = Vec::new();
    let mut cpu_p = Vec::new();
    let mut cpu_gen = Vec::new();
    let mut gpu_vals = Vec::new();
    let mut storage_max: Option<f64> = None;
    let mut wifi_max: Option<f64> = None;
    let mut system_power_w: Option<f64> = None;

    for &(key, kind) in keys {
        let Some((size, dt, bytes)) = smc_read_key(conn.0, key) else {
            continue;
        };
        let Some(val) = decode_smc_value(size, dt, &bytes) else {
            continue;
        };
        match kind {
            SmcSensorKind::SystemPower => {
                if (0.0..=500.0).contains(&val) {
                    system_power_w = Some(round1(val));
                }
            }
            _ => {
                if !(5.0..=140.0).contains(&val) {
                    continue;
                }
                match kind {
                    SmcSensorKind::CpuE => cpu_e.push(val),
                    SmcSensorKind::CpuP => cpu_p.push(val),
                    SmcSensorKind::CpuGeneric => cpu_gen.push(val),
                    SmcSensorKind::Gpu => gpu_vals.push(val),
                    SmcSensorKind::Storage => {
                        storage_max = Some(storage_max.map_or(val, |m| m.max(val)));
                    }
                    SmcSensorKind::Wifi => {
                        wifi_max = Some(wifi_max.map_or(val, |m| m.max(val)));
                    }
                    SmcSensorKind::SystemPower => {}
                }
            }
        }
    }

    let avg = |vals: &[f64]| -> Option<f64> {
        (!vals.is_empty()).then(|| round1(vals.iter().sum::<f64>() / vals.len() as f64))
    };
    let max_val =
        |vals: &[f64]| -> Option<f64> { vals.iter().copied().reduce(f64::max).map(round1) };

    let mut all_cpu = Vec::with_capacity(cpu_e.len() + cpu_p.len() + cpu_gen.len());
    all_cpu.extend_from_slice(&cpu_e);
    all_cpu.extend_from_slice(&cpu_p);
    all_cpu.extend_from_slice(&cpu_gen);

    thermal.cpu_temp_c = avg(&all_cpu);
    thermal.gpu_temp_c = avg(&gpu_vals);
    thermal.storage_temp_c = storage_max.map(round1);
    thermal.wifi_temp_c = wifi_max.map(round1);

    let mut push_sensor = |label: &str, temp: Option<f64>| {
        if let Some(temp_c) = temp
            && thermal.sensors.len() < MAX_THERMAL_SENSORS
        {
            thermal.sensors.push(ThermalSensor {
                source: "smc".into(),
                label: label.into(),
                temp_c,
                high_c: None,
                crit_c: None,
            });
        }
    };
    push_sensor("CPU P-core", avg(&cpu_p));
    push_sensor("CPU E-core", avg(&cpu_e));
    if cpu_p.is_empty() && cpu_e.is_empty() {
        push_sensor("CPU", avg(&cpu_gen));
    }
    push_sensor("CPU Peak", max_val(&all_cpu));
    push_sensor("GPU", thermal.gpu_temp_c);
    push_sensor("Storage", thermal.storage_temp_c);
    push_sensor("Wi-Fi", thermal.wifi_temp_c);

    (thermal, system_power_w)
}

type IoHidCreateFn = unsafe extern "C" fn(CFAllocatorRef) -> *const c_void;
type IoHidSetMatchFn = unsafe extern "C" fn(*const c_void, CFDictionaryRef) -> c_int;
type IoHidCopySvcsFn = unsafe extern "C" fn(*const c_void) -> CFArrayRef;
type IoHidCopyPropFn = unsafe extern "C" fn(*const c_void, CFStringRef) -> CFTypeRef;
type IoHidCopyEventFn = unsafe extern "C" fn(*const c_void, i64, i32, i64) -> CFTypeRef;
type IoHidGetFloatFn = unsafe extern "C" fn(CFTypeRef, i32) -> f64;

struct IoHidFns {
    create: IoHidCreateFn,
    set_match: IoHidSetMatchFn,
    copy_svcs: IoHidCopySvcsFn,
    copy_prop: IoHidCopyPropFn,
    copy_event: IoHidCopyEventFn,
    get_float: IoHidGetFloatFn,
}

fn iohid_fns() -> Option<&'static IoHidFns> {
    static FNS: OnceLock<Option<IoHidFns>> = OnceLock::new();
    FNS.get_or_init(|| {
        let handle = unsafe {
            dlopen(
                c"/System/Library/Frameworks/IOKit.framework/IOKit".as_ptr(),
                RTLD_LAZY,
            )
        };
        if handle.is_null() {
            return None;
        }
        let sym = |name: &CStr| unsafe {
            let p = dlsym(handle, name.as_ptr());
            (!p.is_null()).then_some(p)
        };
        Some(unsafe {
            IoHidFns {
                create: std::mem::transmute::<*mut c_void, IoHidCreateFn>(sym(
                    c"IOHIDEventSystemClientCreate",
                )?),
                set_match: std::mem::transmute::<*mut c_void, IoHidSetMatchFn>(sym(
                    c"IOHIDEventSystemClientSetMatching",
                )?),
                copy_svcs: std::mem::transmute::<*mut c_void, IoHidCopySvcsFn>(sym(
                    c"IOHIDEventSystemClientCopyServices",
                )?),
                copy_prop: std::mem::transmute::<*mut c_void, IoHidCopyPropFn>(sym(
                    c"IOHIDServiceClientCopyProperty",
                )?),
                copy_event: std::mem::transmute::<*mut c_void, IoHidCopyEventFn>(sym(
                    c"IOHIDServiceClientCopyEvent",
                )?),
                get_float: std::mem::transmute::<*mut c_void, IoHidGetFloatFn>(sym(
                    c"IOHIDEventGetFloatValue",
                )?),
            }
        })
    })
    .as_ref()
}

fn fill_iohid_thermal_fallback(thermal: &mut ThermalTelemetry) {
    if thermal.cpu_temp_c.is_some() && thermal.storage_temp_c.is_some() {
        return;
    }
    let Some(fns) = iohid_fns() else {
        return;
    };

    let Some(client) = CfGuard::new(unsafe { (fns.create)(kCFAllocatorDefault) }) else {
        return;
    };
    let (page, usage): (c_int, c_int) = (0xff00, 5);
    let (Some(k_page), Some(k_usage), Some(k_prod)) = (
        cf_string("PrimaryUsagePage"),
        cf_string("PrimaryUsage"),
        cf_string("Product"),
    ) else {
        return;
    };
    let Some(v_page) = CfGuard::new(unsafe {
        CFNumberCreate(
            kCFAllocatorDefault,
            KCF_NUMBER_INT_TYPE,
            (&raw const page).cast::<c_void>(),
        )
    }) else {
        return;
    };
    let Some(v_usage) = CfGuard::new(unsafe {
        CFNumberCreate(
            kCFAllocatorDefault,
            KCF_NUMBER_INT_TYPE,
            (&raw const usage).cast::<c_void>(),
        )
    }) else {
        return;
    };
    let keys = [k_page.as_ptr(), k_usage.as_ptr()];
    let vals = [v_page.as_ptr(), v_usage.as_ptr()];
    let Some(matching) = CfGuard::new(unsafe {
        CFDictionaryCreate(
            kCFAllocatorDefault,
            keys.as_ptr(),
            vals.as_ptr(),
            2,
            &raw const kCFTypeDictionaryKeyCallBacks,
            &raw const kCFTypeDictionaryValueCallBacks,
        )
    }) else {
        return;
    };
    unsafe { (fns.set_match)(client.as_ptr(), matching.as_ptr()) };
    let Some(svcs) = CfGuard::new(unsafe { (fns.copy_svcs)(client.as_ptr()) }) else {
        return;
    };
    if unsafe { CFGetTypeID(svcs.as_ptr()) != CFArrayGetTypeID() } {
        return;
    }

    let mut pmu_tdie = Vec::new();
    let mut nand_max: Option<f64> = None;
    let count = unsafe { CFArrayGetCount(svcs.as_ptr()) };
    for idx in 0..count {
        let svc = unsafe { CFArrayGetValueAtIndex(svcs.as_ptr(), idx) };
        if svc.is_null() {
            continue;
        }
        let name_guard = CfGuard::new(unsafe { (fns.copy_prop)(svc, k_prod.as_ptr()) });
        let Some(name) = name_guard.as_ref().and_then(|g| cf_to_string(g.as_ptr())) else {
            continue;
        };
        let lower = name.to_ascii_lowercase();
        if lower.contains("tcal") {
            continue;
        }
        let Some(ev) = CfGuard::new(unsafe { (fns.copy_event)(svc, 15, 0, 0) }) else {
            continue;
        };
        let temp = unsafe { (fns.get_float)(ev.as_ptr(), 15 << 16) };
        if !temp.is_finite() || !(5.0..=140.0).contains(&temp) {
            continue;
        }
        if lower.contains("tdie") {
            pmu_tdie.push(temp);
        } else if lower.contains("nand") {
            nand_max = Some(nand_max.map_or(temp, |m| m.max(temp)));
        }
    }

    if thermal.cpu_temp_c.is_none() && !pmu_tdie.is_empty() {
        let avg_temp = round1(pmu_tdie.iter().sum::<f64>() / pmu_tdie.len() as f64);
        thermal.cpu_temp_c = Some(avg_temp);
        if thermal.sensors.len() < MAX_THERMAL_SENSORS {
            thermal.sensors.push(ThermalSensor {
                source: "iohid".into(),
                label: "SoC Die".into(),
                temp_c: avg_temp,
                high_c: None,
                crit_c: None,
            });
        }
    }
    if thermal.storage_temp_c.is_none()
        && let Some(temp_c) = nand_max.map(round1)
    {
        thermal.storage_temp_c = Some(temp_c);
        if thermal.sensors.len() < MAX_THERMAL_SENSORS {
            thermal.sensors.push(ThermalSensor {
                source: "iohid".into(),
                label: "NAND".into(),
                temp_c,
                high_c: None,
                crit_c: None,
            });
        }
    }
}

fn read_ioaccelerator_gpu() -> Option<GpuTelemetry> {
    let matching = unsafe { IOServiceMatching(c"IOAccelerator".as_ptr()) };
    if matching.is_null() {
        return None;
    }
    let mut iter_raw: u32 = 0;
    if unsafe { IOServiceGetMatchingServices(KIO_MAIN_PORT_DEFAULT, matching, &raw mut iter_raw) }
        != KERN_SUCCESS
    {
        return None;
    }
    let iter = IoGuard::new(iter_raw)?;
    let mut best: Option<(u8, GpuTelemetry)> = None;

    while let Some(svc) = IoGuard::new(unsafe { IOIteratorNext(iter.0) }) {
        let mut cls_buf = [0i8; 128];
        let driver = if unsafe { IOObjectGetClass(svc.0, cls_buf.as_mut_ptr()) } == KERN_SUCCESS {
            unsafe { CStr::from_ptr(cls_buf.as_ptr()) }
                .to_string_lossy()
                .into_owned()
        } else {
            "IOAccelerator".into()
        };
        let mut props_raw: CFMutableDictionaryRef = ptr::null_mut();
        if unsafe {
            IORegistryEntryCreateCFProperties(svc.0, &raw mut props_raw, kCFAllocatorDefault, 0)
        } != KERN_SUCCESS
        {
            continue;
        }
        let Some(props) = CfGuard::new(props_raw.cast_const()) else {
            continue;
        };
        if unsafe { CFGetTypeID(props.as_ptr()) != CFDictionaryGetTypeID() } {
            continue;
        }
        let name = cf_string("model")
            .and_then(|k| {
                let v = unsafe { CFDictionaryGetValue(props.as_ptr(), k.as_ptr()) };
                cf_to_string(v)
            })
            .unwrap_or_else(|| driver.clone());

        let mut utilization_percent = None;
        let mut vram_used_bytes = None;
        if let Some(k_stats) = cf_string("PerformanceStatistics") {
            let stats = unsafe { CFDictionaryGetValue(props.as_ptr(), k_stats.as_ptr()) };
            if !stats.is_null() && unsafe { CFGetTypeID(stats) == CFDictionaryGetTypeID() } {
                if let Some(util) = cf_dict_i64(stats, "Device Utilization %")
                    && (0..=100).contains(&util)
                {
                    utilization_percent = Some(util as f64);
                }
                if let Some(in_use) = cf_dict_i64(stats, "In use system memory")
                    .filter(|&v| v > 0)
                    .or_else(|| cf_dict_i64(stats, "vramUsedBytes").filter(|&v| v > 0))
                {
                    vram_used_bytes = Some(in_use as u64);
                }
            }
        }

        let richness =
            u8::from(utilization_percent.is_some()) * 4 + u8::from(vram_used_bytes.is_some());
        let gpu = GpuTelemetry {
            name,
            driver,
            utilization_percent,
            temperature_c: None,
            power_watts: None,
            vram_used_bytes,
            vram_total_bytes: None,
            clock_mhz: None,
        };
        if best.as_ref().is_none_or(|(score, _)| richness > *score) {
            best = Some((richness, gpu));
        }
    }

    best.map(|(_, gpu)| gpu)
}

fn read_pmgr_tables() -> (Vec<u32>, Vec<u32>, Vec<u32>) {
    let matching = unsafe { IOServiceNameMatching(c"pmgr".as_ptr()) };
    if matching.is_null() {
        return (Vec::new(), Vec::new(), Vec::new());
    }
    let Some(pmgr) =
        IoGuard::new(unsafe { IOServiceGetMatchingService(KIO_MAIN_PORT_DEFAULT, matching) })
    else {
        return (Vec::new(), Vec::new(), Vec::new());
    };
    let read_table = |prop: &str| -> Vec<u32> {
        let Some(k) = cf_string(prop) else {
            return Vec::new();
        };
        let Some(data) = CfGuard::new(unsafe {
            IORegistryEntryCreateCFProperty(pmgr.0, k.as_ptr(), kCFAllocatorDefault, 0)
        }) else {
            return Vec::new();
        };
        if unsafe { CFGetTypeID(data.as_ptr()) != CFDataGetTypeID() } {
            return Vec::new();
        }
        let len = unsafe { CFDataGetLength(data.as_ptr()) };
        if len <= 0 || len > 4096 {
            return Vec::new();
        }
        let ptr = unsafe { CFDataGetBytePtr(data.as_ptr()) };
        if ptr.is_null() {
            return Vec::new();
        }
        let slice = unsafe { std::slice::from_raw_parts(ptr, len as usize) };
        parse_pmgr_mhz_table(slice)
    };
    (
        read_table("voltage-states1-sram"),
        read_table("voltage-states5-sram"),
        read_table("voltage-states9-sram"),
    )
}

type IoReportCopyChannelsFn =
    unsafe extern "C" fn(CFStringRef, CFStringRef, u64, u64, u64) -> CFDictionaryRef;
type IoReportMergeChannelsFn =
    unsafe extern "C" fn(CFMutableDictionaryRef, CFDictionaryRef, CFTypeRef);
type IoReportCreateSubFn = unsafe extern "C" fn(
    *mut c_void,
    CFMutableDictionaryRef,
    *mut CFMutableDictionaryRef,
    u64,
    CFTypeRef,
) -> *mut c_void;
type IoReportCreateSamplesFn =
    unsafe extern "C" fn(*mut c_void, CFMutableDictionaryRef, CFTypeRef) -> CFDictionaryRef;
type IoReportCreateDeltaFn =
    unsafe extern "C" fn(CFDictionaryRef, CFDictionaryRef, CFTypeRef) -> CFDictionaryRef;
type IoReportChannelStrFn = unsafe extern "C" fn(CFDictionaryRef) -> CFStringRef;
type IoReportSimpleIntFn = unsafe extern "C" fn(CFDictionaryRef, i32) -> i64;
type IoReportStateCountFn = unsafe extern "C" fn(CFDictionaryRef) -> i32;
type IoReportStateNameFn = unsafe extern "C" fn(CFDictionaryRef, i32) -> CFStringRef;
type IoReportStateResidencyFn = unsafe extern "C" fn(CFDictionaryRef, i32) -> i64;

struct IoReportFns {
    copy_channels: IoReportCopyChannelsFn,
    merge_channels: IoReportMergeChannelsFn,
    create_sub: IoReportCreateSubFn,
    create_samples: IoReportCreateSamplesFn,
    create_delta: IoReportCreateDeltaFn,
    get_group: IoReportChannelStrFn,
    get_name: IoReportChannelStrFn,
    get_unit: IoReportChannelStrFn,
    get_int: IoReportSimpleIntFn,
    state_count: IoReportStateCountFn,
    state_name: IoReportStateNameFn,
    state_residency: IoReportStateResidencyFn,
}

struct IoReportHandle {
    fns: IoReportFns,
    sub: SendPtr,
    sub_channels: SendCf,
    ecpu_mhz: Vec<u32>,
    pcpu_mhz: Vec<u32>,
    gpu_mhz: Vec<u32>,
    prev_sample: Option<(Instant, SendCf)>,
}

#[derive(Default)]
struct IoReportDelta {
    cpu_freq_mhz: Option<u32>,
    gpu_freq_mhz: Option<u32>,
    gpu_power_watts: Option<f64>,
    package_power_watts: Option<f64>,
}

impl IoReportHandle {
    fn open() -> Option<Self> {
        let lib = unsafe { dlopen(c"/usr/lib/libIOReport.dylib".as_ptr(), RTLD_LAZY) };
        if lib.is_null() {
            return None;
        }
        let sym = |name: &CStr| unsafe {
            let p = dlsym(lib, name.as_ptr());
            (!p.is_null()).then_some(p)
        };
        let fns = unsafe {
            IoReportFns {
                copy_channels: std::mem::transmute::<*mut c_void, IoReportCopyChannelsFn>(sym(
                    c"IOReportCopyChannelsInGroup",
                )?),
                merge_channels: std::mem::transmute::<*mut c_void, IoReportMergeChannelsFn>(sym(
                    c"IOReportMergeChannels",
                )?),
                create_sub: std::mem::transmute::<*mut c_void, IoReportCreateSubFn>(sym(
                    c"IOReportCreateSubscription",
                )?),
                create_samples: std::mem::transmute::<*mut c_void, IoReportCreateSamplesFn>(sym(
                    c"IOReportCreateSamples",
                )?),
                create_delta: std::mem::transmute::<*mut c_void, IoReportCreateDeltaFn>(sym(
                    c"IOReportCreateSamplesDelta",
                )?),
                get_group: std::mem::transmute::<*mut c_void, IoReportChannelStrFn>(sym(
                    c"IOReportChannelGetGroup",
                )?),
                get_name: std::mem::transmute::<*mut c_void, IoReportChannelStrFn>(sym(
                    c"IOReportChannelGetChannelName",
                )?),
                get_unit: std::mem::transmute::<*mut c_void, IoReportChannelStrFn>(sym(
                    c"IOReportChannelGetUnitLabel",
                )?),
                get_int: std::mem::transmute::<*mut c_void, IoReportSimpleIntFn>(sym(
                    c"IOReportSimpleGetIntegerValue",
                )?),
                state_count: std::mem::transmute::<*mut c_void, IoReportStateCountFn>(sym(
                    c"IOReportStateGetCount",
                )?),
                state_name: std::mem::transmute::<*mut c_void, IoReportStateNameFn>(sym(
                    c"IOReportStateGetNameForIndex",
                )?),
                state_residency: std::mem::transmute::<*mut c_void, IoReportStateResidencyFn>(sym(
                    c"IOReportStateGetResidency",
                )?),
            }
        };

        let k_energy = cf_string("Energy Model")?;
        let k_cpu = cf_string("CPU Stats")?;
        let k_cpu_sub = cf_string("CPU Core Performance States")?;
        let k_gpu = cf_string("GPU Stats")?;
        let k_gpu_sub = cf_string("GPU Performance States")?;

        let energy =
            CfGuard::new(unsafe { (fns.copy_channels)(k_energy.as_ptr(), ptr::null(), 0, 0, 0) });
        let cpu = CfGuard::new(unsafe {
            (fns.copy_channels)(k_cpu.as_ptr(), k_cpu_sub.as_ptr(), 0, 0, 0)
        });
        let gpu = CfGuard::new(unsafe {
            (fns.copy_channels)(k_gpu.as_ptr(), k_gpu_sub.as_ptr(), 0, 0, 0)
        });

        let first = energy.as_ref().or(cpu.as_ref()).or(gpu.as_ref())?;
        let merged = CfGuard::new(unsafe {
            CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, first.as_ptr()).cast_const()
        })?;
        let merged_mut = merged.as_ptr().cast_mut();
        if let Some(ref c) = cpu
            && !std::ptr::eq(c.as_ptr(), first.as_ptr())
        {
            unsafe { (fns.merge_channels)(merged_mut, c.as_ptr(), ptr::null()) };
        }
        if let Some(ref g) = gpu
            && !std::ptr::eq(g.as_ptr(), first.as_ptr())
        {
            unsafe { (fns.merge_channels)(merged_mut, g.as_ptr(), ptr::null()) };
        }

        let mut sub_ch_raw: CFMutableDictionaryRef = ptr::null_mut();
        let sub = unsafe {
            (fns.create_sub)(
                ptr::null_mut(),
                merged_mut,
                &raw mut sub_ch_raw,
                0,
                ptr::null(),
            )
        };
        if sub.is_null() || sub_ch_raw.is_null() {
            if !sub_ch_raw.is_null() {
                unsafe { CFRelease(sub_ch_raw.cast_const()) };
            }
            return None;
        }
        let (ecpu_mhz, pcpu_mhz, gpu_mhz) = read_pmgr_tables();
        Some(Self {
            fns,
            sub: SendPtr(sub),
            sub_channels: SendCf(sub_ch_raw.cast_const()),
            ecpu_mhz,
            pcpu_mhz,
            gpu_mhz,
            prev_sample: None,
        })
    }

    fn sample(&mut self) -> IoReportDelta {
        let now = Instant::now();
        let current_raw = unsafe {
            (self.fns.create_samples)(self.sub.0, self.sub_channels.0.cast_mut(), ptr::null())
        };
        if current_raw.is_null() {
            return IoReportDelta::default();
        }
        let current = SendCf(current_raw);
        let Some((prev_at, prev)) = self.prev_sample.replace((now, current)) else {
            return IoReportDelta::default();
        };
        let elapsed = now.saturating_duration_since(prev_at);
        if elapsed < MIN_IOREPORT_DELTA {
            return IoReportDelta::default();
        }
        let current_ptr = self.prev_sample.as_ref().unwrap().1.0;
        let Some(delta) =
            CfGuard::new(unsafe { (self.fns.create_delta)(prev.0, current_ptr, ptr::null()) })
        else {
            return IoReportDelta::default();
        };
        let Some(k_channels) = cf_string("IOReportChannels") else {
            return IoReportDelta::default();
        };
        let arr = unsafe { CFDictionaryGetValue(delta.as_ptr(), k_channels.as_ptr()) };
        if arr.is_null() || unsafe { CFGetTypeID(arr) != CFArrayGetTypeID() } {
            return IoReportDelta::default();
        }

        let elapsed_secs = elapsed.as_secs_f64();
        let mut cpu_joules: Option<f64> = None;
        let mut gpu_joules_precise: Option<f64> = None;
        let mut gpu_joules_fallback: Option<f64> = None;
        let mut ane_joules: Option<f64> = None;

        let mut cpu_weighted_mhz = 0.0f64;
        let mut cpu_active_res = 0.0f64;
        let mut gpu_weighted_mhz = 0.0f64;
        let mut gpu_active_res = 0.0f64;

        let count = unsafe { CFArrayGetCount(arr) };
        for idx in 0..count {
            let ch = unsafe { CFArrayGetValueAtIndex(arr, idx) };
            if ch.is_null() || unsafe { CFGetTypeID(ch) != CFDictionaryGetTypeID() } {
                continue;
            }
            let Some(group) = cf_to_string(unsafe { (self.fns.get_group)(ch) }) else {
                continue;
            };
            let Some(name) = cf_to_string(unsafe { (self.fns.get_name)(ch) }) else {
                continue;
            };
            if group == "Energy Model" {
                let raw = unsafe { (self.fns.get_int)(ch, 0) };
                if raw < 0 {
                    continue;
                }
                let unit = cf_to_string(unsafe { (self.fns.get_unit)(ch) }).unwrap_or_default();
                let Some(joules) = energy_to_joules(raw as u64, &unit) else {
                    continue;
                };
                match name.as_str() {
                    "CPU Energy" => cpu_joules = Some(joules),
                    "GPU Energy" => gpu_joules_precise = Some(joules),
                    "GPU" => gpu_joules_fallback = Some(joules),
                    "ANE" => ane_joules = Some(joules),
                    _ => {}
                }
            } else if group == "CPU Stats" {
                let table = if name.starts_with("ECPU") {
                    &self.ecpu_mhz
                } else if name.starts_with("PCPU") {
                    &self.pcpu_mhz
                } else {
                    continue;
                };
                if table.is_empty() {
                    continue;
                }
                let (w, r) = self.accumulate_freq(ch, table);
                cpu_weighted_mhz += w;
                cpu_active_res += r;
            } else if group == "GPU Stats" && name == "GPUPH" && !self.gpu_mhz.is_empty() {
                let (w, r) = self.accumulate_freq(ch, &self.gpu_mhz);
                gpu_weighted_mhz += w;
                gpu_active_res += r;
            }
        }

        let gpu_joules = gpu_joules_precise.or(gpu_joules_fallback);
        let gpu_power_watts = gpu_joules
            .map(|j| j / elapsed_secs)
            .filter(|w| w.is_finite() && (0.0..=500.0).contains(w))
            .map(round1);
        let package_power_watts = if cpu_joules.is_some() || gpu_joules.is_some() {
            let total_w =
                (cpu_joules.unwrap_or(0.0) + gpu_joules.unwrap_or(0.0) + ane_joules.unwrap_or(0.0))
                    / elapsed_secs;
            (total_w.is_finite() && (0.0..=500.0).contains(&total_w)).then(|| round1(total_w))
        } else {
            None
        };
        let cpu_freq_mhz = (cpu_active_res > 0.0).then(|| {
            (cpu_weighted_mhz / cpu_active_res)
                .round()
                .clamp(1.0, u32::MAX as f64) as u32
        });
        let gpu_freq_mhz = (gpu_active_res > 0.0).then(|| {
            (gpu_weighted_mhz / gpu_active_res)
                .round()
                .clamp(1.0, u32::MAX as f64) as u32
        });

        IoReportDelta {
            cpu_freq_mhz,
            gpu_freq_mhz,
            gpu_power_watts,
            package_power_watts,
        }
    }

    fn accumulate_freq(&self, ch: CFDictionaryRef, table: &[u32]) -> (f64, f64) {
        let sc = unsafe { (self.fns.state_count)(ch) };
        let mut active_idx = 0usize;
        let mut weighted = 0.0f64;
        let mut total_res = 0.0f64;
        for i in 0..sc {
            let sname = cf_to_string(unsafe { (self.fns.state_name)(ch, i) }).unwrap_or_default();
            if matches!(sname.as_str(), "IDLE" | "DOWN" | "OFF" | "") {
                continue;
            }
            if let Some(&mhz) = table.get(active_idx) {
                let res = unsafe { (self.fns.state_residency)(ch, i) };
                if res > 0 {
                    weighted += (res as f64) * (mhz as f64);
                    total_res += res as f64;
                }
            }
            active_idx += 1;
        }
        (weighted, total_res)
    }
}

pub(crate) fn energy_to_joules(value: u64, unit: &str) -> Option<f64> {
    match unit.trim() {
        "nJ" => Some(value as f64 * 1e-9),
        "uJ" => Some(value as f64 * 1e-6),
        "mJ" => Some(value as f64 * 1e-3),
        "J" => Some(value as f64),
        _ => None,
    }
}

type ObjcGetClassFn = unsafe extern "C" fn(*const c_char) -> *mut c_void;
type ObjcRegisterSelFn = unsafe extern "C" fn(*const c_char) -> *mut c_void;
type ObjcMsgIdFn = unsafe extern "C" fn(*mut c_void, *mut c_void) -> *mut c_void;
type ObjcMsgBoolFn = unsafe extern "C" fn(*mut c_void, *mut c_void) -> bool;
type ObjcMsgLongFn = unsafe extern "C" fn(*mut c_void, *mut c_void) -> isize;

struct ProcessInfoFns {
    ns_process_info_cls: *mut c_void,
    sel_process_info: *mut c_void,
    sel_low_power: *mut c_void,
    sel_thermal_state: *mut c_void,
    msg_id: ObjcMsgIdFn,
    msg_bool: ObjcMsgBoolFn,
    msg_long: ObjcMsgLongFn,
}
// SAFETY: Objective-C class pointers and selectors are process-global immutable singletons.
unsafe impl Send for ProcessInfoFns {}
unsafe impl Sync for ProcessInfoFns {}

fn process_info_fns() -> Option<&'static ProcessInfoFns> {
    static FNS: OnceLock<Option<ProcessInfoFns>> = OnceLock::new();
    FNS.get_or_init(|| {
        let foundation = unsafe {
            dlopen(
                c"/System/Library/Frameworks/Foundation.framework/Foundation".as_ptr(),
                RTLD_LAZY,
            )
        };
        let objc = unsafe { dlopen(c"/usr/lib/libobjc.A.dylib".as_ptr(), RTLD_LAZY) };
        if foundation.is_null() || objc.is_null() {
            return None;
        }
        let p_cls = unsafe { dlsym(objc, c"objc_getClass".as_ptr()) };
        let p_sel = unsafe { dlsym(objc, c"sel_registerName".as_ptr()) };
        let p_msg = unsafe { dlsym(objc, c"objc_msgSend".as_ptr()) };
        if p_cls.is_null() || p_sel.is_null() || p_msg.is_null() {
            return None;
        }
        let get_class = unsafe { std::mem::transmute::<*mut c_void, ObjcGetClassFn>(p_cls) };
        let sel_reg = unsafe { std::mem::transmute::<*mut c_void, ObjcRegisterSelFn>(p_sel) };
        let cls = unsafe { get_class(c"NSProcessInfo".as_ptr()) };
        if cls.is_null() {
            return None;
        }
        Some(unsafe {
            ProcessInfoFns {
                ns_process_info_cls: cls,
                sel_process_info: sel_reg(c"processInfo".as_ptr()),
                sel_low_power: sel_reg(c"isLowPowerModeEnabled".as_ptr()),
                sel_thermal_state: sel_reg(c"thermalState".as_ptr()),
                msg_id: std::mem::transmute::<*mut c_void, ObjcMsgIdFn>(p_msg),
                msg_bool: std::mem::transmute::<*mut c_void, ObjcMsgBoolFn>(p_msg),
                msg_long: std::mem::transmute::<*mut c_void, ObjcMsgLongFn>(p_msg),
            }
        })
    })
    .as_ref()
}

fn read_power_profile() -> Option<PowerProfile> {
    let mut low_power: Option<bool> = None;
    let mut thermal_state: Option<isize> = None;

    if let Some(fns) = process_info_fns() {
        let info = unsafe { (fns.msg_id)(fns.ns_process_info_cls, fns.sel_process_info) };
        if !info.is_null() {
            low_power = Some(unsafe { (fns.msg_bool)(info, fns.sel_low_power) });
            thermal_state = Some(unsafe { (fns.msg_long)(info, fns.sel_thermal_state) });
        }
    }

    let driver = if cfg!(target_arch = "aarch64") {
        Some("apple-pmgr".into())
    } else {
        Some("apple-power".into())
    };
    let platform_profile = low_power.map(|lpm| {
        if lpm {
            "low-power".into()
        } else {
            "automatic".into()
        }
    });
    let governor = match thermal_state {
        Some(1) => Some("thermal-fair".into()),
        Some(2) => Some("thermal-serious".into()),
        Some(3) => Some("thermal-critical".into()),
        _ => None,
    };
    let boost = low_power.map(|lpm| !lpm);

    let profile = PowerProfile {
        driver,
        governor,
        epp: None,
        platform_profile,
        boost,
    };
    (!profile.is_empty()).then_some(profile)
}

#[derive(Clone, Debug)]
struct DarwinProc {
    pid: u32,
    ppid: u32,
    pgid: u32,
    uid: u32,
    started: String,
    name: String,
    memory_bytes: u64,
    cpu_ticks: u64,
    cpu_usec: u64,
}

#[derive(Deserialize)]
struct OwnerRecord {
    pid: u32,
    start_ticks: String,
}

fn c_str_from_slice(bytes: &[u8]) -> String {
    let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
    String::from_utf8_lossy(&bytes[..end])
        .trim()
        .chars()
        .take(64)
        .collect()
}

fn read_darwin_processes(timebase: MachTimebaseInfo, clk_tck: u64) -> HashMap<u32, DarwinProc> {
    let size = unsafe { proc_listpids(PROC_ALL_PIDS, 0, ptr::null_mut(), 0) };
    if size <= 0 || size > 4 * 1024 * 1024 {
        return HashMap::new();
    }
    let capacity = (size as usize + 65536) / std::mem::size_of::<c_int>();
    let mut pids = vec![0 as c_int; capacity];
    let used = unsafe {
        proc_listpids(
            PROC_ALL_PIDS,
            0,
            pids.as_mut_ptr().cast::<c_void>(),
            (pids.len() * std::mem::size_of::<c_int>()) as c_int,
        )
    };
    if used <= 0 {
        return HashMap::new();
    }
    let count = (used as usize / std::mem::size_of::<c_int>()).min(pids.len());
    let numer = u128::from(timebase.numer.max(1));
    let denom = u128::from(timebase.denom.max(1));
    let clk = u128::from(clk_tck.max(1));

    let mut table = HashMap::with_capacity(count);
    let mut bsd = AlignedBuf::<136>::zeroed();
    let mut rusage = AlignedBuf::<296>::zeroed();
    let mut task = AlignedBuf::<96>::zeroed();

    for &raw_pid in &pids[..count] {
        if raw_pid <= 0 {
            continue;
        }
        let pid = raw_pid as u32;
        if table.contains_key(&pid) {
            continue;
        }
        let n = unsafe {
            proc_pidinfo(
                raw_pid,
                PROC_PIDTBSDINFO,
                0,
                bsd.0.as_mut_ptr().cast::<c_void>(),
                bsd.0.len() as c_int,
            )
        };
        if n != bsd.0.len() as c_int {
            continue;
        }
        let status = bsd.read_u32(4);
        let bsd_pid = bsd.read_u32(12);
        if status == SZOMB || bsd_pid != pid {
            continue;
        }
        let ppid = bsd.read_u32(16);
        let uid = bsd.read_u32(20);
        let pgid = bsd.read_u32(100);
        let start_sec = bsd.read_u64(120);
        let start_usec = bsd.read_u64(128);
        let started = start_sec
            .saturating_mul(1_000_000)
            .saturating_add(start_usec)
            .to_string();
        let mut name = c_str_from_slice(&bsd.0[64..96]);
        if name.is_empty() {
            name = c_str_from_slice(&bsd.0[48..64]);
        }

        let (memory_bytes, mach_time) = if unsafe {
            proc_pid_rusage(
                raw_pid,
                RUSAGE_INFO_V4,
                rusage.0.as_mut_ptr().cast::<c_void>(),
            )
        } == 0
        {
            let phys = rusage.read_u64(72);
            let res = rusage.read_u64(64);
            let user = rusage.read_u64(16);
            let sys = rusage.read_u64(24);
            (if phys > 0 { phys } else { res }, user.saturating_add(sys))
        } else if unsafe {
            proc_pidinfo(
                raw_pid,
                PROC_PIDTASKINFO,
                0,
                task.0.as_mut_ptr().cast::<c_void>(),
                task.0.len() as c_int,
            )
        } == task.0.len() as c_int
        {
            let res = task.read_u64(8);
            let user = task.read_u64(16);
            let sys = task.read_u64(24);
            (res, user.saturating_add(sys))
        } else {
            (0, 0)
        };

        let ns = (u128::from(mach_time) * numer) / denom;
        let cpu_usec = (ns / 1_000).min(u64::MAX as u128) as u64;
        let cpu_ticks = ((ns * clk) / 1_000_000_000).min(u64::MAX as u128) as u64;

        table.insert(
            pid,
            DarwinProc {
                pid,
                ppid,
                pgid,
                uid,
                started,
                name,
                memory_bytes,
                cpu_ticks,
                cpu_usec,
            },
        );
    }

    table
}

fn read_managed_owner_roots(kite_state_dir: &Path) -> Vec<(u32, String)> {
    let mut roots = Vec::new();
    if let Ok(entries) = fs::read_dir(kite_state_dir.join("harnesses")) {
        for entry in entries.flatten() {
            let state_file = entry.path().join("state.json");
            if let Ok(bytes) = fs::read(&state_file)
                && let Ok(owner) = serde_json::from_slice::<OwnerRecord>(&bytes)
                && owner.pid > 1
                && !owner.start_ticks.is_empty()
            {
                roots.push((owner.pid, owner.start_ticks));
            }
        }
    }
    if let Ok(entries) = fs::read_dir(kite_state_dir.join("codex")) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            if let Ok(bytes) = fs::read(&path)
                && let Ok(owner) = serde_json::from_slice::<OwnerRecord>(&bytes)
                && owner.pid > 1
                && !owner.start_ticks.is_empty()
            {
                roots.push((owner.pid, owner.start_ticks));
            }
        }
    }
    roots
}

fn collect_managed_pids(
    table: &HashMap<u32, DarwinProc>,
    uid: u32,
    roots: &[(u32, String)],
) -> HashSet<u32> {
    let mut managed = HashSet::new();
    let mut root_pgids = HashSet::new();
    for (pid, started) in roots {
        if let Some(p) = table.get(pid)
            && p.uid == uid
            && p.started == *started
        {
            managed.insert(*pid);
            if p.pgid == *pid {
                root_pgids.insert(*pid);
            }
        }
    }
    if managed.is_empty() {
        return managed;
    }
    let mut changed = true;
    while changed {
        changed = false;
        for p in table.values() {
            if p.uid != uid || managed.contains(&p.pid) {
                continue;
            }
            if managed.contains(&p.ppid) || root_pgids.contains(&p.pgid) {
                managed.insert(p.pid);
                changed = true;
            }
        }
    }
    managed
}

#[derive(Default)]
struct ManagedCpuTracker {
    prev_sample_usec: Option<u64>,
    prev_by_identity: HashMap<(u32, String), u64>,
    accumulated_usec: u64,
}

impl ManagedCpuTracker {
    /// Accumulate per-`(pid, started)` CPU deltas monotonically so exiting processes
    /// never subtract from remaining processes and newly adopted long-lived processes
    /// never inject historical lifetime CPU into the current interval.
    fn observe(&mut self, sampled_at_usec: u64, current: &[(u32, String, u64)]) -> u64 {
        let mut next = HashMap::with_capacity(current.len());
        if let Some(prev_sample_usec) = self.prev_sample_usec {
            for (pid, started, cpu_usec) in current {
                let key = (*pid, started.clone());
                if let Some(&prev_usec) = self.prev_by_identity.get(&key) {
                    self.accumulated_usec = self
                        .accumulated_usec
                        .saturating_add(cpu_usec.saturating_sub(prev_usec));
                } else if started
                    .parse::<u64>()
                    .is_ok_and(|born_usec| born_usec >= prev_sample_usec)
                {
                    // Short-lived child spawned after the prior sample: attribute its execution.
                    self.accumulated_usec = self.accumulated_usec.saturating_add(*cpu_usec);
                }
                next.insert(key, *cpu_usec);
            }
        } else {
            for (pid, started, cpu_usec) in current {
                next.insert((*pid, started.clone()), *cpu_usec);
            }
        }
        self.prev_by_identity = next;
        self.prev_sample_usec = Some(sampled_at_usec);
        self.accumulated_usec
    }
}

struct MachVmGuard {
    address: usize,
    size: usize,
}
impl Drop for MachVmGuard {
    fn drop(&mut self) {
        if self.address != 0 && self.size > 0 {
            unsafe { vm_deallocate(mach_task_self(), self.address, self.size) };
        }
    }
}

fn accumulate_cpu_ticks(
    prev: &mut Option<Vec<[u32; CPU_STATE_MAX]>>,
    acc: &mut [u64; CPU_STATE_MAX],
    current: Vec<[u32; CPU_STATE_MAX]>,
) -> (u64, u64) {
    match prev.as_deref() {
        Some(old) if old.len() == current.len() => {
            for (cur_core, old_core) in current.iter().zip(old.iter()) {
                for i in 0..CPU_STATE_MAX {
                    let delta = cur_core[i].wrapping_sub(old_core[i]) as u64;
                    acc[i] = acc[i].saturating_add(delta);
                }
            }
        }
        // Core count changed mid-run: preserve monotonic totals and re-baseline.
        Some(_) => {}
        None => {
            *acc = [0; CPU_STATE_MAX];
            for cur_core in &current {
                for i in 0..CPU_STATE_MAX {
                    acc[i] = acc[i].saturating_add(cur_core[i] as u64);
                }
            }
        }
    }
    *prev = Some(current);
    let total = acc
        .iter()
        .copied()
        .fold(0u64, |sum, value| sum.saturating_add(value));
    let idle = acc[2];
    (total, idle)
}

struct MacSamplerState {
    timebase: MachTimebaseInfo,
    clk_tck: u64,
    prev_cpu_ticks: Option<Vec<[u32; CPU_STATE_MAX]>>,
    acc_cpu_ticks: [u64; CPU_STATE_MAX],
    managed_cpu: ManagedCpuTracker,
    smc_keys: Option<Vec<(u32, SmcSensorKind)>>,
    ioreport: Option<Option<IoReportHandle>>,
}

impl MacSamplerState {
    fn new() -> Self {
        let mut timebase = MachTimebaseInfo::default();
        if unsafe { mach_timebase_info(&raw mut timebase) } != KERN_SUCCESS || timebase.denom == 0 {
            timebase = MachTimebaseInfo { numer: 1, denom: 1 };
        }
        let clk_tck = match unsafe { sysconf(SC_CLK_TCK) } {
            n if n > 0 => n as u64,
            _ => 100,
        };
        Self {
            timebase,
            clk_tck,
            prev_cpu_ticks: None,
            acc_cpu_ticks: [0; CPU_STATE_MAX],
            managed_cpu: ManagedCpuTracker::default(),
            smc_keys: None,
            ioreport: None,
        }
    }

    /// Read per-CPU tick counters via `host_processor_info(PROCESSOR_CPU_LOAD_INFO)` rather than
    /// `host_statistics(HOST_CPU_LOAD_INFO)`, which XNU rate-limits and caches globally (~1s) for
    /// non-platform binaries.
    fn read_cpu_ticks(&mut self, host_port: u32) -> std::io::Result<(u64, u64)> {
        let mut ncpu: u32 = 0;
        let mut info_ptr: *mut c_int = ptr::null_mut();
        let mut count: u32 = 0;
        let kr = unsafe {
            host_processor_info(
                host_port,
                PROCESSOR_CPU_LOAD_INFO,
                &raw mut ncpu,
                &raw mut info_ptr,
                &raw mut count,
            )
        };
        if kr != KERN_SUCCESS {
            return Err(std::io::Error::other(format!(
                "host_processor_info(PROCESSOR_CPU_LOAD_INFO) failed: {kr}"
            )));
        }
        let Some(byte_len) = (count as usize).checked_mul(std::mem::size_of::<c_int>()) else {
            return Err(std::io::Error::other(
                "host_processor_info(PROCESSOR_CPU_LOAD_INFO) returned invalid buffer size",
            ));
        };
        let _vm_guard = MachVmGuard {
            address: info_ptr as usize,
            size: byte_len,
        };
        let Some(expected) = (ncpu as usize).checked_mul(CPU_STATE_MAX) else {
            return Err(std::io::Error::other(
                "host_processor_info(PROCESSOR_CPU_LOAD_INFO) returned invalid core count",
            ));
        };
        if info_ptr.is_null() || ncpu == 0 || (count as usize) < expected {
            return Err(std::io::Error::other(
                "host_processor_info(PROCESSOR_CPU_LOAD_INFO) returned incomplete data",
            ));
        }
        let slice = unsafe { std::slice::from_raw_parts(info_ptr, expected) };
        let mut current = Vec::with_capacity(ncpu as usize);
        for chunk in slice.as_chunks::<CPU_STATE_MAX>().0 {
            current.push([
                chunk[0] as u32,
                chunk[1] as u32,
                chunk[2] as u32,
                chunk[3] as u32,
            ]);
        }
        Ok(accumulate_cpu_ticks(
            &mut self.prev_cpu_ticks,
            &mut self.acc_cpu_ticks,
            current,
        ))
    }

    fn smc_keys(&mut self) -> &[(u32, SmcSensorKind)] {
        self.smc_keys.get_or_insert_with(|| {
            open_smc()
                .map(|(_svc, conn)| discover_smc_keys(conn.0))
                .unwrap_or_default()
        })
    }

    fn sample_ioreport(&mut self) -> IoReportDelta {
        let slot = self.ioreport.get_or_insert_with(IoReportHandle::open);
        slot.as_mut()
            .map(IoReportHandle::sample)
            .unwrap_or_default()
    }
}

fn sampler() -> &'static Mutex<MacSamplerState> {
    static SAMPLER: OnceLock<Mutex<MacSamplerState>> = OnceLock::new();
    SAMPLER.get_or_init(|| Mutex::new(MacSamplerState::new()))
}

fn default_kite_state_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/var/empty"))
        .join(".local/state/kite")
}

/// Sample complete macOS host resources and operating telemetry in-process with zero subprocesses.
pub fn sample_host() -> std::io::Result<RawHostSample> {
    let mut state = sampler()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    sample_host_with_state(&mut state, &default_kite_state_dir())
}

fn sample_host_with_state(
    state: &mut MacSamplerState,
    kite_state_dir: &Path,
) -> std::io::Result<RawHostSample> {
    let memory_total_bytes = sysctl_u64("hw.memsize").ok_or_else(|| {
        std::io::Error::new(
            std::io::ErrorKind::NotFound,
            "sysctl hw.memsize unavailable",
        )
    })?;
    if memory_total_bytes == 0 {
        return Err(std::io::Error::other("sysctl hw.memsize returned 0"));
    }
    let page_size = sysctl_u64("hw.pagesize").unwrap_or(4096).max(4096);
    let cpu_cores = sysctl_u64("hw.physicalcpu")
        .or_else(|| sysctl_u64("hw.ncpu"))
        .unwrap_or(1)
        .clamp(1, u32::MAX as u64) as u32;
    let cpu_threads = sysctl_u64("hw.logicalcpu")
        .unwrap_or(cpu_cores as u64)
        .max(cpu_cores as u64)
        .min(u32::MAX as u64) as u32;

    let host_port = MachHostPort::acquire();
    let (cpu_total_ticks, cpu_idle_ticks) = state.read_cpu_ticks(host_port.0)?;

    let mut vm_buf = AlignedBuf::<248>::zeroed();
    let mut vm_count = HOST_VM_INFO64_COUNT;
    let kr_vm = unsafe {
        host_statistics64(
            host_port.0,
            HOST_VM_INFO64,
            vm_buf.0.as_mut_ptr().cast::<c_void>(),
            &raw mut vm_count,
        )
    };
    if kr_vm != KERN_SUCCESS {
        return Err(std::io::Error::other(format!(
            "host_statistics64(HOST_VM_INFO64) failed: {kr_vm}"
        )));
    }
    let wire_pages = vm_buf.read_u32(12) as u64;
    let purgeable_pages = vm_buf.read_u32(88) as u64;
    let compressor_pages = vm_buf.read_u32(128) as u64;
    let internal_pages = vm_buf.read_u32(140) as u64;
    let memory_available_bytes = compute_macos_available_bytes(
        memory_total_bytes,
        page_size,
        internal_pages,
        purgeable_pages,
        wire_pages,
        compressor_pages,
    );

    let load_average = read_load_average();
    let (swap_total_bytes, swap_used_bytes) = read_swap_usage();
    let (memory_pressure_some, memory_pressure_full) = map_macos_pressure_level(
        sysctl_i32("kern.memorystatus_vm_pressure_level"),
        sysctl_i32("vm.memory_pressure"),
    );

    let sampled_at_ms = now_ms();
    let sampled_at_usec = sampled_at_ms.saturating_mul(1_000);
    let proc_table = read_darwin_processes(state.timebase, state.clk_tck);
    let uid = unsafe { getuid() };
    let roots = read_managed_owner_roots(kite_state_dir);
    let managed_pids = collect_managed_pids(&proc_table, uid, &roots);

    let mut agent_current_bytes = 0u64;
    let mut managed_cpu_rows = Vec::with_capacity(managed_pids.len());
    for pid in &managed_pids {
        if let Some(p) = proc_table.get(pid) {
            agent_current_bytes = agent_current_bytes.saturating_add(p.memory_bytes);
            managed_cpu_rows.push((p.pid, p.started.clone(), p.cpu_usec));
        }
    }
    let agent_cpu_usage_usec = state
        .managed_cpu
        .observe(sampled_at_usec, &managed_cpu_rows);
    let agent_process_count = managed_pids.len().min(u32::MAX as usize) as u32;

    let mut ranked: Vec<&DarwinProc> = proc_table.values().filter(|p| p.memory_bytes > 0).collect();
    ranked.sort_unstable_by(|a, b| {
        b.memory_bytes
            .cmp(&a.memory_bytes)
            .then_with(|| a.pid.cmp(&b.pid))
    });
    let processes: Vec<RawProcessSample> = ranked
        .into_iter()
        .take(MAX_TOP_PROCESSES)
        .map(|p| RawProcessSample {
            pid: p.pid,
            name: p.name.clone(),
            started: p.started.clone(),
            cpu_ticks: p.cpu_ticks,
            memory_bytes: p.memory_bytes,
            managed: managed_pids.contains(&p.pid),
        })
        .collect();

    let (mut thermal, smc_system_power_w) = read_smc_thermal(state.smc_keys());
    fill_iohid_thermal_fallback(&mut thermal);

    let ior = state.sample_ioreport();
    thermal.package_power_watts = ior.package_power_watts.or(smc_system_power_w);

    let mut gpu = read_ioaccelerator_gpu();
    if let Some(ref mut g) = gpu {
        g.temperature_c = thermal.gpu_temp_c;
        g.power_watts = ior.gpu_power_watts;
        g.clock_mhz = ior.gpu_freq_mhz;
    }

    let power_profile = read_power_profile();

    Ok(RawHostSample {
        sampled_at_ms,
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
        agent_reclaimable_bytes: 0,
        agent_reserved_bytes: 0,
        agent_effective_limit_bytes: 0,
        agent_cpu_usage_usec,
        agent_process_count,
        agent_oom_kills: 0,
        budget_supported: false,
        enforced: false,
        uncontained_owners: 0,
        processes,
        power_profile,
        cpu_freq_mhz: ior.cpu_freq_mhz,
        gpu,
        thermal,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn computes_macos_available_memory_bounded_by_total() {
        let page = 16384u64;
        let total = 16 * 1024 * 1024 * 1024u64;
        // internal=500000, purgeable=20000 => app=480000; wire=80000; comp=10000 => used=570000 pages
        let avail = compute_macos_available_bytes(total, page, 500_000, 20_000, 80_000, 10_000);
        assert_eq!(avail, total - 570_000 * page);

        // Purgeable exceeding internal saturates safely; excessive used saturates to 0.
        assert_eq!(
            compute_macos_available_bytes(total, page, 100, 500, 0, 0),
            total
        );
        assert_eq!(
            compute_macos_available_bytes(total, page, 2_000_000, 0, 0, 0),
            0
        );
    }

    #[test]
    fn maps_macos_vm_pressure_levels_to_stall_thresholds() {
        assert_eq!(map_macos_pressure_level(Some(1), Some(0)), (0.0, 0.0));
        assert_eq!(map_macos_pressure_level(Some(2), Some(0)), (15.0, 0.0));
        assert_eq!(map_macos_pressure_level(Some(4), Some(1)), (100.0, 100.0));
        assert_eq!(map_macos_pressure_level(None, Some(1)), (15.0, 0.0));
        assert_eq!(map_macos_pressure_level(None, Some(0)), (0.0, 0.0));
    }

    #[test]
    fn parses_pmgr_tables_in_both_hz_and_khz() {
        let mut hz_bytes = Vec::new();
        for f in [0u32, 600_000_000, 1_578_000_000] {
            hz_bytes.extend_from_slice(&f.to_le_bytes());
            hz_bytes.extend_from_slice(&0u32.to_le_bytes());
        }
        assert_eq!(parse_pmgr_mhz_table(&hz_bytes), vec![600, 1578]);

        let mut khz_bytes = Vec::new();
        for f in [900_000u32, 2_892_000, 4_464_000] {
            khz_bytes.extend_from_slice(&f.to_le_bytes());
            khz_bytes.extend_from_slice(&0u32.to_le_bytes());
        }
        assert_eq!(parse_pmgr_mhz_table(&khz_bytes), vec![900, 2892, 4464]);
    }

    #[test]
    fn classifies_smc_keys_and_converts_energy_units() {
        assert_eq!(classify_smc_key("Te05"), Some(SmcSensorKind::CpuE));
        assert_eq!(classify_smc_key("Tp02"), Some(SmcSensorKind::CpuP));
        assert_eq!(classify_smc_key("TC0P"), Some(SmcSensorKind::CpuGeneric));
        assert_eq!(classify_smc_key("Tg0C"), Some(SmcSensorKind::Gpu));
        assert_eq!(classify_smc_key("TH0a"), Some(SmcSensorKind::Storage));
        assert_eq!(classify_smc_key("TW0P"), Some(SmcSensorKind::Wifi));
        assert_eq!(classify_smc_key("PSTR"), Some(SmcSensorKind::SystemPower));
        assert_eq!(classify_smc_key("Ts0P"), None);

        assert!((energy_to_joules(1_000_000_000, "nJ").unwrap() - 1.0).abs() < 1e-9);
        assert!((energy_to_joules(1_000_000, "uJ").unwrap() - 1.0).abs() < 1e-9);
        assert!((energy_to_joules(1_000, "mJ").unwrap() - 1.0).abs() < 1e-9);
        assert!((energy_to_joules(2, "J").unwrap() - 2.0).abs() < 1e-9);
        assert!(energy_to_joules(10, "W").is_none());
    }

    #[test]
    fn attributes_managed_agent_descendants_and_rejects_pid_reuse() {
        let mut table = HashMap::new();
        let mk = |pid, ppid, pgid, uid, started: &str| DarwinProc {
            pid,
            ppid,
            pgid,
            uid,
            started: started.into(),
            name: format!("p{pid}"),
            memory_bytes: 100,
            cpu_ticks: 10,
            cpu_usec: 1000,
        };
        table.insert(10, mk(10, 1, 10, 501, "1000"));
        table.insert(11, mk(11, 10, 10, 501, "1001"));
        table.insert(12, mk(12, 11, 10, 501, "1002"));
        // Orphaned child still in owner's process group
        table.insert(13, mk(13, 1, 10, 501, "1003"));
        // Reused PID with mismatched start_ticks
        table.insert(20, mk(20, 1, 20, 501, "9999"));
        // Unrelated user process
        table.insert(30, mk(30, 1, 30, 501, "1005"));
        // Different UID
        table.insert(40, mk(40, 10, 10, 0, "1006"));

        let roots = vec![(10, "1000".into()), (20, "2000".into())];
        let managed = collect_managed_pids(&table, 501, &roots);
        assert_eq!(managed, HashSet::from([10, 11, 12, 13]));
    }

    #[test]
    fn managed_cpu_tracker_preserves_monotonic_deltas_across_exit_join_and_pid_reuse() {
        let mut tracker = ManagedCpuTracker::default();
        // Sample 1 @ t=10_000_000us: A (10s CPU) and B (4s CPU) establish baseline without historical spike.
        let s1 = tracker.observe(
            10_000_000,
            &[
                (100, "1000000".into(), 10_000_000),
                (200, "2000000".into(), 4_000_000),
            ],
        );
        assert_eq!(s1, 0);

        // Sample 2 @ t=13_000_000us: A gained +3s, B exited (must NOT subtract B's 4s!).
        let s2 = tracker.observe(13_000_000, &[(100, "1000000".into(), 13_000_000)]);
        assert_eq!(s2, 3_000_000);

        // Sample 3 @ t=16_000_000us:
        // - A gained +1s
        // - PID 200 reused by brand-new child born at 14_000_000us (>= prev_sample 13_000_000us) with 500ms CPU -> counted!
        // - PID 300 is a pre-existing process born at 5_000_000us (< prev_sample) newly adopted with 20s historical CPU -> baselined only!
        let s3 = tracker.observe(
            16_000_000,
            &[
                (100, "1000000".into(), 14_000_000),
                (200, "14000000".into(), 500_000),
                (300, "5000000".into(), 20_000_000),
            ],
        );
        assert_eq!(s3 - s2, 1_500_000);

        // Sample 4 @ t=19_000_000us: PID 300's subsequent +2s delta is attributed cleanly.
        let s4 = tracker.observe(
            19_000_000,
            &[
                (100, "1000000".into(), 14_000_000),
                (200, "14000000".into(), 500_000),
                (300, "5000000".into(), 22_000_000),
            ],
        );
        assert_eq!(s4 - s3, 2_000_000);
    }

    #[test]
    fn samples_real_macos_host_fast_and_complete() {
        let mut state = MacSamplerState::new();
        let dir = tempfile::tempdir().unwrap();
        let first = sample_host_with_state(&mut state, dir.path()).unwrap();
        assert!(first.memory_total_bytes > 0);
        assert!(first.memory_available_bytes <= first.memory_total_bytes);
        assert!(first.cpu_cores >= 1);
        assert!(first.cpu_threads >= first.cpu_cores);
        assert!(first.sampled_at_ms > 0);
        assert!(!first.budget_supported);
        assert!(!first.enforced);
        assert_eq!(first.agent_effective_limit_bytes, 0);
        assert!(!first.processes.is_empty());

        std::thread::sleep(Duration::from_millis(80));
        let started = Instant::now();
        let second = sample_host_with_state(&mut state, dir.path()).unwrap();
        let elapsed = started.elapsed();
        assert!(
            elapsed < Duration::from_millis(250),
            "macOS sample took {elapsed:?}"
        );
        assert!(second.cpu_total_ticks > first.cpu_total_ticks);
        assert!(second.power_profile.is_some());

        // Rapid bursts must not trigger XNU host_statistics rate-limit caching on CPU counters.
        let host_port = MachHostPort::acquire();
        let mut last = (second.cpu_total_ticks, second.cpu_idle_ticks);
        for _ in 0..15 {
            last = state.read_cpu_ticks(host_port.0).unwrap();
        }
        std::thread::sleep(Duration::from_millis(80));
        let after_burst = state.read_cpu_ticks(host_port.0).unwrap();
        assert!(
            after_burst.0 > last.0,
            "CPU tick counter stalled after burst: before={} after={}",
            last.0,
            after_burst.0
        );
    }

    #[test]
    fn accumulates_per_core_cpu_ticks_across_wraps_and_core_count_changes() {
        let mut prev = None;
        let mut acc = [0u64; CPU_STATE_MAX];

        let (t1, i1) = accumulate_cpu_ticks(
            &mut prev,
            &mut acc,
            vec![[u32::MAX - 5, 10, 100, 0], [20, 30, 200, 1]],
        );
        assert_eq!(i1, 300);
        assert_eq!(t1, (u32::MAX - 5) as u64 + 10 + 100 + 20 + 30 + 200 + 1);

        // Core 0 user ticks wrap past u32::MAX (+16 ticks), core 1 advances normally (+10 idle).
        let (t2, i2) = accumulate_cpu_ticks(
            &mut prev,
            &mut acc,
            vec![[10, 12, 105, 0], [25, 30, 210, 1]],
        );
        assert_eq!(i2 - i1, 15);
        assert_eq!(t2 - t1, 16 + 2 + 5 + 5 + 10);

        // Hypothetical core-count change re-baselines without decreasing accumulated totals.
        let (t3, i3) = accumulate_cpu_ticks(&mut prev, &mut acc, vec![[5, 5, 50, 0]]);
        assert_eq!((t3, i3), (t2, i2));

        let (t4, i4) = accumulate_cpu_ticks(&mut prev, &mut acc, vec![[7, 6, 58, 0]]);
        assert_eq!(i4 - i3, 8);
        assert_eq!(t4 - t3, 11);
    }
}
