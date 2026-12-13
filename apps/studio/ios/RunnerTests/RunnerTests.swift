import Foundation
import Testing

/// Hosted Runner assertions inspect the built application's expanded manifest,
/// not source plist text. Run through the Runner scheme on an iPad Simulator.
struct RunnerTests {
  @Test
  func builtApplicationHasExplicitCapturePrivacyAndIPadScope() throws {
    let bundle = Bundle.main
    #expect(bundle.bundleURL.pathExtension == "app")
    for key in ["NSCameraUsageDescription", "NSMicrophoneUsageDescription"] {
      let explanation = try #require(bundle.object(forInfoDictionaryKey: key) as? String)
      #expect(!explanation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    let families = try #require(bundle.object(forInfoDictionaryKey: "UIDeviceFamily") as? [Int])
    #expect(families == [2])
    let name = try #require(bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
    #expect(!name.isEmpty)
    #expect(!name.contains("$("))
  }

  @Test
  func builtApplicationExposesExportsWithoutBackgroundCaptureModes() {
    let bundle = Bundle.main
    #expect(bundle.object(forInfoDictionaryKey: "UIFileSharingEnabled") as? Bool == true)
    #expect(bundle.object(forInfoDictionaryKey: "LSSupportsOpeningDocumentsInPlace") as? Bool == true)
    #expect((bundle.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []).isEmpty)
  }
}
