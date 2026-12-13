#!/usr/bin/env bash
# Ordinary unsigned IPA payload for legitimate SideStore personal signing.
set -euo pipefail
repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$(uname -s)" != Darwin ]]; then echo 'macOS with Xcode is required.' >&2; exit 1; fi
if [[ $# != 1 ]]; then echo 'Usage: package-sidestore.sh NEW_OUTPUT_DIRECTORY' >&2; exit 2; fi
output_dir="$1"
[[ ! -e "$output_dir" ]] || { echo 'Choose a new output directory.' >&2; exit 1; }
for tool in python3 ditto codesign plutil; do command -v "$tool" >/dev/null; done
# Always rebuild/qualify this tree: accepting an arbitrary old .app would lose
# correspondence between the test receipt, dependencies and bundled source.
bash "$repo_dir/scripts/build-ipados.sh"
app="$repo_dir/apps/studio/build/ios/iphoneos/Runner.app"
receipt="$repo_dir/apps/studio/build/ios/QUALIFICATION_RECEIPT.json"
python3 "$repo_dir/scripts/apple_build_receipt.py" verify --root "$repo_dir" --receipt "$receipt" --app "$app"
python3 - "$app" <<'PY'
import os,plistlib,stat,subprocess,sys
from pathlib import Path
app=Path(sys.argv[1]); info=plistlib.loads((app/'Info.plist').read_bytes())
exe=info.get('CFBundleExecutable','')
if not exe or '/' in exe or '\\' in exe or not (app/exe).is_file():raise SystemExit('Invalid application executable.')
if info.get('CFBundlePackageType')!='APPL':raise SystemExit('Expected an ordinary application bundle.')
for key in ['NSCameraUsageDescription','NSMicrophoneUsageDescription']:
 if not info.get(key):raise SystemExit('Missing capture permission description.')
if info.get('UIBackgroundModes'):raise SystemExit('Review unexpected background modes for personal signing.')
if info.get('UIDeviceFamily')!=[2]:raise SystemExit('Expected an iPad-only application bundle.')
if not info.get('CFBundleIdentifier'):raise SystemExit('Missing bundle identifier.')
for name in ['App.framework','Flutter.framework']:
 if not (app/'Frameworks'/name).is_dir():raise SystemExit('Missing Flutter runtime framework: '+name)
for base,dirs,files in os.walk(app,followlinks=False):
 for name in dirs+files:
  path=Path(base)/name
  if path.is_symlink():raise SystemExit('Review unexpected symbolic links in the unsigned app bundle.')
  if name=='embedded.mobileprovision' or name=='.env' or path.suffix.lower() in {'.p12','.pfx','.pem','.key'}:
   raise SystemExit('A provisioning profile/private-credential file is present in the unsigned bundle.')
# An unsigned app normally has no entitlement data. Reject any provisioning/
# capability residue instead of silently stripping it from a previous build.
result=subprocess.run(['codesign','-d','--entitlements',':-',str(app)],capture_output=True)
if b'<plist' in result.stdout:
 entitlements=plistlib.loads(result.stdout[result.stdout.index(b'<?xml'):])
 if entitlements:raise SystemExit('Review entitlements before preparing the unsigned SideStore IPA.')
print('Validated unsigned iPad bundle layout; personal signing is still required.')
PY
mkdir -p "$(dirname -- "$output_dir")"
stage="$(mktemp -d "$(dirname -- "$output_dir")/.sidestore-ipa.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
mkdir "$stage/Payload" "$stage/result"
ditto "$app" "$stage/Payload/Runner.app"
# Check the copied executable/resources before adding distribution notices.
python3 "$repo_dir/scripts/apple_build_receipt.py" verify --root "$repo_dir" --receipt "$receipt" --app "$stage/Payload/Runner.app"
python3 "$repo_dir/scripts/distribution_sources.py" --output "$stage/result/project-source.zip" --notices-directory "$stage/Payload/Runner.app/THIRD_PARTY_LICENSES" --dependency-source-output "$stage/result/dependency-source.zip"
cp "$receipt" "$stage/result/QUALIFICATION_RECEIPT.json"
# --keepParent gives the standard top-level Payload directory, no custom format.
ditto -c -k --keepParent "$stage/Payload" "$stage/result/media-workspace-unsigned.ipa"
python3 - "$stage/result" "$repo_dir" <<'PY'
import hashlib,json,plistlib,sys,zipfile
from datetime import datetime,timezone
from pathlib import Path
out,repo=map(Path,sys.argv[1:]);ipa=out/'media-workspace-unsigned.ipa'
with zipfile.ZipFile(ipa) as z:
 names=z.namelist()
 if not names or any(not n.startswith('Payload/') for n in names):raise SystemExit('Unexpected IPA layout.')
 if 'Payload/Runner.app/Info.plist' not in names:raise SystemExit('Missing application payload.')
 info=plistlib.loads(z.read('Payload/Runner.app/Info.plist'))
with ipa.open('rb') as f:digest=hashlib.file_digest(f,'sha256').hexdigest()
qualified=json.loads((repo/'apps/studio/build/ios/QUALIFICATION_RECEIPT.json').read_text())
with zipfile.ZipFile(out/'project-source.zip') as source_zip:source_manifest=json.loads(source_zip.read('SOURCE_MANIFEST.json'))
if source_manifest['sourceFingerprint']!=qualified['sourceFingerprint']:raise SystemExit('Source changed after qualification; rebuild before packaging.')
receipt={'sourceFingerprint':qualified['sourceFingerprint'],'schemaVersion':1,'kind':'unsigned-sidestore-ipa','createdUtc':datetime.now(timezone.utc).isoformat(),'toolchain':json.loads((repo/'scripts/toolchain.json').read_text()),'pubspecLockSha256':hashlib.sha256((repo/'pubspec.lock').read_bytes()).hexdigest(),'version':info.get('CFBundleShortVersionString'),'build':info.get('CFBundleVersion'),'bundleIdentifier':info.get('CFBundleIdentifier'),'ipaSha256':digest,'bytes':ipa.stat().st_size,'signingRequired':True,'physicalAcceptanceVerified':False,'distribution':'SideStore using the installing user\'s own legitimate Apple account; no embedded signing credentials'}
(out/'BUILD_RECEIPT.json').write_text(json.dumps(receipt,indent=2)+'\n')
PY
mkdir "$output_dir"
mv "$stage/result/"* "$output_dir/"
printf 'Unsigned IPA for personal SideStore signing: %s\n' "$output_dir"
printf '%s\n' 'This unsigned IPA is not directly installable. SideStore must legitimately sign it using your own account.'
printf '%s\n' 'Installation, seven-day renewal, app-data retention and physical recording remain unverified.'
