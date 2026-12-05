//! Pinned runtime prerequisites (Bun >= 1.3.14 and Herdr >= 0.9.5) verified by SHA-256.

use crate::{
    Result, SetupError, atomic_symlink, atomic_write, extract_zip_single_file, find_in_path,
    http_get_bytes, run_cmd, verify_sha256,
};
use std::path::{Path, PathBuf};

pub const PINNED_BUN_VERSION: &str = "1.3.14";
pub const PINNED_BUN_X64_SHA256: &str =
    "951ee2aee855f08595aeec6225226a298d3fea83a3dcd6465c09cbccdf7e848f";

pub const PINNED_HERDR_VERSION: &str = "0.9.5";
pub const PINNED_HERDR_X64_SHA256: &str =
    "14d9e8bc8b4a9e0118d77c32266f76d461f09b40342eb23752960bd89f59929d";

pub fn parse_semver(raw: &str) -> Option<(u32, u32, u32)> {
    let token = raw.split_whitespace().find(|part| {
        part.chars()
            .next()
            .is_some_and(|c| c.is_ascii_digit() || c == 'v')
    })?;
    let clean = token.trim_start_matches('v').split('-').next()?;
    let mut nums = clean.split('.');
    let major = nums.next()?.parse().ok()?;
    let minor = nums.next()?.parse().ok()?;
    let patch = nums.next().unwrap_or("0").parse().ok()?;
    Some((major, minor, patch))
}

pub fn ensure_bun(home: &Path, force_install: bool) -> Result<(PathBuf, String, bool)> {
    let candidates = [home.join(".bun/bin"), home.join(".local/bin")];
    if !force_install
        && let Some(existing) = find_in_path("bun", &candidates)
        && let Ok(out) = run_cmd(&existing.to_string_lossy(), &["--version"], &[], None)
    {
        let ver = out.stdout_str().trim().to_string();
        if parse_semver(&ver).is_some_and(|v| v >= (1, 3, 14)) {
            return Ok((existing, ver, false));
        }
    }

    if std::env::consts::ARCH != "x86_64" || std::env::consts::OS != "linux" {
        return Err(SetupError::Config(format!(
            "automatic Bun bootstrap currently pins linux-x86_64; install Bun >= {PINNED_BUN_VERSION} manually on {}-{}",
            std::env::consts::OS,
            std::env::consts::ARCH
        )));
    }

    let url = format!(
        "https://github.com/oven-sh/bun/releases/download/bun-v{PINNED_BUN_VERSION}/bun-linux-x64.zip"
    );
    eprintln!("==> Downloading Bun v{PINNED_BUN_VERSION} ({url})...");
    let zip_bytes = http_get_bytes(&url, None)?;
    verify_sha256("bun-linux-x64.zip", &zip_bytes, PINNED_BUN_X64_SHA256)?;
    let bun_bytes = extract_zip_single_file(&zip_bytes, "bun-linux-x64/bun")?;

    let target = home.join(".bun/bin/bun");
    atomic_write(&target, &bun_bytes, 0o755)?;
    let local_link = home.join(".local/bin/bun");
    if !local_link.exists() {
        let _ = atomic_symlink(&local_link, &target);
    }
    let out = run_cmd(&target.to_string_lossy(), &["--version"], &[], None)?;
    Ok((target, out.stdout_str().trim().to_string(), true))
}

pub fn ensure_herdr(home: &Path, force_install: bool) -> Result<(PathBuf, String, bool)> {
    let candidates = [home.join(".local/bin")];
    if !force_install
        && let Some(existing) = find_in_path("herdr", &candidates)
        && let Ok(bridge) = run_cmd(
            &existing.to_string_lossy(),
            &["remote-api-bridge", "--check"],
            &[],
            None,
        )
        && bridge.stdout_str().contains("herdr-api-bridge-v1")
    {
        let ver = run_cmd(&existing.to_string_lossy(), &["--version"], &[], None)
            .map(|o| o.stdout_str().trim().to_string())
            .unwrap_or_else(|_| "installed".into());
        return Ok((existing, ver, false));
    }

    if std::env::consts::ARCH != "x86_64" || std::env::consts::OS != "linux" {
        return Err(SetupError::Config(format!(
            "automatic Herdr bootstrap currently pins linux-x86_64; install Herdr >= {PINNED_HERDR_VERSION} manually on {}-{}",
            std::env::consts::OS,
            std::env::consts::ARCH
        )));
    }

    let url = format!(
        "https://github.com/herdrdev/herdr/releases/download/v{PINNED_HERDR_VERSION}/herdr-linux-x86_64"
    );
    eprintln!("==> Downloading Herdr v{PINNED_HERDR_VERSION} ({url})...");
    let bytes = http_get_bytes(&url, None)?;
    verify_sha256("herdr-linux-x86_64", &bytes, PINNED_HERDR_X64_SHA256)?;

    let target = home.join(".local/bin/herdr");
    atomic_write(&target, &bytes, 0o755)?;
    let bridge = run_cmd(
        &target.to_string_lossy(),
        &["remote-api-bridge", "--check"],
        &[],
        None,
    )?;
    if !bridge.stdout_str().contains("herdr-api-bridge-v1") {
        return Err(SetupError::Config(
            "installed Herdr did not report herdr-api-bridge-v1".into(),
        ));
    }
    let ver = run_cmd(&target.to_string_lossy(), &["--version"], &[], None)
        .map(|o| o.stdout_str().trim().to_string())
        .unwrap_or_else(|_| PINNED_HERDR_VERSION.into());
    Ok((target, ver, true))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_semver_variants() {
        assert_eq!(parse_semver("1.3.14"), Some((1, 3, 14)));
        assert_eq!(parse_semver("herdr v0.9.5"), Some((0, 9, 5)));
        assert_eq!(parse_semver("v1.4.0-canary.1"), Some((1, 4, 0)));
        assert!(parse_semver("1.3.14").unwrap() >= (1, 3, 14));
        assert!(parse_semver("1.3.13").unwrap() < (1, 3, 14));
    }
}
