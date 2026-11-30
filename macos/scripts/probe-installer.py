#!/usr/bin/env python3
"""Run the install/signing protocol fixture without compiling the client Core."""
import importlib.util
from pathlib import Path
import plistlib
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def main():
    properties = dict(line.split('=', 1) for line in (ROOT / 'android/version.properties').read_text().splitlines())
    spec = importlib.util.spec_from_file_location('macos_package_probe', ROOT / 'macos/scripts/package-release.py')
    packager = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(packager)
    with tempfile.TemporaryDirectory(prefix='kite-installer-probe-') as temporary:
        root = Path(temporary)
        app = root / 'Kite.app'
        binary = app / 'Contents/MacOS/Kite'
        binary.parent.mkdir(parents=True)
        source = root / 'fixture.swift'
        source.write_text('print("Owned Kite installer fixture; no application or host services")\n')
        subprocess.run(['xcrun', 'swiftc', '-target', 'arm64-apple-macosx14.0', str(source), '-o', str(binary)], check=True)
        info = {'CFBundleIdentifier': 'io.github.wenshiqi0.kite.mac', 'CFBundleExecutable': 'Kite', 'CFBundlePackageType': 'APPL',
                'CFBundleShortVersionString': properties['versionName'], 'CFBundleVersion': properties['versionCode'], 'LSUIElement': True}
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
        subprocess.run(['codesign', '--force', '--sign', '-', str(app)], check=True)
        commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
        metadata = packager.package(app, root / 'output', properties['versionName'], commit, int(properties['versionCode']))
        subprocess.run(['python3', str(ROOT / 'macos/scripts/test-install-release.py'), str(root / 'output' / metadata['asset'])], check=True)


if __name__ == '__main__':
    main()
