#!/usr/bin/env python3
"""Package the native Mac client; verify the same ZIP on the Linux publisher."""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import stat
import subprocess
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
PREFIX = "Kite-macos-arm64/"


def require(value, message):
    if not value:
        raise RuntimeError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def verify(archive, version, commit, version_code):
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
    return {"asset": archive.name, "bytes": archive.stat().st_size, "sha256": digest(archive.read_bytes()),
            "target": "macos-arm64", "requiresLocalSigning": True, "notarized": False}


def package(app, output, version, commit, version_code):
    require(re.fullmatch(r"\d+\.\d+\.\d+(?:-alpha\.[1-9]\d*)?", version), "Invalid Mac version")
    require(re.fullmatch(r"[0-9a-f]{40}", commit), "Invalid source commit")
    require(subprocess.check_output(["uname", "-m"], text=True).strip() == "arm64", "Mac release requires an arm64 runner")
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
            "Quit the installed Kite, then open Install Kite.command. Kite runs from the menu bar.\n"
            "Installation reuses this Mac's pinned signing certificate and Keychain helper. Existing SSH keys, hosts and trust records remain on this Mac.\n"
            "This package is not Developer ID signed or notarized. macOS may require allowing the installer in System Settings > Privacy & Security.\n\n"
            "First setup only: create or choose a persistent Code Signing certificate in Keychain Access, then run scripts/configure-signing.sh <certificate-SHA-1>.\n"
            "The first Keychain helper setup requires Apple's Command Line Tools (xcode-select --install). Updates with an existing helper do not compile it again.\n"
            "Approve the fixed helper's Keychain authorization when macOS requests it. Private keys are not exported or uploaded.\n"
            "Do not open the archive's ad hoc signed Kite.app directly: install it with the command above so identity access uses the existing certificate.\n"
        )
        files = {path.relative_to(stage).as_posix(): digest(path.read_bytes()) for path in sorted(stage.rglob("*")) if path.is_file()}
        manifest = {"version": version, "version_code": version_code, "source_commit": commit, "dirty": False,
                    "target": "macos-arm64", "built_on": "macos", "requires_local_signing": True, "notarized": False, "sha256": files}
        (stage / "build-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
        archive = output / f"kite-{version}-macos-arm64.zip"
        require(not archive.exists(), "Mac release archive already exists")
        with zipfile.ZipFile(archive, "x", compression=zipfile.ZIP_DEFLATED) as bundle:
            for path in sorted(stage.rglob("*")):
                require(not path.is_symlink(), "Unexpected Mac bundle symlink")
                if path.is_file():
                    bundle.write(path, PREFIX + path.relative_to(stage).as_posix())
        metadata = verify(archive, version, commit, version_code)
        archive.with_suffix(".zip.sha256").write_text(f"{metadata['sha256']}  {archive.name}\n")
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
