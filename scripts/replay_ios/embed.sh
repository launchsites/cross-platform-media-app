#!/bin/bash
set -eo pipefail
cd "$PROJECT_DIR"
source StudioReplay/Python.xcframework/build/utils.sh
export EXPANDED_CODE_SIGN_IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"
export ARCHS=arm64
install_python StudioReplay/Python.xcframework
case "$PLATFORM_NAME" in
   iphonesimulator) SLICE=ios-arm64_x86_64-simulator; target=arm64-apple-ios17.0-simulator;;
   iphoneos) SLICE=ios-arm64; target=arm64-apple-ios17.0;;
   *) exit 1;;
esac
base="$PROJECT_DIR/StudioReplay/Python.xcframework/$SLICE"
out="$CODESIGNING_FOLDER_PATH/Frameworks"
mkdir -p "$out/StudioReplay.framework" "$CODESIGNING_FOLDER_PATH/python/packages"
cp StudioReplay/yt-dlp.zip "$CODESIGNING_FOLDER_PATH/python/"
cp StudioReplay/studio_replay.py StudioReplay/studio_ts.py "$CODESIGNING_FOLDER_PATH/python/packages/"
ditto StudioReplay/packages "$CODESIGNING_FOLDER_PATH/python/packages"
rsync -a --exclude Headers "$base/Python.framework/" "$out/Python.framework/"
if [[ "$PLATFORM_NAME" == iphonesimulator ]]; then
  xcrun lipo "$base/Python.framework/Python" -thin arm64 -output "$out/Python.framework/Python"
fi
xcrun --sdk "$PLATFORM_NAME" clang -fobjc-arc -target "$target" -isysroot "$(xcrun --sdk "$PLATFORM_NAME" --show-sdk-path)" -I"$base/Python.framework/Headers" -F"$base" -framework Python -framework UIKit -framework Foundation -framework AVFoundation -framework CoreMedia -dynamiclib -install_name @rpath/StudioReplay.framework/StudioReplay -o "$out/StudioReplay.framework/StudioReplay" StudioReplay/StudioReplay.m
cp StudioReplay/Info.plist "$out/StudioReplay.framework/"
for framework in Python StudioReplay; do
  codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --timestamp=none "$out/$framework.framework"
done
