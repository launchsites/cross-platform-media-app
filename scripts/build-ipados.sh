#!/usr/bin/env bash
# Produces an unsigned physical-device .app, not an installable/signed IPA.
set -euo pipefail
repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_dir"
if [[ "$(uname -s)" != Darwin ]]; then
  echo 'An Apple computer with Xcode is required to build the iPadOS app.' >&2
  exit 1
fi
for executable in flutter dart python3 ffmpeg ffprobe xcodebuild xcrun; do
  command -v "$executable" >/dev/null || { echo "Missing developer tool: $executable" >&2; exit 1; }
done
python3 scripts/apply_branding.py --check-version
xcode-select -p >/dev/null
xcrun --find swift >/dev/null
xcodebuild -version
# Shared transfer fixtures reject symbolic-link ancestors. Use macOS's physical
# temporary root without relaxing the production path validation.
studio_test_tmpdir="$(python3 -c 'import pathlib,tempfile; print(pathlib.Path(tempfile.gettempdir()).resolve(strict=True))')"
export TMPDIR="$studio_test_tmpdir"
# Host-only tools exercise ingestion tests; these are never bundled into iPadOS.
ffmpeg -version
ffprobe -version
flutter --version --machine | python3 -c '
import json,sys
expected=json.load(open("scripts/toolchain.json"))
actual=json.load(sys.stdin)
if (actual.get("frameworkVersion"),actual.get("frameworkRevision")) != (expected["flutterVersion"],expected["flutterRevision"]):
    sys.exit("Use the Flutter version and revision pinned in scripts/toolchain.json.")
'
test -f pubspec.lock || { echo 'The committed workspace pubspec.lock is required.' >&2; exit 1; }
# Registered application IDs belong to the distributor. A missing private input
# explicitly resets prior build definitions instead of reusing stale credentials.
account_input="${STUDIO_ACCOUNT_CONFIG:-$repo_dir/docs/SERVICE_ACCOUNT_CONFIG.example.json}"
python3 scripts/prepare_account_config.py --input "$account_input"
account_defines="$repo_dir/.dart_tool/account-defines.json"
telegram_enabled="$(python3 - "$account_defines" <<'ACCOUNT'
import json,sys
print('true' if json.load(open(sys.argv[1])).get('TELEGRAM_API_ID') else 'false')
ACCOUNT
)"
framework_dir="$repo_dir/engines/ipados/ios/studio_apple/Frameworks/TDJson.xcframework"
if [[ -n "${STUDIO_TDLIB_DIRECTORY:-}" ]]; then
  python3 scripts/prepare_tdlib_apple.py --input "$STUDIO_TDLIB_DIRECTORY"
elif [[ "$telegram_enabled" == true || -e "$framework_dir" ]]; then
  echo 'Supply STUDIO_TDLIB_DIRECTORY with the validated pinned Apple build output; configured or previously linked Telegram cannot silently omit native verification.' >&2
  exit 1
fi
flutter config --enable-swift-package-manager
flutter pub get --enforce-lockfile
# The pinned Flutter implementation performs project/SwiftPM preparation before
# returning from --config-only. Resolve both dependency graphs before binding
# source hashes, so a first build can retain its genuine locks without failing
# solely because Xcode generated them during compilation.
(cd apps/studio && flutter build ios --config-only --release --no-codesign --no-pub --dart-define-from-file="$account_defines")
xcodebuild -hideShellScriptEnvironment -workspace "$repo_dir/apps/studio/ios/Runner.xcworkspace" -scheme Runner -resolvePackageDependencies
(cd engines/ipados && xcodebuild -hideShellScriptEnvironment -resolvePackageDependencies)
input_snapshot="$repo_dir/.dart_tool/apple-build-inputs.json"
python3 scripts/apple_build_receipt.py snapshot --root "$repo_dir" --snapshot "$input_snapshot"
source_before="$(python3 scripts/distribution_sources.py --fingerprint-only)"
dart format --output=none --set-exit-if-changed \
  apps/studio/lib apps/studio/test packages \
  engines/windows/lib engines/windows/test
flutter analyze --no-pub
for package_dir in packages/core packages/database packages/storage packages/media packages/telegram packages/stream_services engines/windows; do
  (cd "$package_dir" && dart test --compiler=source --concurrency=1 test)
done
(cd apps/studio && flutter test --no-pub)
python3 -m unittest discover -s scripts/tests -v
bash scripts/test-ipados.sh --include-runner
(cd apps/studio && flutter build ios --release --no-codesign --no-pub --dart-define-from-file="$account_defines")
app_dir="$repo_dir/apps/studio/build/ios/iphoneos/Runner.app"
test -d "$app_dir" || { echo 'Xcode did not produce the expected device application.' >&2; exit 1; }
if [[ "$telegram_enabled" == true ]]; then
  # Verify actual final symbol exports without restricting unrelated FFI symbols.
  xcrun nm -gU "$app_dir/Runner" | python3 -c '
import sys
symbols={line.split()[-1] for line in sys.stdin if line.split()}
required={"_td_json_client_"+s for s in ("create","send","receive","execute","destroy")}
if not required.issubset(symbols): sys.exit("The built application does not export the required TDLib C ABI.")
print("Verified retained TDLib symbols in the actual application.")
'
fi
echo "Unsigned development application: $app_dir"
echo 'This output cannot be installed until legitimately signed.'
echo 'Use Xcode with your own team/bundle identifier for a device build, or archive/export with an appropriate provisioning profile.'
echo 'SideStore installation and renewal, external capture hardware, and long-session reliability still require physical validation.'

source_after="$(python3 scripts/distribution_sources.py --fingerprint-only)"
[[ "$source_before" == "$source_after" ]] || { echo 'Source changed during native qualification. Review generated changes and rebuild.' >&2; exit 1; }
python3 scripts/apple_build_receipt.py create --root "$repo_dir" \
  --snapshot "$input_snapshot" --app "$app_dir" \
  --source-fingerprint "$source_after" \
  --receipt "$repo_dir/apps/studio/build/ios/QUALIFICATION_RECEIPT.json"
