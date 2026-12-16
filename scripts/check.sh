#!/usr/bin/env bash
# Shared source qualification. Linux here is a test host, not a product target.
set -euo pipefail
repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_dir"
for executable in flutter dart python3 ffmpeg ffprobe; do
  command -v "$executable" >/dev/null || { echo "Missing developer tool: $executable" >&2; exit 1; }
done
# macOS exposes its default temporary folder through /var, a system symlink.
# Use the existing physical test root; injected symlinks inside fixtures must
# still be rejected by the production transfer-path checks.
if [[ "$(uname -s)" == Darwin ]]; then
  studio_test_tmpdir="$(python3 -c 'import pathlib,tempfile; print(pathlib.Path(tempfile.gettempdir()).resolve(strict=True))')"
  export TMPDIR="$studio_test_tmpdir"
fi
python3 scripts/apply_branding.py --check-version
flutter --version --machine | python3 -c '
import json,sys
expected=json.load(open("scripts/toolchain.json"))
actual=json.load(sys.stdin)
if (actual.get("frameworkVersion"),actual.get("frameworkRevision")) != (expected["flutterVersion"],expected["flutterRevision"]):
    sys.exit("Use the Flutter version and revision pinned in scripts/toolchain.json.")
print("Validated Flutter", expected["flutterVersion"], expected["flutterRevision"])
'
test -f pubspec.lock || { echo 'The committed workspace pubspec.lock is required.' >&2; exit 1; }
flutter pub get --enforce-lockfile
dart format --output=none --set-exit-if-changed \
  apps/studio/lib apps/studio/test packages \
  engines/windows/lib engines/windows/test
flutter analyze --no-pub
for package_dir in packages/core packages/database packages/storage packages/media packages/telegram packages/stream_services engines/windows; do
  # sqlite3 build hooks require the source compiler for native assets.
  (cd "$package_dir" && dart test --compiler=source --concurrency=1 test)
done
(cd apps/studio && flutter test --no-pub)
python3 -m unittest discover -s scripts/tests -v
python3 scripts/verify_media.py
python3 scripts/verify_obs_watchdog.py
