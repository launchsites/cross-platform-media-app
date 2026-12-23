#!/bin/bash
# Run with a booted arm64 simulator UDID. Synthetic, offline media only.
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"
xcrun --sdk iphonesimulator clang -fobjc-arc -target arm64-apple-ios17.0-simulator \
  -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
  -framework Foundation -framework AVFoundation -framework CoreMedia \
  -I"$src/.." -o LocalMux "$src/mux.m"
ffmpeg -v error -nostdin -f lavfi -i testsrc2=size=128x96:duration=5 \
  -f lavfi -i sine=duration=5 -c:v libx264 -threads 1 -c:a aac original.mp4
ffmpeg -v error -nostdin -i original.mp4 -map 0:v -c copy picture.mp4
ffmpeg -v error -nostdin -i original.mp4 -map 0:a -c copy audio.m4a
xcrun simctl spawn "${1:?supply a booted simulator ID}" "$PWD/LocalMux" \
    "$PWD/picture.mp4" "$PWD/audio.m4a" "$PWD/retry.mp4"
for f in original.mp4 retry.mp4; do
    ffmpeg -v error -i "$f" -map 0:v -map 0:a -c copy -f streamhash -hash sha256 - > "$f.digest"
    ffprobe -v error -show_entries stream=codec_name,start_time,duration,nb_frames -of compact "$f" > "$f.timing"
done
cmp original.mp4.digest retry.mp4.digest
cmp original.mp4.timing retry.mp4.timing
echo 'Both encoded streams and their timing matched.'
