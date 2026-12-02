#!/bin/sh
set -eu
MAC_DIR=$(cd "$(dirname "$0")/.." && pwd)
python3 - "${1:-$MAC_DIR/build/DerivedData/Build/Products/Debug/Kite.app}" <<'PY'
import fcntl
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
from xml.parsers.expat import ExpatError


def is_kite_app(path):
    info_path = path / 'Contents/Info.plist'
    if path.is_symlink() or info_path.parent.is_symlink() or info_path.is_symlink() or not info_path.is_file():
        return False
    try:
        info = plistlib.loads(info_path.read_bytes())
    except (OSError, ValueError, ExpatError):
        return False
    return isinstance(info, dict) and info.get('CFBundleIdentifier') == 'io.github.wenshiqi0.kite.mac'


def has_installed_kite(destination):
    if not os.path.lexists(destination):
        return False
    if not is_kite_app(destination):
        raise SystemExit(f'Expected an existing Kite application bundle at {destination}.')
    return True


def verify(path):
    if not is_kite_app(path):
        raise SystemExit(f'Expected a production Kite application bundle at {path}.')
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(path)], check=True)


def install(source, destination):
    if has_installed_kite(destination) and source.samefile(destination):
        raise SystemExit('Choose a built application as the install source.')
    stage = Path(tempfile.mkdtemp(prefix='.Kite-install-', dir=destination.parent))
    candidate = stage / 'Kite.app'
    previous = stage / 'Previous Kite.app'
    installed = False
    try:
        subprocess.run(['/usr/bin/ditto', str(source), str(candidate)], check=True)
        verify(candidate)
        executable = str(destination.resolve() / 'Contents/MacOS/Kite')
        processes = subprocess.run(['ps', '-axo', 'comm='], capture_output=True, text=True, check=True)
        if executable in (line.strip() for line in processes.stdout.splitlines()):
            raise SystemExit('Quit the installed Kite before replacing its application bundle. Background host services keep running.')
        try:
            if has_installed_kite(destination):
                destination.rename(previous)
            candidate.rename(destination)
            verify(destination)
        except BaseException:
            if not candidate.exists():
                destination.rename(candidate)
            if os.path.lexists(previous):
                previous.rename(destination)
            raise
        installed = True
    finally:
        if installed or not os.path.lexists(previous):
            shutil.rmtree(stage)
        else:
            print(f'The previous Kite is available for recovery at {previous}', file=sys.stderr)


source = Path(sys.argv[1]).resolve()
destination = Path.home() / 'Applications/Kite.app'
verify(source)
destination.parent.mkdir(parents=True, exist_ok=True)
# Lock the destination directory across replacements without leaving a lock file.
directory = os.open(destination.parent, os.O_RDONLY | os.O_DIRECTORY)
try:
    fcntl.flock(directory, fcntl.LOCK_EX)
    install(source, destination)
finally:
    os.close(directory)
print(destination)
PY
