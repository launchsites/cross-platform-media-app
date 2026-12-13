#!/usr/bin/env bash
# Actual native tests on an iPad simulator; never proof of physical UVC capture.
set -euo pipefail
repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
[[ "$(uname -s)" == Darwin ]] || { echo 'Native tests require macOS and Xcode.' >&2; exit 1; }
if [[ $# -gt 1 || ( $# -eq 1 && "${1:-}" != --include-runner ) ]]; then
  echo 'Usage: test-ipados.sh [--include-runner]' >&2; exit 2
fi
include_runner="${1:-}"
for tool in xcodebuild xcrun python3; do command -v "$tool" >/dev/null; done
destination="$(xcrun simctl list devices available --json | python3 "$repo_dir/scripts/apple_test_destination.py")"
cd "$repo_dir/engines/ipados"
xcodebuild -list -json | python3 -c '
import json,sys
data=json.load(sys.stdin)
schemes=[s for section in data.values() if isinstance(section,dict) for s in section.get("schemes",[])]
if "CaptureCore" not in schemes:sys.exit("Xcode did not expose the CaptureCore native test scheme.")
'
results="$repo_dir/apps/studio/build/ios/native-test-results"
mkdir -p "$results"
result_dir="$(mktemp -d "$results/run.XXXXXXXX")"
xcodebuild -scheme CaptureCore -destination "platform=iOS Simulator,id=$destination" \
  -derivedDataPath "$repo_dir/apps/studio/build/ios/native-tests" \
  -resultBundlePath "$result_dir/CaptureCoreTests.xcresult" CODE_SIGNING_ALLOWED=NO test
printf 'Native XCTest results: %s\n' "$result_dir/CaptureCoreTests.xcresult"
if [[ "$include_runner" == --include-runner ]]; then
  command -v flutter >/dev/null
  account_defines="$repo_dir/.dart_tool/account-defines.json"
  [[ -f "$account_defines" ]] || { echo 'Prepare build inputs with scripts/build-ipados.sh first.' >&2; exit 1; }
  # Prepare a genuine simulator/debug Flutter host for the Runner bundle tests.
  # The caller subsequently rebuilds the release/device configuration.
  (cd "$repo_dir/apps/studio" && flutter build ios --config-only --simulator --debug --no-codesign --no-pub --dart-define-from-file="$account_defines")
  xcodebuild -workspace "$repo_dir/apps/studio/ios/Runner.xcworkspace" -scheme Runner \
    -configuration Debug -destination "platform=iOS Simulator,id=$destination" \
    -derivedDataPath "$repo_dir/apps/studio/build/ios/runner-tests" \
    -resultBundlePath "$result_dir/RunnerTests.xcresult" \
    FLUTTER_BUILD_MODE=debug CODE_SIGNING_ALLOWED=NO test
  printf 'Hosted application test results: %s\n' "$result_dir/RunnerTests.xcresult"
fi
printf '%s\n' 'Simulator tests do not verify capture cards, hardware encoding or physical performance.'
