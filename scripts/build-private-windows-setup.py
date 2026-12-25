"""Wrap a qualified, private Windows payload. Never publish the resulting installer."""
from pathlib import Path
import argparse
import base64
import re
import shutil
import subprocess

repo = Path(__file__).resolve().parents[1]
windows = repo / 'packaging/windows'
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('payload', type=Path)
parser.add_argument('modulus', type=Path, help='Base64 RSA-3072 public modulus, exponent 65537')
parser.add_argument('destination', type=Path)
args = parser.parse_args()
root = args.destination.resolve()
source = args.payload.resolve()
if source in root.parents or root.exists():
    parser.error('Use a fresh destination outside the payload.')
if len(base64.b64decode(args.modulus.read_text().strip(), validate=True)) != 384:
    parser.error('Expected a 3072-bit public modulus.')
manifest = (source / 'RELEASE.psd1').read_text(encoding='utf-8-sig')
version = re.search(r"(?m)^Version = '([0-9]{1,4}(?:\.[0-9]{1,4}){3})'$", manifest)
if not version or not (source / 'tools/tdlib/studio-registration.json').is_file():
    parser.error('Expected a versioned private Studio build with local registration.')
number = version[1]
for path in source.rglob('*'):
    if path.is_symlink() or not re.fullmatch(r'[a-zA-Z0-9_. ()+/\-]+', path.relative_to(source).as_posix()):
        parser.error('Unsupported input path.')
root.mkdir(mode=0o700, parents=True)
shutil.copytree(source, root / 'payload')
maintenance = root / 'maintenance'
maintenance.mkdir()
for script in ('update-common', 'install-guard', 'online-update', 'check-update', 'update-apply', 'update-rollback'):
    folder = repo / 'scripts' if script in ('update-apply', 'update-rollback') else windows
    shutil.copyfile(folder / (script + '.ps1'), maintenance / (script + '.ps1'))
shutil.copyfile(args.modulus, maintenance / 'publisher.modulus')
shutil.copyfile(repo / 'apps/studio/windows/runner/resources/app_icon.ico', root / 'app.ico')
with (root / 'remove.nsh').open('w') as out:
    for folder, prefix in [('payload', 'versions/' + number), ('maintenance', 'maintenance')]:
        for path in sorted((root / folder).rglob('*'), reverse=True):
            relative = (Path(prefix) / path.relative_to(root / folder)).as_posix().replace('/', chr(92))
            print(('Delete' if path.is_file() else 'RMDir') + ' "$INSTDIR\\' + relative + '"', file=out)
for script in ('update-launcher.nsi', 'private-setup.nsi'):
    shutil.copyfile(windows / script, root / script)
    subprocess.run(['makensis', '-V2', '-DVERSION=' + number, script], cwd=root, check=True)
