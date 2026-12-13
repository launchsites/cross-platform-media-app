#!/usr/bin/env python3
"""Bind native qualification to actual build inputs and unsigned application bytes.

Only hashes of registered application configuration enter the receipt. Personal
tokens and sessions are never build inputs. This is an integrity check, not a
substitute for Xcode compilation, signing, or physical acceptance.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re


def no_links_within(path, boundary):
    current = boundary
    if current.is_symlink():
        raise ValueError('Unexpected link in native build input.')
    for part in path.relative_to(boundary).parts:
        current = current / part
        if current.is_symlink():
            raise ValueError('Unexpected link in native build input.')


def file_entry(path, relative, boundary=None):
    if boundary is not None:
        no_links_within(path, boundary)
    if path.is_symlink() or not path.is_file():
        raise ValueError('Expected a regular native build file.')
    with path.open('rb') as stream:
        digest = hashlib.file_digest(stream, 'sha256').hexdigest()
    return {'path': relative.as_posix(), 'bytes': path.stat().st_size, 'sha256': digest}


def tree_inventory(directory):
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError('Expected an ordinary native build directory.')
    result = []
    for path in sorted(directory.rglob('*')):
        if path.is_symlink():
            raise ValueError('Unexpected link in native build input or application.')
        if path.is_file():
            result.append(file_entry(path, path.relative_to(directory), directory))
        elif not path.is_dir():
            raise ValueError('Unexpected special file in native build input.')
    if not result:
        raise ValueError('Native build directory is empty.')
    return result


def build_inputs(root):
    required = ['pubspec.lock', 'scripts/toolchain.json',
                '.dart_tool/account-defines.json',
                'apps/studio/ios/Flutter/Accounts.xcconfig']
    result = [file_entry(root / name, Path(name), root) for name in required]
    native = root / 'engines/ipados/ios/studio_apple/Frameworks'
    no_links_within(native, root)
    if native.exists() or native.is_symlink():
        result += [dict(entry, path='engines/ipados/ios/studio_apple/Frameworks/' + entry['path'])
                   for entry in tree_inventory(native)]
    return result


def swift_locks(root):
    # Xcode keeps the resolved closure under the workspace or project workspace.
    ios = root / 'apps/studio/ios'
    paths = [ios / name / 'xcshareddata/swiftpm/Package.resolved' for name in
             ['Runner.xcworkspace', 'Runner.xcodeproj/project.xcworkspace']]
    paths.append(root / 'engines/ipados/Package.resolved')
    entries = []
    for path in paths:
        if path.exists() or path.is_symlink():
            no_links_within(path, root)
            value = json.loads(path.read_text())
            if not isinstance(value, dict) or not isinstance(value.get('object', {}), dict):
                raise ValueError('The Swift dependency lock has an invalid structure.')
            pins = value.get('pins', value.get('object', {}).get('pins', []))
            if not isinstance(pins, list) or not pins:
                raise ValueError('The Swift dependency lock has no resolved pins.')
            for pin in pins:
                if not isinstance(pin, dict) or not isinstance(pin.get('state'), dict) or not re.fullmatch(
                        r'[0-9a-fA-F]{40}', str(pin['state'].get('revision', ''))):
                    raise ValueError('The Swift dependency lock has an invalid revision.')
            entries.append(file_entry(path, path.relative_to(root), root))
    if not entries:
        raise ValueError('Xcode did not retain a resolved Swift dependency lock.')
    return entries


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2) + '\n')


def snapshot(root, output):
    write_json(output, {'schemaVersion': 1, 'inputs': build_inputs(root)})


def create(root, app, input_snapshot, receipt_path, source_fingerprint):
    if not re.fullmatch(r'[0-9a-f]{64}', source_fingerprint):
        raise ValueError('The qualified source fingerprint is invalid.')
    before = json.loads(input_snapshot.read_text())
    current = build_inputs(root)
    if before.get('schemaVersion') != 1 or before.get('inputs') != current:
        raise ValueError('Native build inputs changed during qualification; rebuild.')
    receipt = {'schemaVersion': 2, 'kind': 'unsigned-ipados-qualified-app',
               'sourceFingerprint': source_fingerprint,
               'toolchain': json.loads((root / 'scripts/toolchain.json').read_text()),
               'pubspecLockSha256': next(entry['sha256'] for entry in current
                                        if entry['path'] == 'pubspec.lock'),
               'buildInputs': current, 'swiftLocks': swift_locks(root),
               'applicationFiles': tree_inventory(app),
               'nativePhysicalAcceptanceVerified': False}
    write_json(receipt_path, receipt)
    return receipt


def verify(root, receipt_path, app=None):
    receipt = json.loads(receipt_path.read_text())
    if receipt.get('schemaVersion') != 2 or receipt.get('kind') != 'unsigned-ipados-qualified-app':
        raise ValueError('Rebuild to create a current native qualification receipt.')
    if receipt.get('buildInputs') != build_inputs(root):
        raise ValueError('Native build inputs changed after qualification; rebuild.')
    if receipt.get('swiftLocks') != swift_locks(root):
        raise ValueError('Resolved Swift dependencies changed after qualification; rebuild.')
    if app is not None and receipt.get('applicationFiles') != tree_inventory(app):
        raise ValueError('Unsigned application bytes changed after qualification; rebuild.')
    return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=['snapshot', 'create', 'verify'])
    parser.add_argument('--root', type=Path, required=True)
    parser.add_argument('--snapshot', type=Path)
    parser.add_argument('--receipt', type=Path)
    parser.add_argument('--app', type=Path)
    parser.add_argument('--source-fingerprint')
    args = parser.parse_args()
    try:
        if args.operation == 'snapshot':
            if not args.snapshot: parser.error('--snapshot is required.')
            snapshot(args.root, args.snapshot)
        elif args.operation == 'create':
            if not all([args.snapshot, args.receipt, args.app, args.source_fingerprint]):
                parser.error('Creation requires --snapshot, --receipt, --app and --source-fingerprint.')
            create(args.root, args.app, args.snapshot, args.receipt, args.source_fingerprint)
        else:
            if not args.receipt: parser.error('--receipt is required.')
            verify(args.root, args.receipt, args.app)
    except (ValueError, OSError, json.JSONDecodeError):
        parser.exit(1, 'Native qualification integrity failed. Review build inputs and rebuild; no account values were logged.\n')
    print('Native qualification integrity: ' + args.operation + ' passed.')


if __name__ == '__main__':
    main()
