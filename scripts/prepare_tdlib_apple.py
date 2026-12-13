#!/usr/bin/env python3
"""Validate and vendor the exact locally built TDLib Apple payload."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import tempfile

ROOT = Path(__file__).resolve().parents[1]
REVISION = 'd18edaa2992e9caf2968d44b5fb8bec52ebd1e66'
OPENSSL_REVISION = '938b2b47eb2a7c2d12fd0f23aa14b560249883ca'
MAX_FILES = 20000


def _regular_tree_path(root, path, *, missing=False):
    """Never follow links while validating an input or publication destination."""
    if not path.is_relative_to(root):
        raise ValueError('The native dependency path escapes its root.')
    if root.is_symlink():
        raise ValueError('The native dependency root must not be a link.')
    current = root
    for part in path.relative_to(root).parts:
        current = current / part
        if current.is_symlink():
            raise ValueError('Native dependency paths must not contain links.')
        if not current.exists() and not missing:
            raise ValueError('The native dependency is incomplete.')


def _relative(value):
    if (not isinstance(value, str) or not value or len(value.encode('utf-8')) > 2048
            or '\\' in value or ':' in value or value.startswith('/')
            or any(ord(c) < 32 or ord(c) == 127 for c in value)
            or any(part in {'', '.', '..'} for part in value.split('/'))):
        raise ValueError('The native dependency contains an unsafe path.')
    return value


def _hash(path):
    digest = hashlib.sha256()
    with path.open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def _entries(root):
    result = {}
    for path in root.rglob('*'):
        _regular_tree_path(root, path)
        if path.is_file():
            relative = path.relative_to(root).as_posix()
            folded = relative.casefold()
            if folded in result:
                raise ValueError('The native dependency contains case-colliding paths.')
            result[folded] = path
        elif not path.is_dir():
            raise ValueError('The native dependency contains a nonregular entry.')
        elif not any(path.iterdir()):
            raise ValueError('The native dependency contains an undeclared empty directory.')
    return result


def _framework_inventory(root, receipt):
    prefix = 'TDJson.xcframework/'
    expected = {entry['path'][len(prefix):].casefold(): entry
                for entry in receipt['files'] if entry['path'].startswith(prefix)}
    actual = _entries(root)
    if set(actual) != set(expected):
        raise ValueError('The vendored native framework inventory changed.')
    for key, entry in expected.items():
        source = actual[key]
        if source.stat().st_size != entry['bytes'] or _hash(source) != entry['sha256']:
            raise ValueError('The vendored native framework changed.')


def _framework_layout(root):
    info = root / 'Info.plist'
    if info.stat().st_size > 1024 * 1024:
        raise ValueError('The native framework declaration is too large.')
    try:
        manifest = plistlib.loads(info.read_bytes())
    except (plistlib.InvalidFileException, ValueError, TypeError):
        raise ValueError('The native framework declaration is invalid.') from None
    if (not isinstance(manifest, dict) or manifest.get('XCFrameworkFormatVersion') != '1.0'
            or manifest.get('CFBundlePackageType') != 'XFWK'):
        raise ValueError('A static Apple XCFramework is required.')
    libraries = manifest.get('AvailableLibraries')
    if not isinstance(libraries, list) or len(libraries) != 2:
        raise ValueError('The native framework requires device and simulator slices.')
    variants = set()
    for library in libraries:
        if not isinstance(library, dict):
            raise ValueError('The native framework slice is invalid.')
        variant = library.get('SupportedPlatformVariant', '')
        if (library.get('SupportedPlatform') != 'ios' or variant not in {'', 'simulator'}
                or library.get('SupportedArchitectures') != ['arm64'] or variant in variants):
            raise ValueError('The native framework has unsupported or duplicate platform slices.')
        variants.add(variant)
        identifier = _relative(library.get('LibraryIdentifier'))
        if '/' in identifier:
            raise ValueError('The native framework slice identifier is invalid.')
        archive = root / identifier / _relative(library.get('LibraryPath'))
        headers = root / identifier / _relative(library.get('HeadersPath'))
        if archive.suffix != '.a' or not archive.is_file() or not headers.is_dir():
            raise ValueError('A complete static library and headers are required.')
        # Architecture/platform declarations are validated here; the native build
        # additionally runs lipo on the actual archives and the app build checks
        # actual retained Runner exports. This is not a substitute for Xcode.
        with archive.open('rb') as source:
            if source.read(8) != b'!<arch>\n':
                raise ValueError('The native framework does not contain a static archive.')
        for name in ['td/telegram/td_json_client.h', 'td/telegram/tdjson_export.h', 'module.modulemap']:
            if not (headers / name).is_file():
                raise ValueError('The native framework JSON API/module headers are incomplete.')
    if variants != {'', 'simulator'}:
        raise ValueError('Both native Apple variants are required.')


def validate_payload(root):
    root = Path(root)
    if root.is_symlink() or not root.is_dir():
        raise ValueError('Supply a regular TDLib build output directory.')
    receipt_path = root / 'Build Receipt.json'
    _regular_tree_path(root, receipt_path)
    if not receipt_path.is_file() or receipt_path.stat().st_size > 8 * 1024 * 1024:
        raise ValueError('The native dependency receipt is invalid.')
    receipt = json.loads(receipt_path.read_text(encoding='utf-8-sig'))
    if (not isinstance(receipt, dict) or type(receipt.get('schemaVersion')) is not int
            or receipt.get('schemaVersion') != 1 or receipt.get('tdlibVersion') != '1.8.71'
            or receipt.get('tdlibRevision') != REVISION or receipt.get('nativeBuildExecuted') is not True
            or receipt.get('opensslVersion') != '3.5.10 LTS' or receipt.get('opensslRevision') != OPENSSL_REVISION
            or receipt.get('minimumOS') != '17.0'
            or receipt.get('architectures') != ['iOS arm64', 'iOS Simulator arm64']):
        raise ValueError('Build the pinned TDLib/OpenSSL dependency for the documented Apple targets.')
    entries = receipt.get('files')
    if not isinstance(entries, list) or not 1 <= len(entries) <= MAX_FILES:
        raise ValueError('The native dependency inventory is invalid.')
    listed = set()
    for entry in entries:
        if not isinstance(entry, dict):
            raise ValueError('The native dependency inventory entry is invalid.')
        relative = _relative(entry.get('path'))
        folded = relative.casefold()
        if (folded == 'build receipt.json' or folded in listed
                or type(entry.get('bytes')) is not int or entry['bytes'] <= 0
                or not isinstance(entry.get('sha256'), str)
                or re.fullmatch(r'[a-f0-9]{64}', entry['sha256']) is None):
            raise ValueError('The native dependency contains invalid or duplicate entries.')
        listed.add(folded)
        source = root / relative
        _regular_tree_path(root, source)
        if not source.is_file() or source.stat().st_size != entry['bytes'] or _hash(source) != entry['sha256']:
            raise ValueError('Native dependency integrity verification failed.')
    actual = _entries(root)
    actual.pop('build receipt.json')
    if set(actual) != listed:
        raise ValueError('The native dependency inventory is incomplete.')
    for name in ['TDLib-LICENSE.txt', 'OpenSSL-LICENSE.txt']:
        if name.casefold() not in listed or not (root / name).read_text().strip():
            raise ValueError('Native dependency notices are missing.')
    _framework_layout(root / 'TDJson.xcframework')
    return receipt


def _write_owned(path, data):
    if path.is_symlink() or (path.exists() and not path.is_file()):
        raise ValueError('The native dependency publication path is invalid.')
    with tempfile.NamedTemporaryFile(prefix='.tdlib-', dir=path.parent, delete=False) as output:
        temporary = Path(output.name)
        try:
            output.write(data)
            output.flush()
            os.fsync(output.fileno())
        except BaseException:
            temporary.unlink(missing_ok=True)
            raise
    try:
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


def prepare(root, plugin):
    root, plugin = Path(root), Path(plugin)
    receipt = validate_payload(root)
    if plugin.is_symlink() or (plugin.exists() and not plugin.is_dir()):
        raise ValueError('The native plugin directory is invalid.')
    # Validate all destination components before publishing any framework or
    # licence; otherwise an existing nested link could redirect a notice write.
    frameworks = plugin / 'Frameworks'
    licenses = plugin / 'Sources/studio_apple/Licenses'
    for destination in [frameworks, licenses]:
        _regular_tree_path(plugin, destination, missing=True)
    for destination in [frameworks / 'TDLibReceipt.json',
                        licenses / 'TDLib-1.8.71.txt', licenses / 'OpenSSL-3.5.10.txt']:
        _regular_tree_path(plugin, destination, missing=True)
        if destination.exists() and not destination.is_file():
            raise ValueError('The native dependency publication destination is invalid.')
    frameworks.mkdir(parents=True, exist_ok=True)
    target = frameworks / 'TDJson.xcframework'
    _regular_tree_path(plugin, target, missing=True)
    previous = frameworks / 'TDLibReceipt.json'
    if previous.exists() and json.loads(previous.read_text()) != receipt:
        raise ValueError('Archive a different native dependency before replacing it.')
    if target.exists():
        if not target.is_dir():
            raise ValueError('The native framework destination is invalid.')
        _framework_inventory(target, receipt)
    else:
        with tempfile.TemporaryDirectory(prefix='.tdlib-stage-', dir=frameworks) as temp:
            stage = Path(temp) / 'TDJson.xcframework'
            shutil.copytree(root / 'TDJson.xcframework', stage, symlinks=True)
            _framework_inventory(stage, receipt)
            _framework_layout(stage)
            stage.rename(target)
    licenses.mkdir(parents=True, exist_ok=True)
    for source, destination in [('TDLib-LICENSE.txt', 'TDLib-1.8.71.txt'), ('OpenSSL-LICENSE.txt', 'OpenSSL-3.5.10.txt')]:
        data = (root / source).read_bytes()
        expected = next(entry for entry in receipt['files'] if entry['path'] == source)
        if len(data) != expected['bytes'] or hashlib.sha256(data).hexdigest() != expected['sha256']:
            raise ValueError('The native dependency notice changed during publication.')
        _write_owned(licenses / destination, data)
    _write_owned(previous, (json.dumps(receipt, indent=2) + '\n').encode())


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--input', type=Path, required=True)
    args = parser.parse_args()
    try:
        prepare(args.input.absolute(), ROOT / 'engines/ipados/ios/studio_apple')
    except (ValueError, OSError, KeyError, TypeError):
        parser.exit(1, 'The pinned TDLib Apple payload failed validation; no replacement was authorized.\n')
    print('Verified and linked the pinned TDLib Apple dependency and notices.')
