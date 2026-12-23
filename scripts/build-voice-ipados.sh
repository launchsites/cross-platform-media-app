#!/bin/bash
# Builds a debug Studio trial for an existing simulator or a generic iPad.
set -euo pipefail
cd "$(dirname "$0")/.."
export IPHONEOS_DEPLOYMENT_TARGET=17.0
case "${1:-}" in
  device) target=aarch64-apple-ios; sdk=iphoneos; destination='generic/platform=iOS';;
  simulator) target=aarch64-apple-ios-sim; sdk=iphonesimulator; destination="platform=iOS Simulator,id=${2:?Pass the simulator UDID}";;
  *) echo "Use simulator <UDID> or device" >&2; exit 2;;
esac
cargo build --locked --manifest-path engines/discord_voice/Cargo.toml --target "$target"
cd apps/studio
flutter build ios --config-only --debug --no-codesign --no-pub --dart-define=STUDIO_VOICE_TRIAL=true
pkg=ios/Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage/Package.swift
if [[ -f $pkg ]]; then
  sed -i '' 's/\.iOS("15.0")/.iOS("17.0")/' "$pkg"
fi
xcodebuild -hideShellScriptEnvironment -workspace ios/Runner.xcworkspace -scheme Runner \
  -configuration Debug -sdk "$sdk" -destination "$destination" \
  -clonedSourcePackagesDirPath "$PWD/../../build/ios/SourcePackages" \
  -onlyUsePackageVersionsFromResolvedFile ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  STUDIO_NATIVE_VOICE=yes IPHONEOS_DEPLOYMENT_TARGET=17.0 FLUTTER_TARGET=lib/main.dart \
  FLUTTER_BUILD_MODE=debug build
