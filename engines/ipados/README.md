# Apple native engine and test target

The distributed Flutter plugin is `ios/studio_apple/Package.swift`. Flutter 3.50 generates the sibling `FlutterFramework` package and adds the `studio-apple` product to its generated plugin package. `ios/studio_apple.podspec` is a capture-only fallback when the HaishinKit modules are unavailable; SwiftPM is the normal full-feature build path. The CocoaPods Swift language mode is 5.0, while the pinned HaishinKit 2.3.3 dependency requires an Xcode/Swift 6-capable toolchain.

The separate root `Package.swift` defines the `CaptureCore` library and the `CaptureCoreTests` XCTest target. Every Swift test under `Tests/CaptureCoreTests` is a source of that test target. The two Flutter-only source files are excluded; the tested media implementation is the same source directory used by the plugin. This test package does not link optional TDLib, which has its separate native C-ABI checks.

Use an installed **iPad iOS Simulator 17 or later** on an Apple computer:

```sh
cd engines/ipados
xcodebuild -list -json
xcodebuild -scheme CaptureCore \
  -destination 'platform=iOS Simulator,id=<installed-iPad-UDID>' \
  -derivedDataPath ../../apps/studio/build/ios/native-tests \
  -resultBundlePath ../../apps/studio/build/ios/CaptureCoreTests.xcresult \
  CODE_SIGNING_ALLOWED=NO test
```

`CaptureCore` is the product scheme Xcode generates from the package; the build script verifies it is actually listed before running tests. The result bundle path must not already exist. The top-level `scripts/build-ipados.sh` chooses an available iPad Simulator or accepts `STUDIO_TEST_SIMULATOR_UDID`, runs this native suite, prepares a genuine debug Flutter host for the Runner bundle/privacy assertions, then restores the release configuration and builds the unsigned physical-device app. `scripts/test-ipados.sh --include-runner` requests both native test entry points. The scripts fail when native tests cannot run; Flutter tests and bundle assertions do not substitute for the media fixtures. Do not use host `swift test` for this UIKit/iPad target.

The suite includes deterministic segmented-writer/video+audio fixtures, decoded boundary checks, finished-media splitting/recovery, sandbox/reference rejection, policy/metadata and overlay boundary validation. A successful Simulator test is valuable native framework evidence, but it does not establish USB capture-card support, HDMI audio routing, hardware encoder use, physical thermals, network service correctness, editor compatibility, or two-hour reliability.

Xcode creates the standalone package lock at `engines/ipados/Package.resolved`. Workspace app builds normally resolve into `apps/studio/ios/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved`; project-only builds may use the corresponding `Runner.xcodeproj/project.xcworkspace` location. Qualification must retain the actual resolved locks and revalidate them when packaging. This Linux workspace has no Apple SDK: grammar checks are not compilation, and no native test result is claimed here.
