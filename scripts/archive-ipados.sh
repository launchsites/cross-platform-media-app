#!/usr/bin/env bash
# Archive/export only with a legitimate caller-selected signing configuration.
set -euo pipefail
repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$(uname -s)" != Darwin ]]; then echo 'macOS and Xcode are required.' >&2; exit 1; fi
if [[ $# != 3 ]]; then
  echo 'Usage: archive-ipados.sh EXPORT_OPTIONS_PLIST OUTPUT_DIRECTORY TEAM_ID' >&2
  echo 'Use an ExportOptions.plist reviewed/exported by the installed Xcode; no guessed signing profile is supplied.' >&2
  exit 2
fi
export_options="$1"
output_dir="$2"
team_id="$3"
[[ -f "$export_options" && ! -L "$export_options" ]] || { echo 'A regular ExportOptions.plist is required.' >&2; exit 1; }
[[ ! -e "$output_dir" ]] || { echo 'Choose a new output directory.' >&2; exit 1; }
[[ "$team_id" =~ ^[A-Z0-9]{10}$ ]] || { echo 'Invalid Apple team ID.' >&2; exit 1; }
for tool in flutter xcodebuild codesign plutil shasum python3; do command -v "$tool" >/dev/null; done
plutil -lint "$export_options"
# Full shared/native qualification runs first; does not sign or contact an account.
bash "$repo_dir/scripts/build-ipados.sh"
receipt="$repo_dir/apps/studio/build/ios/QUALIFICATION_RECEIPT.json"
python3 "$repo_dir/scripts/apple_build_receipt.py" verify --root "$repo_dir" --receipt "$receipt" \
  --app "$repo_dir/apps/studio/build/ios/iphoneos/Runner.app"
mkdir -p "$(dirname -- "$output_dir")"
archive_stage="$(mktemp -d "$(dirname -- "$output_dir")/.ipad-archive.XXXXXXXX")"
trap 'rm -rf -- "$archive_stage"' EXIT
xcodebuild -hideShellScriptEnvironment -workspace "$repo_dir/apps/studio/ios/Runner.xcworkspace" -scheme Runner \
  -configuration Release -destination 'generic/platform=iOS' \
  -archivePath "$archive_stage/Runner.xcarchive" \
  DEVELOPMENT_TEAM="$team_id" CODE_SIGN_STYLE=Automatic archive
# Account provisioning is configured in Xcode. No automatic credential entry,
# API key files, account downloads or entitlement changes are performed here.
xcodebuild -hideShellScriptEnvironment -exportArchive -archivePath "$archive_stage/Runner.xcarchive" \
  -exportOptionsPlist "$export_options" -exportPath "$archive_stage/export"
app_path="$archive_stage/Runner.xcarchive/Products/Applications/Runner.app"
codesign --verify --deep --strict "$app_path"
# Signing changes the archived application, so compare the immutable build
# inputs/dependency closure rather than its bytes with the unsigned application.
python3 "$repo_dir/scripts/apple_build_receipt.py" verify --root "$repo_dir" --receipt "$receipt"
mkdir "$archive_stage/result"
mv "$archive_stage/Runner.xcarchive" "$archive_stage/result/Runner.xcarchive"
mv "$archive_stage/export" "$archive_stage/result/export"
cp "$export_options" "$archive_stage/result/ExportOptions.plist"
python3 "$repo_dir/scripts/distribution_sources.py" --output "$archive_stage/result/project-source.zip" --notices-directory "$archive_stage/result/THIRD_PARTY_LICENSES" --dependency-source-output "$archive_stage/result/dependency-source.zip"
xcodebuild -version > "$archive_stage/result/XCODE_VERSION.txt"
cp "$receipt" "$archive_stage/result/QUALIFICATION_RECEIPT.json"
python3 - "$archive_stage/result" "$repo_dir" <<'PY'
import hashlib,json,sys,zipfile
from pathlib import Path
root=Path(sys.argv[1]);repo=Path(sys.argv[2])
qualified=json.loads((repo/'apps/studio/build/ios/QUALIFICATION_RECEIPT.json').read_text())
with zipfile.ZipFile(root/'project-source.zip') as source_zip:source_manifest=json.loads(source_zip.read('SOURCE_MANIFEST.json'))
if source_manifest['sourceFingerprint']!=qualified['sourceFingerprint']:raise SystemExit('Source changed after qualification; rebuild before archiving.')
ipas=list((root/'export').glob('*.ipa'))
if not ipas:raise SystemExit('Xcode did not export an IPA; inspect the archive using Organizer.')
files=[{'path':str(p.relative_to(root)), 'bytes':p.stat().st_size,'sha256':hashlib.file_digest(p.open('rb'),'sha256').hexdigest()} for p in ipas]
(root/'ARTIFACTS.json').write_text(json.dumps({'schemaVersion':1,'sourceFingerprint':qualified['sourceFingerprint'],'kind':'signed-ipados-export','files':files,'physicalAcceptanceVerified':False},indent=2)+'\n')
PY
mkdir "$output_dir"
mv "$archive_stage/result/"* "$output_dir/"
printf 'Signed Xcode archive/export: %s\n' "$output_dir"
printf '%s\n' 'Installation, signing renewal, capture hardware and long sessions still require physical validation.'
