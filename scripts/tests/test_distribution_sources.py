import importlib.util
from pathlib import Path, PurePosixPath, PureWindowsPath
import unittest

SPEC = importlib.util.spec_from_file_location(
    'distribution_sources', Path(__file__).resolve().parents[1] / 'distribution_sources.py')
sources = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sources)


class PackageRootTests(unittest.TestCase):
    def test_windows_hosted_package_preserves_drive_and_decodes_spaces(self):
        self.assertEqual(
            sources.package_root(
                'file:///C:/Studio/.dart_tool/package_config.json',
                'file:///D:/User%20Name/Pub/Cache/hosted/pub.dev/sqlite3-3.9.2',
                windows=True),
            PureWindowsPath(r'D:\User Name\Pub\Cache\hosted\pub.dev\sqlite3-3.9.2'))

    def test_windows_workspace_relative_paths_keep_drive_and_network_share(self):
        cases = {
            'file:///C:/Studio%20Project/.dart_tool/package_config.json':
                PureWindowsPath(r'C:\Studio Project\apps\studio'),
            'file://build-server/workspaces/Studio/.dart_tool/package_config.json':
                PureWindowsPath(r'\\build-server\workspaces\Studio\apps\studio'),
        }
        for uri, expected in cases.items():
            with self.subTest(uri=uri):
                self.assertEqual(sources.package_root(uri, '../apps/studio', windows=True), expected)

    def test_posix_package_paths_keep_literal_encoded_characters(self):
        self.assertEqual(
            sources.package_root(
                'file:///work/Studio/.dart_tool/package_config.json',
                'file:///home/user/cache/package%23revision', windows=False),
            PurePosixPath('/home/user/cache/package#revision'))

    def test_rejects_non_file_and_non_absolute_package_roots(self):
        base = 'file:///C:/Studio/.dart_tool/package_config.json'
        for uri in ['https://example.com/package', 'file:///missing-drive/package',
                    'file:///C:/some/package#fragment']:
            with self.subTest(uri=uri), self.assertRaises(ValueError):
                sources.package_root(base, uri, windows=True)


if __name__ == '__main__':
    unittest.main()
