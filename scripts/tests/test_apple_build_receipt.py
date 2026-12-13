import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location(
    'apple_build_receipt', Path(__file__).resolve().parents[1] / 'apple_build_receipt.py')
receipt = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(receipt)


class AppleReceiptTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        # These are inventory fixtures, not runnable native applications/SDKs.
        for name, data in {
            'pubspec.lock': 'locked-dependencies',
            'scripts/toolchain.json': '{"flutterVersion":"fixture"}',
            '.dart_tool/account-defines.json': '{"TWITCH_CLIENT_ID":"registered-fixture"}',
            'apps/studio/ios/Flutter/Accounts.xcconfig': 'fixture-public-scheme',
            'native-app/Runner': 'fixture-executable-bytes',
            'native-app/Frameworks/fixture.framework/fixture': 'fixture-framework-bytes',
            'apps/studio/ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved':
                json.dumps({'version': 3, 'pins': [{'identity': 'fixture', 'state': {'revision': 'a' * 40}}]})
        }.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(data)
        self.app = self.root / 'native-app'
        self.snapshot = self.root / '.dart_tool/inputs.json'
        self.output = self.root / 'receipt.json'

    def qualify(self):
        receipt.snapshot(self.root, self.snapshot)
        return receipt.create(self.root, self.app, self.snapshot, self.output, 'b' * 64)

    def test_exact_copy_passes_without_recording_account_values(self):
        import shutil
        qualified = self.qualify()
        self.assertNotIn('registered-fixture', self.output.read_text())
        copied = self.root / 'copied-app'
        shutil.copytree(self.app, copied)
        self.assertEqual(receipt.verify(self.root, self.output, copied), qualified)

    def test_changed_executable_and_added_resources_refuse_packaging(self):
        self.qualify()
        binary = self.app / 'Runner'
        original = binary.read_bytes()
        binary.write_bytes(b'changed-executable')
        with self.assertRaises(ValueError): receipt.verify(self.root, self.output, self.app)
        binary.write_bytes(original)
        (self.app / 'extra').write_text('unexpected-resource')
        with self.assertRaises(ValueError): receipt.verify(self.root, self.output, self.app)

    def test_registered_configuration_change_requires_rebuild(self):
        self.qualify()
        (self.root / '.dart_tool/account-defines.json').write_text('{}')
        with self.assertRaises(ValueError): receipt.verify(self.root, self.output)

    def test_native_payload_added_or_modified_requires_rebuild(self):
        native = self.root / 'engines/ipados/ios/studio_apple/Frameworks/TDJson.xcframework/library.a'
        native.parent.mkdir(parents=True)
        native.write_text('fixture-static-archive')
        self.qualify()
        native.write_text('changed-static-archive')
        with self.assertRaises(ValueError): receipt.verify(self.root, self.output)

    def test_mid_build_configuration_change_cannot_create_receipt(self):
        receipt.snapshot(self.root, self.snapshot)
        (self.root / 'pubspec.lock').write_text('different-dependencies')
        with self.assertRaises(ValueError):
            receipt.create(self.root, self.app, self.snapshot, self.output, 'b' * 64)
        self.assertFalse(self.output.exists())

    def test_resolved_swift_closure_is_required_and_immutable(self):
        self.qualify()
        lock = self.root / 'apps/studio/ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved'
        lock.write_text(lock.read_text().replace('a' * 40, 'c' * 40))
        with self.assertRaises(ValueError): receipt.verify(self.root, self.output)
        lock.unlink()
        with self.assertRaises(ValueError): self.qualify()

    def test_application_links_are_refused(self):
        (self.app / 'linked-resource').symlink_to(self.app / 'Runner')
        with self.assertRaises(ValueError): self.qualify()

    def test_old_receipt_cannot_qualify_unbound_bytes(self):
        self.output.write_text('{"schemaVersion":1,"kind":"unsigned-ipados-qualified-app"}')
        with self.assertRaises(ValueError): receipt.verify(self.root, self.output, self.app)

    def test_parent_directory_links_cannot_substitute_private_configuration(self):
        import shutil
        directory = self.root / '.dart_tool'
        replacement = self.root / 'replacement-config'
        shutil.copytree(directory, replacement)
        shutil.rmtree(directory)
        directory.symlink_to(replacement, target_is_directory=True)
        with self.assertRaises(ValueError): self.qualify()

    def test_malformed_swift_pins_fail_validation(self):
        lock = self.root / 'apps/studio/ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved'
        for value in [[], {'pins': []}, {'pins': [{'state': None}]},
                      {'pins': [{'state': {'revision': 'unpinned'}}]}]:
            lock.write_text(json.dumps(value))
            with self.subTest(value=value), self.assertRaises(ValueError): self.qualify()


if __name__ == '__main__':
    unittest.main()
