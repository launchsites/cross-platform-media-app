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
# SimulatorTrampoline/xctest has a separate macOS privacy attribution from the
# invoking shell. Loading bundles or symbolication objects from a checkout in
# Documents/Downloads can therefore wait indefinitely for broad folder access.
# Keep native build products in the physical per-user cache, as Xcode normally
# does, while retaining reviewable xcresults beneath the checkout's build folder.
derived_root="$(python3 - "$repo_dir" "${STUDIO_TEST_DERIVED_DATA_ROOT:-}" <<'PY'
import hashlib,pathlib,subprocess,sys
if sys.argv[2]:
    root=pathlib.Path(sys.argv[2]).expanduser()
    if not root.is_absolute():sys.exit('STUDIO_TEST_DERIVED_DATA_ROOT must be absolute.')
else:
    cache=subprocess.check_output(['getconf','DARWIN_USER_CACHE_DIR'],text=True).strip()
    if not cache:sys.exit('Unable to locate the user-owned Apple cache directory.')
    root=pathlib.Path(cache)/'studio-native-tests'/hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16]
print(root.resolve())
PY
)"
test_jobs="${STUDIO_TEST_BUILD_JOBS:-2}"
[[ "$test_jobs" =~ ^([1-9]|[12][0-9]|3[0-2])$ ]] || { echo 'STUDIO_TEST_BUILD_JOBS must be 1 through 32.' >&2; exit 2; }
studio_test_arch="$(uname -m)"
mkdir -p "$derived_root"
printf 'Native test build cache: %s\n' "$derived_root"
cd "$repo_dir/engines/ipados"
xcodebuild -hideShellScriptEnvironment -list -json | python3 -c '
import json,sys
data=json.load(sys.stdin)
schemes=[s for section in data.values() if isinstance(section,dict) for s in section.get("schemes",[])]
if "CaptureCore" not in schemes:sys.exit("Xcode did not expose the CaptureCore native test scheme.")
'
results="$repo_dir/apps/studio/build/ios/native-test-results"
mkdir -p "$results"
result_dir="$(mktemp -d "$results/run.XXXXXXXX")"
xcodebuild -hideShellScriptEnvironment -scheme CaptureCore -destination "platform=iOS Simulator,id=$destination" \
  -derivedDataPath "$derived_root/native-tests" -jobs "$test_jobs" \
  -resultBundlePath "$result_dir/CaptureCoreTests.xcresult" \
  ARCHS="$studio_test_arch" ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO test
printf 'Native XCTest results: %s\n' "$result_dir/CaptureCoreTests.xcresult"
if [[ "$include_runner" == --include-runner ]]; then
  command -v flutter >/dev/null
  account_defines="$repo_dir/.dart_tool/account-defines.json"
  [[ -f "$account_defines" ]] || { echo 'Prepare build inputs with scripts/build-ipados.sh first.' >&2; exit 1; }
  # Prepare a genuine simulator/debug Flutter host for the Runner bundle tests.
  # The caller subsequently rebuilds the release/device configuration.
  (cd "$repo_dir/apps/studio" && flutter build ios --config-only --simulator --debug --no-codesign --no-pub --dart-define-from-file="$account_defines")
  # The Simulator application needs an ordinary Xcode ad hoc bundle signature
  # for its private Keychain access. A linker-only signature from disabling all
  # signing renders the UI but makes SecItem calls fail with -34018. Local
  # signing uses no developer certificate/team; the device build stays unsigned.
  xcodebuild -hideShellScriptEnvironment -workspace "$repo_dir/apps/studio/ios/Runner.xcworkspace" -scheme Runner \
    -configuration Debug -destination "platform=iOS Simulator,id=$destination" \
    -derivedDataPath "$derived_root/runner-tests" -jobs "$test_jobs" \
    -resultBundlePath "$result_dir/RunnerTests.xcresult" \
    ARCHS="$studio_test_arch" ONLY_ACTIVE_ARCH=YES FLUTTER_BUILD_MODE=debug \
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- test
  printf 'Hosted application test results: %s\n' "$result_dir/RunnerTests.xcresult"
fi
printf '%s\n' 'Simulator tests do not verify capture cards, hardware encoding or physical performance.'
