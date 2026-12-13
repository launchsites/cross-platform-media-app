#!/usr/bin/env python3
"""Create a deterministic project source snapshot and resolved dependency notices.

This does not claim to manufacture native upstream corresponding-source archives:
FFmpeg source is separately required by the Windows media manifest, and the
selected OBS/Flutter/native release provenance remains in the release ledger.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath, PureWindowsPath
import re
import shutil
from urllib.parse import unquote, urljoin, urlsplit
import zipfile

ROOT = Path(__file__).resolve().parents[1]
TOP = {'apps', 'packages', 'engines', 'scripts', 'packaging', 'branding', 'docs', 'tests', '.github', 'third_party'}
SKIP = {'.git', '.dart_tool', 'build', 'ephemeral', '.symlinks', '.plugin_symlinks', '__pycache__', 'Pods', 'node_modules', 'artifacts', 'xcuserdata', 'Frameworks'}
STAGE_PREFIXES = ('.sidestore-ipa.', '.ipad-archive.', '.installer-', '.windows-dist-', '.update-')
SKIP_FILES = {'.flutter-plugins-dependencies', 'Generated.xcconfig', 'flutter_export_environment.sh', 'local.properties', '.DS_Store', 'Accounts.xcconfig'}

def source_files():
    for p in sorted(ROOT.rglob('*')):
        relative = p.relative_to(ROOT)
        if any(part in SKIP or part.startswith(STAGE_PREFIXES) for part in relative.parts) or p.name in SKIP_FILES or p.name.endswith('.owner.lock'):
            continue
        if len(relative.parts) > 1 and relative.parts[0] not in TOP:
            continue
        if p.is_symlink():
            raise ValueError(f'Source contains an unexpected link: {relative}')
        if not p.is_file():
            continue
        if p.suffix.lower() in {'.p12', '.pfx', '.pem', '.key', '.ipa', '.exe', '.mp4', '.mkv', '.wav', '.sqlite', '.zip'} or p.name == '.env':
            raise ValueError(f'Remove private/build/media input before source distribution: {relative}')
        yield p

def inventory():
    return [{'path': p.relative_to(ROOT).as_posix(), 'sha256': hashlib.sha256(p.read_bytes()).hexdigest(), 'bytes': p.stat().st_size, 'executable': bool(p.stat().st_mode & 0o111)} for p in source_files()]

def fingerprint(entries):
    return hashlib.sha256(json.dumps(entries, sort_keys=True, separators=(',', ':')).encode()).hexdigest()

def package_root(config_uri, root_uri, *, windows=os.name == 'nt'):
    """Resolve a Dart package_config file URI, including Windows drives and UNC."""
    uri = urlsplit(urljoin(config_uri, root_uri))
    if uri.scheme != 'file' or uri.query or uri.fragment:
        raise ValueError('Expected a Dart package root file URI.')
    local = not uri.netloc or uri.netloc.lower() == 'localhost'
    path = unquote(uri.path)
    if windows:
        if not local:
            path = f'//{uri.netloc}{path}'
        elif re.match(r'^/[a-zA-Z]:/', path):
            path = path[1:]
        result = PureWindowsPath(path)
    else:
        if not local:
            raise ValueError('A local package path is required on this build host.')
        result = PurePosixPath(path)
    if not result.is_absolute():
        raise ValueError('Expected an absolute Dart package path.')
    return result

def notices(destination):
    destination.mkdir(parents=True, exist_ok=False)
    config = json.loads((ROOT / '.dart_tool/package_config.json').read_text(encoding='utf-8'))
    base = (ROOT / '.dart_tool/package_config.json').as_uri()
    result = []
    for item in config['packages']:
        root = Path(package_root(base, item['rootUri']))
        pubspec = root / 'pubspec.yaml'
        version = re.search(r'^version:\s*[\'\"]?([^\s\'\"]+)', pubspec.read_text(encoding='utf-8'), re.MULTILINE) if pubspec.exists() else None
        files = [p for p in root.iterdir() if p.is_file() and (p.name.upper().startswith('LICENSE') or p.name.upper().startswith('NOTICE'))]
        # Original workspace packages use the root project grant.
        if root.is_relative_to(ROOT):
            files = [ROOT / 'LICENSE', ROOT / 'third_party/licenses/GPL-3.0.txt']
        if not files:
            # SDK packages may inherit the top-level SDK repository licence.
            for parent in root.parents:
                inherited = parent / 'LICENSE'
                if inherited.is_file():
                    files = [inherited]
                    break
        if not files:
            raise ValueError(f'No licence text found for resolved package: {item["name"]}')
        package_dir = destination / item['name']
        package_dir.mkdir()
        for source in files:
            shutil.copyfile(source, package_dir / source.name)
        result.append({'package': item['name'], 'version': version.group(1) if version else 'SDK', 'licenseFiles': [f'{item["name"]}/{p.name}' for p in files]})
    shutil.copytree(ROOT / 'third_party/licenses', destination / 'native')
    (destination / 'RESOLVED_PACKAGES.json').write_text(json.dumps({'schemaVersion': 1, 'packages': result, 'scope': 'Resolved Dart/Flutter packages including development dependencies. Native release sources are separately required.'}, indent=2) + '\n')

def dependency_sources(destination):
    config_path = ROOT / '.dart_tool/package_config.json'
    config = json.loads(config_path.read_text(encoding='utf-8'))
    packages = []
    with zipfile.ZipFile(destination, 'x', compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
        for item in config['packages']:
            root = Path(package_root(config_path.as_uri(), item['rootUri']))
            if root.is_relative_to(ROOT):
                continue
            entries = []
            for file in sorted(root.rglob('*')):
                relative = file.relative_to(root)
                if any(part in SKIP for part in relative.parts):
                    continue
                if file.is_symlink():
                    raise ValueError('Review a symlink in dependency source: ' + item['name'])
                if not file.is_file():
                    continue
                data = file.read_bytes()
                name = 'packages/' + item['name'] + '/' + relative.as_posix()
                info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
                info.compress_type = zipfile.ZIP_DEFLATED
                info.external_attr = (0o100755 if file.stat().st_mode & 0o111 else 0o100644) << 16
                archive.writestr(info, data)
                entries.append({'path': relative.as_posix(), 'bytes': len(data), 'sha256': hashlib.sha256(data).hexdigest()})
            packages.append({'name': item['name'], 'files': entries})
        archive.writestr('DEPENDENCY_SOURCES.json', json.dumps({'schemaVersion': 1, 'packages': packages, 'scope': 'Resolved hosted Dart packages and installed SDK framework package sources, including development packages. Native SDK and Swift resolver sources require their separate release provenance.'}, indent=2))

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--fingerprint-only', action='store_true')
    parser.add_argument('--output', type=Path)
    parser.add_argument('--notices-directory', type=Path)
    parser.add_argument('--dependency-source-output', type=Path)
    args = parser.parse_args()
    entries = inventory()
    digest = fingerprint(entries)
    if args.fingerprint_only:
        print(digest)
    else:
        if args.output is None or args.output.exists():
            parser.error('Choose a new --output ZIP path.')
        with zipfile.ZipFile(args.output, 'x', compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
            def write(name, data, executable=False):
                info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
                info.compress_type = zipfile.ZIP_DEFLATED
                info.external_attr = (0o100755 if executable else 0o100644) << 16
                archive.writestr(info, data)
            for entry in entries:
                write('source/' + entry['path'], (ROOT / entry['path']).read_bytes(), entry['executable'])
            write('SOURCE_MANIFEST.json', json.dumps({'schemaVersion': 1, 'sourceFingerprint': digest, 'files': entries}, indent=2))
        if args.notices_directory:
            notices(args.notices_directory)
        if args.dependency_source_output:
            dependency_sources(args.dependency_source_output)
        print(json.dumps({'sourceFingerprint': digest, 'files': len(entries)}))
