import importlib.util
from pathlib import Path
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location(
    'apply_branding', Path(__file__).resolve().parents[1] / 'apply_branding.py')
branding = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(branding)


class VersionTests(unittest.TestCase):
    def test_version_changes_cannot_leave_about_protocol_and_diagnostics_stale(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp)
            package = app / 'pubspec.yaml'
            package.write_text('name: fixture\nversion: 1.2.3+4\n')
            branding.application_version(app)
            branding.application_version(app, check=True)
            generated = app / 'lib/application_version.dart'
            self.assertIn("const applicationVersion = '1.2.3+4';", generated.read_text())
            package.write_text('name: fixture\nversion: 1.2.4+5\n')
            with self.assertRaises(ValueError): branding.application_version(app, check=True)
            branding.application_version(app)
            self.assertEqual(branding.application_version(app, check=True), '1.2.4+5')

    def test_invalid_or_ambiguous_versions_do_not_generate_code(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp)
            for version in ['', "version: 'invalid'\n", 'version: 1.2.3\nversion: 4.5.6\n',
                            'version: 1.2.3;arbitrary\n']:
                (app / 'pubspec.yaml').write_text(version)
                with self.subTest(version=version), self.assertRaises(ValueError):
                    branding.application_version(app)
                self.assertFalse((app / 'lib/application_version.dart').exists())


if __name__ == '__main__':
    unittest.main()
