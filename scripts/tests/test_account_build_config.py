import hashlib
import importlib.util
import json
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1]


def module(name):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / (name+'.py'))
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


accounts = module('prepare_account_config')
native = module('prepare_tdlib_apple')


class AccountBuildTests(unittest.TestCase):
    def test_registered_definitions_and_callback_reset_without_personal_tokens(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source, output, apple = root/'input.json', root/'private/defines.json', root/'apple/Accounts.xcconfig'
            source.write_text(json.dumps({'GOOGLE_CLIENT_ID_IOS': 'fixture.apps.googleusercontent.com',
                                          'TWITCH_CLIENT_ID': 'fixture-public-client'}))
            accounts.prepare(source, output, apple)
            self.assertEqual(json.loads(output.read_text())['TWITCH_CLIENT_ID'], 'fixture-public-client')
            self.assertIn('com.googleusercontent.apps.fixture', apple.read_text())
            self.assertEqual(output.stat().st_mode & 0o077, 0)
            source.write_text('{}')
            accounts.prepare(source, output, apple)
            self.assertEqual(json.loads(output.read_text()), {})
            self.assertIn('com.mediaworkspace.google.unconfigured', apple.read_text())
            self.assertNotIn('apps.fixture', apple.read_text())

    def test_rejects_secret_fields_unpaired_api_credentials_and_xcconfig_injection(self):
        for value in [{'CLIENT_SECRET': 'not-allowed'}, {'TELEGRAM_API_ID':'1'},
                      {'TELEGRAM_API_ID':True,'TELEGRAM_API_HASH':'0'*32},
                      {'GOOGLE_CLIENT_ID_IOS':'fixture\nOTHER_LDFLAGS=unsafe'},
                      {'GOOGLE_CLIENT_ID_IOS':'not-a-google-native-id'},
                      {'TWITCH_CLIENT_ID': ' trailing-space'}]:
            with self.subTest(keys=list(value)), self.assertRaises(ValueError):
                accounts.validate(value)

    def test_validation_failure_never_overwrites_previous_safe_outputs(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source, output, apple = root/'input.json', root/'defines.json', root/'Accounts.xcconfig'
            source.write_text('{"client_secret":"rejected-test-fixture"}')
            output.write_text('preserve'); apple.write_text('preserve')
            with self.assertRaises(ValueError): accounts.prepare(source, output, apple)
            self.assertEqual(output.read_text(), 'preserve')
            self.assertEqual(apple.read_text(), 'preserve')

    def test_telegram_application_id_has_signed_int32_bounds(self):
        for value in [1, '1', 2147483647, '2147483647']:
            with self.subTest(value=value):
                result = accounts.validate({'TELEGRAM_API_ID': value, 'TELEGRAM_API_HASH': '0'*32})
                self.assertEqual(result['TELEGRAM_API_ID'], str(value))
        for value in [0, -1, 2147483648, '2147483648', '9999999999', True]:
            with self.subTest(value=value), self.assertRaises(ValueError):
                accounts.validate({'TELEGRAM_API_ID': value, 'TELEGRAM_API_HASH': '0'*32})


class NativeInventoryTests(unittest.TestCase):
    def make_payload(self, root):
        # Inventory fixture only. It is not an SDK or a native build result.
        info = {'CFBundlePackageType': 'XFWK', 'XCFrameworkFormatVersion': '1.0', 'AvailableLibraries': []}
        files = {'TDLib-LICENSE.txt':b'fixture-notice', 'OpenSSL-LICENSE.txt':b'fixture-notice'}
        for identifier, variant in [('ios-arm64', ''), ('ios-arm64-simulator', 'simulator')]:
            library = {'LibraryIdentifier': identifier, 'SupportedPlatform': 'ios', 'SupportedArchitectures': ['arm64'],
                       'LibraryPath': 'libTDJson.a', 'HeadersPath': 'Headers'}
            if variant: library['SupportedPlatformVariant'] = variant
            info['AvailableLibraries'].append(library)
            files[f'TDJson.xcframework/{identifier}/libTDJson.a'] = b'!<arch>\nfixture-object-not-a-build'
            for name in ['td/telegram/td_json_client.h', 'td/telegram/tdjson_export.h', 'module.modulemap']:
                files[f'TDJson.xcframework/{identifier}/Headers/{name}'] = b'fixture-header-not-an-api'
        files['TDJson.xcframework/Info.plist'] = plistlib.dumps(info)
        for name, content in files.items():
            path=root/name; path.parent.mkdir(parents=True, exist_ok=True); path.write_bytes(content)
        files=[{'path':p.relative_to(root).as_posix(),'bytes':p.stat().st_size,
                'sha256':hashlib.sha256(p.read_bytes()).hexdigest()}
               for p in sorted(root.rglob('*')) if p.is_file()]
        receipt={'schemaVersion':1,'tdlibVersion':'1.8.71','tdlibRevision':native.REVISION,
                 'nativeBuildExecuted':True,'architectures':['iOS arm64','iOS Simulator arm64'],
                 'opensslVersion':'3.5.10 LTS','opensslRevision':native.OPENSSL_REVISION,'minimumOS':'17.0','files':files}
        (root/'Build Receipt.json').write_text(json.dumps(receipt))
        return receipt

    def test_full_inventory_detects_changed_missing_and_extra_files(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); receipt=self.make_payload(root)
            self.assertEqual(native.validate_payload(root), receipt)
            file=root/'TDJson.xcframework/ios-arm64/libTDJson.a'
            original=file.read_bytes(); file.write_bytes(b'changed')
            with self.assertRaises(ValueError): native.validate_payload(root)
            file.write_bytes(original)
            extra=root/'unlisted.bin'; extra.write_bytes(b'extra')
            with self.assertRaises(ValueError): native.validate_payload(root)
            extra.unlink(); file.unlink()
            with self.assertRaises(ValueError): native.validate_payload(root)

    def test_receipt_cannot_authorize_traversal_or_different_revision(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); receipt=self.make_payload(root); path=root/'Build Receipt.json'
            receipt['files'][0]['path']='../outside'; path.write_text(json.dumps(receipt))
            with self.assertRaises(ValueError): native.validate_payload(root)
            receipt['tdlibRevision']='0'*40; path.write_text(json.dumps(receipt))
            with self.assertRaises(ValueError): native.validate_payload(root)

    def test_validated_copy_is_reusable_but_tampered_existing_copy_is_preserved(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); payload=root/'payload'; payload.mkdir(); self.make_payload(payload)
            plugin=root/'plugin'; native.prepare(payload, plugin); native.prepare(payload, plugin)
            target=plugin/'Frameworks/TDJson.xcframework/ios-arm64/libTDJson.a'
            target.write_bytes(b'tampered')
            with self.assertRaises(ValueError): native.prepare(payload, plugin)
            self.assertEqual(target.read_bytes(),b'tampered')

    def test_wrong_openssl_minimum_os_and_boolean_receipt_fields_are_refused(self):
        for key, value in [('opensslRevision', '0'*40), ('minimumOS', '18.0'), ('schemaVersion', True), ('nativeBuildExecuted', 1)]:
            with tempfile.TemporaryDirectory() as temp, self.subTest(key=key):
                root=Path(temp); receipt=self.make_payload(root)
                receipt[key]=value; (root/'Build Receipt.json').write_text(json.dumps(receipt))
                with self.assertRaises(ValueError): native.validate_payload(root)

    def test_hash_consistent_wrong_xcframework_platform_is_refused(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); receipt=self.make_payload(root)
            path=root/'TDJson.xcframework/Info.plist'
            info=plistlib.loads(path.read_bytes()); info['AvailableLibraries'][1]['SupportedPlatform']='macos'
            path.write_bytes(plistlib.dumps(info))
            for entry in receipt['files']:
                if entry['path']=='TDJson.xcframework/Info.plist':
                    entry['bytes']=path.stat().st_size; entry['sha256']=hashlib.sha256(path.read_bytes()).hexdigest()
            (root/'Build Receipt.json').write_text(json.dumps(receipt))
            with self.assertRaises(ValueError): native.validate_payload(root)

    def test_existing_vendored_extras_and_parent_links_are_preserved_and_refused(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); payload=root/'payload'; payload.mkdir(); self.make_payload(payload)
            plugin=root/'plugin'; native.prepare(payload, plugin)
            framework=plugin/'Frameworks/TDJson.xcframework'
            extra=framework/'unexpected.bin'; extra.write_bytes(b'preserve-extra')
            with self.assertRaises(ValueError): native.prepare(payload, plugin)
            self.assertEqual(extra.read_bytes(), b'preserve-extra'); extra.unlink()
            original=framework/'ios-arm64'; moved=root/'preserved-slice'; original.rename(moved)
            original.symlink_to(moved, target_is_directory=True)
            with self.assertRaises(ValueError): native.prepare(payload, plugin)
            self.assertTrue(original.is_symlink()); self.assertTrue((moved/'libTDJson.a').exists())

    def test_notice_destination_link_is_refused_before_any_framework_publication(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); payload=root/'payload'; payload.mkdir(); self.make_payload(payload)
            plugin=root/'plugin'; licenses=plugin/'Sources/studio_apple/Licenses'; licenses.mkdir(parents=True)
            original=root/'private-file'; original.write_bytes(b'preserve-original')
            (licenses/'TDLib-1.8.71.txt').symlink_to(original)
            with self.assertRaises(ValueError): native.prepare(payload, plugin)
            self.assertEqual(original.read_bytes(), b'preserve-original')
            self.assertFalse((plugin/'Frameworks/TDJson.xcframework').exists())

    def test_changed_copy_fails_stage_validation_before_publication(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); payload=root/'payload'; payload.mkdir(); self.make_payload(payload)
            plugin=root/'plugin'; original=native.shutil.copytree
            def corrupt(source, destination, *args, **kwargs):
                result=original(source, destination, *args, **kwargs)
                if Path(destination).name == 'TDJson.xcframework':
                    (Path(destination)/'ios-arm64/libTDJson.a').write_bytes(b'changed-after-validation')
                return result
            with mock.patch.object(native.shutil, 'copytree', side_effect=corrupt):
                with self.assertRaises(ValueError): native.prepare(payload, plugin)
            self.assertFalse((plugin/'Frameworks/TDJson.xcframework').exists())


if __name__ == '__main__': unittest.main()
