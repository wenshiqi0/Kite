#!/usr/bin/env python3
"""Build a read-only Mac DMG with native checks and a verifiable CI payload."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import platform
import re
import shutil
import stat
import subprocess
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
PREFIX = "Kite-macos-arm64/"
DISTRIBUTION_EXTENSION = ".dmg"


def require(value, message):
    if not value:
        raise RuntimeError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def verify_payload(archive, version, commit, version_code):
    with zipfile.ZipFile(archive) as bundle:
        names = bundle.namelist()
        require(len(names) == len(set(names)) and bundle.testzip() is None, "Invalid Mac ZIP")
        require(all(name.startswith(PREFIX) and ".." not in PurePosixPath(name).parts for name in names), "Unsafe Mac ZIP path")
        manifest = json.loads(bundle.read(PREFIX + "build-manifest.json"))
        require(manifest["version"] == version and manifest["source_commit"] == commit and manifest["version_code"] == version_code
                and manifest["dirty"] is False and manifest["target"] == "macos-arm64"
                and manifest["built_on"] == "macos" and manifest["requires_local_signing"] is True
                and manifest["notarized"] is False, "Mac package provenance does not match")
        files = manifest["sha256"]
        required = {"Kite.app/Contents/MacOS/Kite", "Kite.app/Contents/Info.plist", "Install Kite.command",
                    "scripts/install-release.sh", "scripts/sign-app.sh", "scripts/install.sh",
                    "scripts/install-keychain-helper.sh", "scripts/keychain-helper.swift", "scripts/configure-signing.sh"}
        require(required <= files.keys(), "Mac installation files are incomplete")
        require(set(names) == {PREFIX + "build-manifest.json"} | {PREFIX + name for name in files}, "Unverified Mac ZIP files")
        for name, checksum in files.items():
            path = PurePosixPath(name)
            require(not path.is_absolute() and ".." not in path.parts, "Unsafe Mac file path")
            require(digest(bundle.read(PREFIX + name)) == checksum, "Mac file checksum mismatch")
            mode = bundle.getinfo(PREFIX + name).external_attr >> 16
            require(stat.S_ISREG(mode), "Mac package must contain regular files")
        require(bundle.getinfo(PREFIX + "Install Kite.command").external_attr >> 16 & 0o111, "Mac installer must be executable")
        info = plistlib.loads(bundle.read(PREFIX + "Kite.app/Contents/Info.plist"))
        require(info["CFBundleIdentifier"] == "io.github.wenshiqi0.kite.mac"
                and info["CFBundleShortVersionString"] == version and str(info["CFBundleVersion"]) == str(version_code) and info["LSUIElement"] is True,
                "Mac application version or menu bar configuration does not match")
    return manifest


@contextmanager
def mounted_disk_image(image):
    require(platform.system() == "Darwin", "Native disk image validation requires macOS")
    subprocess.run(["hdiutil", "verify", str(image)], check=True, capture_output=True, timeout=180)
    with tempfile.TemporaryDirectory(prefix="kite-dmg-mount-") as temporary:
        mount = Path(temporary).resolve() / "volume"
        mount.mkdir()
        attached = False
        try:
            result = subprocess.run(["hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-plist",
                                     "-mountpoint", str(mount), str(image)], check=True, capture_output=True, timeout=180)
            attached = True
            info = plistlib.loads(result.stdout)
            require(any(entity.get("mount-point") and Path(entity["mount-point"]).resolve() == mount
                        for entity in info["system-entities"]), "DMG mounted at an unexpected location")
            require(os.statvfs(mount).f_flag & os.ST_RDONLY, "DMG must be mounted read-only")
            yield mount
        finally:
            if attached:
                subprocess.run(["hdiutil", "detach", str(mount)], check=True, capture_output=True, timeout=60)


def verify_mounted_payload(mount, payload):
    with zipfile.ZipFile(payload) as bundle:
        expected_manifest = bundle.read(PREFIX + "build-manifest.json")
        require((mount / "build-manifest.json").read_bytes() == expected_manifest, "DMG payload manifest mismatch")
        manifest = json.loads(expected_manifest)
        expected = set(manifest["sha256"]) | {"build-manifest.json"}
        filesystem_metadata = {".fseventsd", ".Trashes", ".Spotlight-V100", ".TemporaryItems", ".DS_Store",
                               ".HFS+ Private Directory Data\r", ".journal", ".journal_info_block"}
        actual = set()
        for path in mount.rglob("*"):
            relative = path.relative_to(mount)
            if relative.parts[0] in filesystem_metadata:
                continue
            require(not path.is_symlink(), "Unexpected DMG payload symlink")
            if path.is_file():
                actual.add(relative.as_posix())
        require(actual == expected, "DMG contains missing or unverified payload files")
        for name, checksum in manifest["sha256"].items():
            require(digest((mount / name).read_bytes()) == checksum, "DMG file checksum mismatch")
        require((mount / "Install Kite.command").stat().st_mode & 0o111, "DMG installer must be executable")


def verify(archive, version, commit, version_code):
    require(archive.suffix == DISTRIBUTION_EXTENSION, "Mac releases require a DMG")
    receipt = json.loads(archive.with_suffix(".dmg.manifest.json").read_text())
    image_hash = digest(archive.read_bytes())
    require(receipt["asset"] == archive.name and receipt["sha256"] == image_hash and receipt["bytes"] == archive.stat().st_size,
            "DMG checksum or size mismatch")
    require(receipt["version"] == version and receipt["version_code"] == version_code and receipt["source_commit"] == commit
            and receipt["format"] == "UDZO" and receipt["mount_validation"] == "passed" and receipt["read_only"] is True,
            "DMG validation receipt does not match this source")
    payload_name = f"kite-{version}-macos-arm64.payload.zip"
    require(receipt["payload"] == payload_name, "Unexpected DMG verification payload")
    payload = archive.parent / payload_name
    require(digest(payload.read_bytes()) == receipt["payload_sha256"], "DMG verification payload checksum mismatch")
    verify_payload(payload, version, commit, version_code)
    with zipfile.ZipFile(payload) as bundle:
        require(digest(bundle.read(PREFIX + "build-manifest.json")) == receipt["payload_manifest_sha256"], "DMG manifest digest mismatch")
    with archive.open("rb") as image:
        require(archive.stat().st_size >= 512, "Invalid UDIF disk image")
        image.seek(-512, 2)
        require(image.read(4) == b"koly", "Invalid UDIF disk image trailer")
    if platform.system() == "Darwin":
        with mounted_disk_image(archive) as mount:
            verify_mounted_payload(mount, payload)
    return {"asset": archive.name, "bytes": archive.stat().st_size, "sha256": image_hash,
            "target": "macos-arm64", "format": "dmg", "mountValidation": "passed",
            "payloadManifestSha256": receipt["payload_manifest_sha256"], "requiresLocalSigning": True, "notarized": False}


def package(app, output, version, commit, version_code):
    require(re.fullmatch(r"\d+\.\d+\.\d+(?:-alpha\.[1-9]\d*)?", version), "Invalid Mac version")
    require(re.fullmatch(r"[0-9a-f]{40}", commit), "Invalid source commit")
    architectures = subprocess.check_output(["lipo", "-archs", str(app / "Contents/MacOS/Kite")], text=True).split()
    require(architectures == ["arm64"], "Mac release requires an arm64 application")
    require(subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip() == commit, "Wrong source checkout")
    require(not subprocess.check_output(["git", "status", "--porcelain"], cwd=ROOT, text=True).strip(), "Commit source before packaging")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="kite-mac-package-") as temporary:
        stage = Path(temporary) / PREFIX.rstrip("/")
        stage.mkdir()
        subprocess.run(["ditto", str(app), str(stage / "Kite.app")], check=True)
        info_path = stage / "Kite.app/Contents/Info.plist"
        info = plistlib.loads(info_path.read_bytes())
        require(info["CFBundleShortVersionString"] == version and str(info["CFBundleVersion"]) == str(version_code), "Build the Mac app with the release version")
        scripts = stage / "scripts"
        scripts.mkdir()
        for name in ["install-release.sh", "sign-app.sh", "install.sh", "install-keychain-helper.sh", "keychain-helper.swift", "configure-signing.sh"]:
            shutil.copy2(ROOT / "macos/scripts" / name, scripts / name)
        launcher = stage / "Install Kite.command"
        launcher.write_text('#!/bin/sh\nset -eu\nPACKAGE_DIR=$(cd "$(dirname "$0")" && pwd)\n"$PACKAGE_DIR/scripts/install-release.sh"\n')
        launcher.chmod(0o755)
        (stage / "README.txt").write_text(
            f"Kite {version} — macOS 14+, Apple Silicon\n\n"
            "Mount the DMG, quit the installed Kite, then open Install Kite.command. Click the Kite icon at the top of the screen to open your sessions.\n"
            "Installation reuses this Mac's pinned signing certificate and Keychain helper. Existing SSH keys, hosts and trust records remain on this Mac.\n"
            "This package is not Developer ID signed or notarized. macOS may require allowing the installer in System Settings > Privacy & Security.\n\n"
            "First setup only: create or choose a persistent Code Signing certificate in Keychain Access, then run scripts/configure-signing.sh <certificate-SHA-1>.\n"
            "The first Keychain helper setup requires Apple's Command Line Tools (xcode-select --install). Updates with an existing helper do not compile it again.\n"
            "Approve the fixed helper's Keychain authorization when macOS requests it. Private keys are not exported or uploaded.\n"
            "Do not drag or open the ad hoc signed Kite.app directly: use the installation command so identity access uses the existing certificate.\n"
        )
        files = {path.relative_to(stage).as_posix(): digest(path.read_bytes()) for path in sorted(stage.rglob("*")) if path.is_file()}
        manifest = {"version": version, "version_code": version_code, "source_commit": commit, "dirty": False,
                    "target": "macos-arm64", "built_on": "macos", "requires_local_signing": True, "notarized": False, "sha256": files}
        (stage / "build-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
        archive = output / f"kite-{version}-macos-arm64.dmg"
        payload = output / f"kite-{version}-macos-arm64.payload.zip"
        require(not archive.exists() and not payload.exists(), "Mac release package already exists")
        with zipfile.ZipFile(payload, "x", compression=zipfile.ZIP_DEFLATED) as bundle:
            for path in sorted(stage.rglob("*")):
                require(not path.is_symlink(), "Unexpected Mac bundle symlink")
                if path.is_file():
                    bundle.write(path, PREFIX + path.relative_to(stage).as_posix())
        verify_payload(payload, version, commit, version_code)
        subprocess.run(["hdiutil", "create", "-srcfolder", str(stage), "-volname", f"Kite {version}", "-fs", "HFS+",
                        "-format", "UDZO", "-imagekey", "zlib-level=9", str(archive)], check=True, capture_output=True, timeout=300)
        with mounted_disk_image(archive) as mount:
            verify_mounted_payload(mount, payload)
        receipt = {"asset": archive.name, "version": version, "version_code": version_code, "source_commit": commit,
                   "sha256": digest(archive.read_bytes()), "bytes": archive.stat().st_size, "format": "UDZO",
                   "mount_validation": "passed", "read_only": True, "payload": payload.name,
                   "payload_sha256": digest(payload.read_bytes()), "payload_manifest_sha256": digest((stage / "build-manifest.json").read_bytes())}
        archive.with_suffix(".dmg.manifest.json").write_text(json.dumps(receipt, indent=2) + "\n")
        metadata = verify(archive, version, commit, version_code)
        archive.with_suffix(".dmg.sha256").write_text(f"{metadata['sha256']}  {archive.name}\n")
        return metadata


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify", type=Path)
    parser.add_argument("--app", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--version", required=True)
    parser.add_argument("--commit", required=True)
    parser.add_argument("--version-code", type=int, required=True)
    args = parser.parse_args()
    if args.verify:
        result = verify(args.verify, args.version, args.commit, args.version_code)
    else:
        require(args.app and args.output and args.version_code, "App, output and version code are required")
        result = package(args.app, args.output, args.version, args.commit, args.version_code)
    print(json.dumps(result))


if __name__ == "__main__":
    main()
