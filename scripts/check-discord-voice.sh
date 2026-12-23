#!/bin/bash
# Pass a booted, disposable iPad simulator UDID. No login or voice channel access.
set -euo pipefail
cd "$(dirname "$0")/.."
sim=${1:?Pass the test simulator UDID}
log=$(mktemp -d)
echo "Synthetic fixtures and probe at $log"
for n in 1 2; do
    ffmpeg -hide_banner -loglevel error -f lavfi \
      -i "sine=frequency=$((300*n)):sample_rate=48000:duration=3" \
      -af "volume=$((n==1?0:-16))dB" -map 0:a -ac 2 -c:a libopus \
      -b:a 64000 -vbr off -frame_duration 20 -f data "$log/$n.raw"
done
src=engines/ipados/Tests/HostFixtures/DiscordVoiceProbe.swift
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun --sdk iphonesimulator swiftc -parse-as-library -target arm64-apple-ios17.0-simulator -sdk "$sdk" "$src" -o "$log/voiceprobe"
xcrun simctl spawn "$sim" "$log/voiceprobe" "$log" 2>&1 | tee "$log/voice.log"
