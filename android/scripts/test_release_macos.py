"""Reject changed Mac payloads and incorrect native app provenance before publishing."""
import hashlib
import importlib.util
import json
from pathlib import Path
import plistlib
import stat
import tempfile
import unittest
import zipfile
import sys

spec = importlib.util.spec_from_file_location('release_alpha_mac', Path(__file__).with_name('release-alpha.py'))
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)


@unittest.skipIf(sys.platform == 'darwin', 'Receipt fixtures target the Linux publisher; macOS runs the native DMG probe')
class MacPublicationTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.artifact = self.root / 'artifact'
        self.output = self.root / 'output'
        self.artifact.mkdir()
        self.output.mkdir()
        self.version = '0.2.1'
        self.code = 125
        self.head = 'a' * 40

    def package(self, metadata=None, tampered=False, extra=False, info_changes=None):
        names = ['Kite.app/Contents/MacOS/Kite', 'Install Kite.command', 'scripts/install-release.sh',
                 'scripts/sign-app.sh', 'scripts/install.sh', 'scripts/install-keychain-helper.sh',
                 'scripts/keychain-helper.swift', 'scripts/configure-signing.sh']
        files = {name: name.encode() for name in names}
        info = {'CFBundleIdentifier': 'io.github.wenshiqi0.kite.mac', 'CFBundleShortVersionString': self.version, 'CFBundleVersion': str(self.code), 'LSUIElement': True}
        info.update(info_changes or {})
        files['Kite.app/Contents/Info.plist'] = plistlib.dumps(info)
        manifest = {'version': self.version, 'version_code': self.code, 'source_commit': self.head, 'dirty': False, 'target': 'macos-arm64',
                    'built_on': 'macos', 'requires_local_signing': True, 'notarized': False,
                    'sha256': {name: hashlib.sha256(data).hexdigest() for name, data in files.items()}}
        manifest.update(metadata or {})
        payload = self.artifact / f'kite-{self.version}-macos-arm64.payload.zip'
        manifest_bytes = json.dumps(manifest).encode()
        with zipfile.ZipFile(payload, 'w') as bundle:
            for name, data in files.items():
                item = zipfile.ZipInfo('Kite-macos-arm64/' + name)
                item.external_attr = (stat.S_IFREG | 0o755) << 16
                bundle.writestr(item, data + b'changed' if tampered else data)
            bundle.writestr('Kite-macos-arm64/build-manifest.json', manifest_bytes)
            if extra:
                bundle.writestr('Kite-macos-arm64/../unsafe', b'bad')
        archive = self.artifact / f'kite-{self.version}-macos-arm64.dmg'
        archive.write_bytes(b'owned-dmg-receipt-fixture' + b'koly' + bytes(508))
        receipt = {'asset': archive.name, 'bytes': archive.stat().st_size, 'sha256': publisher.digest(archive),
                   'version': self.version, 'version_code': self.code, 'source_commit': self.head,
                   'format': 'UDZO', 'mount_validation': 'passed', 'read_only': True,
                   'payload': payload.name, 'payload_sha256': publisher.digest(payload),
                   'payload_manifest_sha256': hashlib.sha256(manifest_bytes).hexdigest()}
        archive.with_suffix('.dmg.manifest.json').write_text(json.dumps(receipt))
        archive.with_suffix('.dmg.sha256').write_text(f'{publisher.digest(archive)}  {archive.name}\n')
        return archive

    def test_original_archive_is_staged_without_changing_bytes(self):
        archive = self.package()
        staged, metadata = publisher.include_macos(self.artifact, self.output, self.version, self.head, self.code)
        self.assertEqual(staged.read_bytes(), archive.read_bytes())
        self.assertEqual(metadata['sha256'], publisher.digest(archive))
        self.assertTrue(metadata['requiresLocalSigning'])
        self.assertFalse(metadata['notarized'])
        self.assertEqual(metadata['format'], 'dmg')
        self.assertEqual(list(self.output.iterdir()), [staged])

    def test_wrong_source_or_installation_policy_cannot_publish(self):
        for metadata in [{'source_commit': 'b' * 40}, {'version': '9.0.0'}, {'dirty': True},
                         {'target': 'macos-x86_64'}, {'requires_local_signing': False}, {'notarized': True}]:
            self.package(metadata=metadata)
            with self.subTest(metadata=metadata), self.assertRaises(Exception):
                publisher.include_macos(self.artifact, self.output, self.version, self.head, self.code)
        self.assertEqual(list(self.output.iterdir()), [])

    def test_changed_image_or_unverified_mount_receipt_cannot_publish(self):
        for changed in [{'read_only': False}, {'mount_validation': 'failed'}, {'source_commit': 'b' * 40},
                        {'payload': '../outside.zip'}, {'payload_sha256': '0' * 64}, {'sha256': '0' * 64}]:
            archive = self.package()
            path = archive.with_suffix('.dmg.manifest.json')
            receipt = json.loads(path.read_text())
            path.write_text(json.dumps(receipt | changed))
            with self.subTest(changed=changed), self.assertRaises(Exception):
                publisher.include_macos(self.artifact, self.output, self.version, self.head, self.code)
        archive = self.package()
        archive.write_bytes(archive.read_bytes() + b'changed')
        with self.assertRaisesRegex(RuntimeError, 'checksum'):
            publisher.include_macos(self.artifact, self.output, self.version, self.head, self.code)
        self.assertEqual(list(self.output.iterdir()), [])

    def test_changed_or_unsafe_payloads_cannot_publish(self):
        for kwargs in [{'tampered': True}, {'extra': True}, {'info_changes': {'LSUIElement': False}},
                       {'info_changes': {'CFBundleShortVersionString': '9.0.0'}}]:
            self.package(**kwargs)
            with self.subTest(kwargs=kwargs), self.assertRaises(Exception):
                publisher.include_macos(self.artifact, self.output, self.version, self.head, self.code)
        self.assertEqual(list(self.output.iterdir()), [])


if __name__ == '__main__':
    unittest.main()
