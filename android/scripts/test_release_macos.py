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
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('release_alpha_mac', Path(__file__).with_name('release-alpha.py'))
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)


def macos_artifact(artifact, version, code, head, arch, metadata=None, tampered=False, extra=False, info_changes=None):
    artifact = artifact / f'Kite-macos-{arch}'
    artifact.mkdir(exist_ok=True)
    host = 'Kite.app/Contents/Resources/host/Kite Host.app/Contents'
    names = ['Kite.app/Contents/MacOS/Kite', 'Install Kite.command', 'scripts/install-release.sh',
             'scripts/sign-app.sh', 'scripts/install.sh', 'scripts/install-keychain-helper.sh',
             'scripts/keychain-helper.swift', 'scripts/configure-signing.sh']
    names += [host + '/Info.plist'] + [host + '/MacOS/' + name for name in ('kite-node', 'bun', 'host-platform')]
    files = {name: name.encode() for name in names}
    info = {'CFBundleIdentifier': 'io.github.wenshiqi0.kite.mac', 'CFBundleShortVersionString': version, 'CFBundleVersion': str(code), 'LSUIElement': True}
    info.update(info_changes or {})
    files['Kite.app/Contents/Info.plist'] = plistlib.dumps(info)
    manifest = {'version': version, 'version_code': code, 'source_commit': head, 'dirty': False, 'target': f'macos-{arch}',
                'built_on': 'macos', 'requires_local_signing': True, 'notarized': False,
                'sha256': {name: hashlib.sha256(data).hexdigest() for name, data in files.items()}}
    manifest.update(metadata or {})
    payload = artifact / f'kite-{version}-macos-{arch}.payload.zip'
    manifest_bytes = json.dumps(manifest).encode()
    with zipfile.ZipFile(payload, 'w') as bundle:
        for name, data in files.items():
            item = zipfile.ZipInfo(f'Kite-macos-{arch}/' + name)
            item.external_attr = (stat.S_IFREG | 0o755) << 16
            bundle.writestr(item, data + b'changed' if tampered else data)
        bundle.writestr(f'Kite-macos-{arch}/build-manifest.json', manifest_bytes)
        if extra:
            bundle.writestr(f'Kite-macos-{arch}/../unsafe', b'bad')
    archive = artifact / f'kite-{version}-macos-{arch}.dmg'
    archive.write_bytes(arch.encode() + b'koly' + bytes(508))
    receipt = {'asset': archive.name, 'bytes': archive.stat().st_size, 'sha256': publisher.digest(archive),
               'version': version, 'version_code': code, 'source_commit': head,
               'format': 'UDZO', 'mount_validation': 'passed', 'read_only': True,
               'payload': payload.name, 'payload_sha256': publisher.digest(payload),
               'payload_manifest_sha256': hashlib.sha256(manifest_bytes).hexdigest()}
    archive.with_suffix('.dmg.manifest.json').write_text(json.dumps(receipt))
    archive.with_suffix('.dmg.sha256').write_text(f'{publisher.digest(archive)}  {archive.name}\n')
    return archive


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

        # These fake images exercise Linux publication. Real mounting runs in the native CI job.
        system = patch("platform.system", return_value="Linux")
        system.start()
        self.addCleanup(system.stop)
        self.intel = self.package(arch="x86_64")

    def package(self, arch="arm64", **options):
        return macos_artifact(self.artifact, self.version, self.code, self.head, arch, **options)

    def include(self):
        return publisher.include_macos(self.artifact, self.output, self.version, self.head, self.code)

    def test_mixed_client_and_host_architectures_are_rejected(self):
        packager = publisher.macos_packager()
        app = self.root / "Kite.app"
        for executable in packager["EXECUTABLES"]:
            binary = app / executable
            binary.parent.mkdir(parents=True, exist_ok=True)
            binary.touch()
        for wrong in ("Kite", "kite-node", "bun", "host-platform"):
            def lipo(command, **kwargs):
                self.assertEqual(command[:2], ["lipo", "-archs"])
                return "arm64" if Path(command[2]).name == wrong else "x86_64"
            with self.subTest(binary=wrong), patch("subprocess.check_output", side_effect=lipo):
                with self.assertRaisesRegex(RuntimeError, "Expected x86_64"):
                    packager["check_architecture"](app, "x86_64")

    def test_both_original_images_are_staged_without_changing_bytes(self):
        archives = {"arm64": self.package(), "x86_64": self.intel}
        packages = self.include()
        self.assertEqual(set(packages), set(archives))
        for arch, archive in archives.items():
            staged, metadata = packages[arch]
            self.assertEqual(staged.read_bytes(), archive.read_bytes())
            self.assertEqual(metadata["sha256"], publisher.digest(archive))
            self.assertEqual(metadata["target"], "macos-" + arch)
            self.assertTrue(metadata["requiresLocalSigning"])
            self.assertFalse(metadata["notarized"])
            self.assertEqual(metadata["format"], "dmg")
        self.assertCountEqual(self.output.iterdir(), [self.output / archive.name for archive in archives.values()])

    def test_missing_duplicate_or_mislabeled_intel_image_stages_nothing(self):
        self.package()
        self.intel.unlink()
        with self.assertRaisesRegex(RuntimeError, "exactly one x86_64"):
            self.include()
        self.package(arch="x86_64", metadata={"target": "macos-arm64"})
        with self.assertRaisesRegex(RuntimeError, "provenance"):
            self.include()
        (self.artifact / self.intel.name).touch()
        with self.assertRaisesRegex(RuntimeError, "exactly one x86_64"):
            self.include()
        self.assertEqual(list(self.output.iterdir()), [])

    def test_old_tags_use_their_original_single_architecture_verifier(self):
        archive = self.package()
        def verify(path, version, commit, version_code):
            self.assertEqual((path, version, commit, version_code), (archive, self.version, self.head, self.code))
            return {"target": "macos-arm64"}
        old = {"DISTRIBUTION_EXTENSION": ".dmg", "verify": verify}
        with patch.object(publisher, "macos_packager", return_value=old):
            self.assertEqual(list(self.include()), ["arm64"])

    def test_wrong_source_or_installation_policy_cannot_publish(self):
        for metadata in [{'source_commit': 'b' * 40}, {'version': '9.0.0'}, {'dirty': True},
                         {'target': 'macos-x86_64'}, {'requires_local_signing': False}, {'notarized': True}]:
            self.package(metadata=metadata)
            with self.subTest(metadata=metadata), self.assertRaises(RuntimeError):
                self.include()
        self.assertEqual(list(self.output.iterdir()), [])

    def test_changed_image_or_unverified_mount_receipt_cannot_publish(self):
        for changed in [{'read_only': False}, {'mount_validation': 'failed'}, {'source_commit': 'b' * 40},
                        {'payload': '../outside.zip'}, {'payload_sha256': '0' * 64}, {'sha256': '0' * 64}]:
            archive = self.package()
            path = archive.with_suffix('.dmg.manifest.json')
            receipt = json.loads(path.read_text())
            path.write_text(json.dumps(receipt | changed))
            with self.subTest(changed=changed), self.assertRaises(RuntimeError):
                self.include()
        archive = self.package()
        archive.write_bytes(archive.read_bytes() + b'changed')
        with self.assertRaisesRegex(RuntimeError, 'checksum'):
            self.include()
        self.assertEqual(list(self.output.iterdir()), [])

    def test_changed_or_unsafe_payloads_cannot_publish(self):
        for kwargs in [{'tampered': True}, {'extra': True}, {'info_changes': {'LSUIElement': False}},
                       {'info_changes': {'CFBundleShortVersionString': '9.0.0'}}]:
            self.package(**kwargs)
            with self.subTest(kwargs=kwargs), self.assertRaises(RuntimeError):
                self.include()
        self.assertEqual(list(self.output.iterdir()), [])


if __name__ == '__main__':
    unittest.main()
