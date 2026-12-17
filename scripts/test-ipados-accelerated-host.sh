#!/usr/bin/env bash
# Mac-only generated media. Builds just the production fragment/recovery sources.
set -euo pipefail
[[ "$(uname -s)" == Darwin && $# -le 1 && "${1:-long}" =~ ^(smoke|long)$ ]] || {
  echo 'Usage on a Mac: bash scripts/test-ipados-accelerated-host.sh [smoke|long]' >&2
  exit 2
}
repo="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
native="$repo/engines/ipados/ios/studio_apple/Sources/studio_apple"
mkdir -p "$repo/.dart_tool"
run="$(mktemp -d "$repo/.dart_tool/accelerated-capture.XXXXXXXX")"
echo "Generated fixture evidence: $run"
swiftc -swift-version 5 -O -whole-module-optimization -j 1 -module-cache-path "$repo/.dart_tool/accelerated-capture-modules" \
  "$native"/{CapturePolicy,CaptureTimestampNormalizer,CaptureWriterConfiguration,FragmentStore,LocalMP4Asset,SandboxMediaValidator}.swift \
  "$repo/engines/ipados/Tests/HostFixtures/AcceleratedCapture.swift" -o "$run/capture"
"$run/capture" "${1:-long}" "$run/clean"
for recovery in crash-recover rename-recover; do
  code=0
  "$run/capture" crash-write "$run/$recovery" || code=$?
  [[ "$code" == 73 ]] || { echo "Unexpected crash worker exit: $code" >&2; exit 1; }
  "$run/capture" "$recovery" "$run/$recovery"
done
du -sh "$run"
