#!/bin/bash
# Opt-in generated audio + video. The only receiver is on the Mac loopback interface.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
sim=${1:?Specify the UDID of an already booted iPad simulator}
case "${2:-30}" in
  30) mode=smoke ;;
  60) mode=smoke60Simple ;;
  noise60) mode=smoke60 ;;
  *) echo 'Choose 30, 60 or noise60' >&2; exit 2 ;;
esac
xcrun simctl getenv "$sim" SIMULATOR_MODEL_IDENTIFIER | grep -q '^iPad'
pkg="$PWD/build/ios/SourcePackages"
build="${STUDIO_LOOPBACK_BUILD:-$PWD/build/stream-loopback}"
mkdir -p "$build"
result=$(mktemp -d "$build/run-XXXXXX")
echo "Streaming logs and generated media in $result"
cd engines/ipados
args=(-scheme CaptureCore -hideShellScriptEnvironment -destination "platform=iOS Simulator,id=$sim"
  -derivedDataPath "$build" -clonedSourcePackagesDirPath "$pkg" -skipPackageUpdates
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile -jobs 2
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO
  -only-testing:CaptureCoreTests/NativePipelineStressTests)
xcodebuild "${args[@]}" build-for-testing >"$result/build.log" 2>&1
port=$(python3 -c "import socket; s=socket.socket(); s.bind(('127.0.0.1',0)); print(s.getsockname()[1])")
ffmpeg -nostdin -v warning -listen 1 -timeout 100 -i "rtmp://127.0.0.1:$port/live/generated" -c copy "$result/live.flv" >"$result/receiver.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT
TEST_RUNNER_STUDIO_NATIVE_STRESS="$mode" TEST_RUNNER_STUDIO_TEST_LOOPBACK_PORT="$port" \
  xcodebuild "${args[@]}" -resultBundlePath "$result/combined.xcresult" test-without-building >"$result/test.log" 2>&1
wait "$pid"
trap - EXIT
grep -q 'Loopback stream results' "$result/test.log"
ffmpeg -v error -xerror -i "$result/live.flv" -map 0:v -map 0:a -f null -
ffprobe -v error -count_frames -show_entries stream=codec_name,width,height,nb_read_frames:format=duration,size -of json "$result/live.flv" >"$result/decoded.json"
python3 - "$result/decoded.json" "$mode" <<'PY'
import json,sys
payload=json.load(open(sys.argv[1]))
streams={s['codec_name']:s for s in payload['streams']}
video=streams['h264']
assert (video['width'],video['height'])==(1280,720)
assert int(video['nb_read_frames']) >= (870 if sys.argv[2]=='smoke' else 1740)
assert int(streams['aac']['nb_read_frames']) > 1300
assert 29 <= float(payload['format']['duration']) <= 31
print(payload)
PY
