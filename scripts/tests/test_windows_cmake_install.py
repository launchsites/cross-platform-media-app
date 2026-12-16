"""Exercise actual CMake install rules with synthetic target files, not Windows APIs.

Requires host CMake, Ninja and a C++ compiler. No application binary is built or
executed: CMake computes real multi-config target paths, and generated fixture
bytes stand in for build outputs before running the actual install scripts.
"""
from pathlib import Path
import os
import re
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


def install_rules(relative, target, variable):
    text = (ROOT / relative).read_text()
    start = text.find(f'set({variable} ')
    if start == -1:
        start = text.index(f'install(TARGETS {target} ')
    return text[start:]


def parent_install_root():
    text = (ROOT / 'apps/studio/windows/CMakeLists.txt').read_text()
    bundle = re.search(r'set\(BUILD_BUNDLE_DIR [^\n]+\)\n', text)
    prefix = re.search(
        r'if\(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT\)\n.*?\nendif\(\)\n',
        text, re.S)
    forwarding = re.search(r'set\(STUDIO_WINDOWS_BUNDLE_INSTALL_DIR [^\n]+\)\n', text)
    if bundle is None or prefix is None:
        raise AssertionError('Review the Windows bundle install-root fixture.')
    return bundle.group() + prefix.group() + (forwarding.group() if forwarding else '')


class WindowsCmakeInstallTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        for tool in ('cmake', 'ninja'):
            if shutil.which(tool) is None:
                raise RuntimeError(f'{tool} is required for the CMake install regression.')

    def run_command(self, arguments, directory):
        result = subprocess.run(
            arguments, cwd=directory, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def fixture(self, *, embedded, explicit_prefix):
        with tempfile.TemporaryDirectory(prefix='studio cmake install ') as temporary:
            root = Path(temporary)
            source = root / 'source with spaces'
            build = root / 'build with spaces'
            prefix = root / 'caller prefix with spaces'
            source.mkdir()
            (source / 'dummy.cpp').write_text('int main() { return 0; }\n')
            helpers = [
                ('launcher', 'media_workspace_launcher',
                 'packaging/windows/CMakeLists.txt', 'LAUNCHER_RUNTIME_INSTALL_DIR'),
                ('probe', 'recording_engine_probe',
                 'engines/windows/native/CMakeLists.txt', 'PROBE_RUNTIME_INSTALL_DIR'),
            ]
            for name, target, relative, variable in helpers:
                folder = source / name
                folder.mkdir()
                (folder / 'CMakeLists.txt').write_text(
                    f'add_executable({target} "${{CMAKE_CURRENT_SOURCE_DIR}}/../dummy.cpp")\n'
                    + install_rules(relative, target, variable))
            (source / 'CMakeLists.txt').write_text(
                'cmake_minimum_required(VERSION 3.17)\n'
                'project(studio_install_contract LANGUAGES CXX)\n'
                'set(BINARY_NAME studio_app)\n'
                'add_executable(studio_app dummy.cpp)\n'
                'set_target_properties(studio_app PROPERTIES RUNTIME_OUTPUT_DIRECTORY '
                '"${CMAKE_BINARY_DIR}/runner")\n'
                + (parent_install_root() if embedded else '')
                + 'add_subdirectory(launcher)\nadd_subdirectory(probe)\n'
                'file(GENERATE OUTPUT "${CMAKE_BINARY_DIR}/$<CONFIG>/target-paths.txt" '
                'CONTENT "$<TARGET_FILE:studio_app>\n'
                '$<TARGET_FILE:media_workspace_launcher>\n'
                '$<TARGET_FILE:recording_engine_probe>\n")\n')
            configure = ['cmake', '-S', str(source), '-B', str(build),
                         '-G', 'Ninja Multi-Config']
            if explicit_prefix:
                configure.append(f'-DCMAKE_INSTALL_PREFIX={prefix.as_posix()}')
            self.run_command(configure, root)
            # Reconfiguration must not lose the forwarding when the initial
            # default-prefix sentinel is no longer set in CMake's cache.
            self.run_command(configure, root)
            for configuration in ('Debug', 'Release'):
                with self.subTest(configuration=configuration):
                    targets = [Path(line) for line in
                               (build / configuration / 'target-paths.txt').read_text().splitlines()]
                    self.assertEqual(len(targets), 3)
                    payloads = {}
                    for index, target in enumerate(targets):
                        target.parent.mkdir(parents=True, exist_ok=True)
                        payloads[target.name] = f'fixture-{configuration}-{index}'.encode()
                        target.write_bytes(payloads[target.name])
                        # CMake install's up-to-date check uses file times.
                        # Give the two synthetic build generations distinct
                        # timestamps rather than racing within one clock tick.
                        timestamp = 1700000000 + (10 if configuration == 'Release' else 0)
                        os.utime(target, (timestamp, timestamp))
                    self.run_command(
                        ['cmake', '--install', str(build), '--config', configuration,
                         '--component', 'Runtime', '--verbose'], build)
                    destination = prefix if explicit_prefix else targets[0].parent
                    literal_paths = [str(path.relative_to(root)) for path in root.rglob('*')
                                     if '$<' in str(path.relative_to(root))]
                    self.assertFalse(literal_paths, f'Literal generator-expression paths: {literal_paths}')
                    self.assertEqual(
                        (destination / targets[1].name).read_bytes(),
                        payloads[targets[1].name])
                    self.assertEqual(
                        (destination / 'tools' / targets[2].name).read_bytes(),
                        payloads[targets[2].name])

    def test_embedded_default_bundle_debug_release_and_reconfigure(self):
        self.fixture(embedded=True, explicit_prefix=False)

    def test_embedded_explicit_prefix_debug_release_and_reconfigure(self):
        self.fixture(embedded=True, explicit_prefix=True)

    def test_standalone_helpers_retain_explicit_prefix_and_relative_destinations(self):
        self.fixture(embedded=False, explicit_prefix=True)


if __name__ == '__main__':
    unittest.main()
