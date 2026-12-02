#!/usr/bin/env python3
"""Exercise a real certificate-signed install/update only on an owned CI Mac."""
import hashlib
from contextlib import ExitStack
import importlib.util
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import uuid


def call(*args, env=None):
    label = Path(args[0]).name
    if label in ['security', 'openssl', 'codesign'] and len(args) > 1:
        label += ' ' + args[1]
    if label == 'sudo' and len(args) > 2:
        label += ' ' + args[1] + ' ' + args[2]
    print(f'Installation fixture: {label}', flush=True)
    started = time.monotonic()
    try:
        result = subprocess.run(args, env=env, text=True, capture_output=True, timeout=180)
    except subprocess.TimeoutExpired as error:
        output = error.stdout or b''
        if isinstance(output, bytes):
            output = output.decode('utf-8', errors='replace')
        print(f'Fixture command {label} timed out; output: {output}', flush=True)
        raise RuntimeError(f'Fixture command {label} timed out') from None
    if result.returncode:
        raise RuntimeError(f"Fixture command {label} failed: {result.stderr.strip()}")
    print(f'Installation fixture: {label} completed in {time.monotonic() - started:.1f}s', flush=True)
    return result.stdout.strip()


def cleanup(*args):
    print('Installation fixture cleanup: ' + Path(args[0]).name, flush=True)
    try:
        subprocess.run(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
    except subprocess.TimeoutExpired:
        print('Owned fixture cleanup timed out: ' + Path(args[0]).name, flush=True)


def install_artifacts(applications):
    return {
        *applications.glob('.Kite-previous-*'),
        *applications.glob('.Kite-install-*'),
        *Path(os.environ.get('TMPDIR') or '/tmp').glob('kite-release-install.*'),
    }


def main():
    if os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
        raise RuntimeError("The signing/install fixture runs only on the disposable GitHub Mac")
    archive = Path(sys.argv[1]).resolve()
    support = Path.home() / 'Library/Application Support/io.github.wenshiqi0.kite.mac'
    destination = Path.home() / 'Applications/Kite.app'
    if support.exists() or destination.exists():
        raise RuntimeError("Refuse to touch existing Kite app or application-support data")
    original_keychains = shlex.split(call('security', 'list-keychains', '-d', 'user'))
    original_default = shlex.split(call('security', 'default-keychain', '-d', 'user'))[0]
    original_artifacts = install_artifacts(destination.parent)
    with tempfile.TemporaryDirectory(prefix='kite-install-qa-') as temporary, ExitStack() as images:
        root = Path(temporary)
        root.chmod(0o700)
        keychain = root / 'fixture.keychain-db'
        certificate = root / 'certificate.pem'
        password = uuid.uuid4().hex
        password_file = root / 'password'
        password_file.write_text(password)
        password_file.chmod(0o600)
        config = root / 'certificate.cnf'
        config.write_text(f'''[req]
prompt=no
distinguished_name=dn
x509_extensions=extensions
[dn]
CN=Kite installation fixture {uuid.uuid4().hex}
[extensions]
basicConstraints=critical,CA:TRUE
keyUsage=critical,digitalSignature,keyCertSign
extendedKeyUsage=codeSigning
''')
        fingerprint = None
        try:
            call('/usr/bin/openssl', 'req', '-new', '-x509', '-newkey', 'rsa:2048', '-nodes', '-sha256', '-days', '2',
                 '-config', str(config), '-keyout', str(root / 'private.pem'), '-out', str(certificate))
            (root / 'private.pem').chmod(0o600)
            fingerprint = call('/usr/bin/openssl', 'x509', '-in', str(certificate), '-noout', '-fingerprint', '-sha1').split('=', 1)[1].replace(':', '')
            call('/usr/bin/openssl', 'pkcs12', '-export', '-in', str(certificate), '-inkey', str(root / 'private.pem'),
                 '-out', str(root / 'identity.p12'), '-passout', 'file:' + str(password_file),
                 '-keypbe', 'PBE-SHA1-3DES', '-certpbe', 'PBE-SHA1-3DES', '-macalg', 'sha1')
            call('security', 'create-keychain', '-p', password, str(keychain))
            call('security', 'unlock-keychain', '-p', password, str(keychain))
            call('security', 'import', str(root / 'identity.p12'), '-k', str(keychain), '-P', password, '-T', '/usr/bin/codesign')
            call('security', 'set-key-partition-list', '-S', 'apple-tool:,apple:,codesign:', '-s', '-k', password, str(keychain))
            # Native helper queries are confined to the owned unlocked fixture,
            # including --authorize. Never search or unlock the CI login keychain.
            call('security', 'default-keychain', '-d', 'user', '-s', str(keychain))
            call('security', 'list-keychains', '-d', 'user', '-s', str(keychain))
            call('sudo', 'security', 'add-trusted-cert', '-d', '-r', 'trustRoot', '-p', 'codeSign', '-k', '/Library/Keychains/System.keychain', str(certificate))
            if archive.suffix != '.dmg':
                raise RuntimeError('Installation validation requires the published DMG format')
            spec = importlib.util.spec_from_file_location('macos_dmg_install', Path(__file__).with_name('package-release.py'))
            packager = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(packager)
            package = images.enter_context(packager.mounted_disk_image(archive))
            assert os.statvfs(package).f_flag & os.ST_RDONLY
            call(str(package / 'scripts/configure-signing.sh'), fingerprint)
            assert not (package / 'build').exists(), 'Configuration must not write into the read-only image'
            sentinel = support / 'core/install-fixture.json'
            sentinel.parent.mkdir(parents=True)
            sentinel.write_text('{"fixture":"preserve-hosts-trust-and-identity-data"}\n')
            before = sentinel.read_bytes()
            environment = dict(os.environ, KITE_MAC_SIGNING_IDENTITY=fingerprint, KITE_MAC_ADHOC='1', KITE_MAC_INSTALL_NO_OPEN='1')
            call(str(package / 'Install Kite.command'), env=environment)
            assert install_artifacts(destination.parent) == original_artifacts, 'Initial installation left a backup or staging directory'
            helper = support / 'native/KiteKeychainHelper-v1'
            helper_hash = hashlib.sha256(helper.read_bytes()).hexdigest()
            helper_inode = helper.stat().st_ino
            requirement = '=certificate leaf = H"' + fingerprint + '"'
            call('codesign', '--verify', '--deep', '--strict', '-R', requirement, str(destination))
            call(str(package / 'Install Kite.command'), env=environment)
            assert install_artifacts(destination.parent) == original_artifacts, 'Update left a backup or staging directory'
            call('codesign', '--verify', '--deep', '--strict', '-R', requirement, str(destination))
            assert sentinel.read_bytes() == before
            assert hashlib.sha256(helper.read_bytes()).hexdigest() == helper_hash and helper.stat().st_ino == helper_inode
            assert (support / 'build/signing-identity').read_text().strip() == fingerprint
            wrong = dict(environment, KITE_MAC_SIGNING_IDENTITY='0' * 40)
            rejected = subprocess.run([str(package / 'Install Kite.command')], env=wrong, capture_output=True, timeout=30)
            assert rejected.returncode != 0 and sentinel.read_bytes() == before
            call('codesign', '--verify', '--deep', '--strict', '-R', requirement, str(destination))
            print('Read-only DMG installation, real certificate signing, install/update, immutable helper, data retention and unavailable-identity rejection passed.')
        finally:
            cleanup('security', 'default-keychain', '-d', 'user', '-s', original_default)
            cleanup('security', 'list-keychains', '-d', 'user', '-s', *original_keychains)
            if fingerprint:
                # Delete only the owned public certificate. This hosted VM is
                # disposable; interactive trust-settings removal can prompt.
                cleanup('sudo', 'security', 'delete-certificate', '-Z', fingerprint, '/Library/Keychains/System.keychain')
            cleanup('security', 'delete-keychain', str(keychain))
            if destination.exists():
                shutil.rmtree(destination)
            for artifact in install_artifacts(destination.parent) - original_artifacts:
                shutil.rmtree(artifact)
            if support.exists():
                shutil.rmtree(support)


if __name__ == '__main__':
    try:
        main()
    except (RuntimeError, AssertionError) as error:
        raise SystemExit(str(error) or 'Mac installation fixture assertion failed')
