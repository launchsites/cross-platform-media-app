import Foundation
import Security
import Testing

/// Hosted Runner assertions inspect the built application's expanded manifest,
/// not source plist text. Run through the Runner scheme on an iPad Simulator.
struct RunnerTests {
  @Test
  func builtApplicationCanRoundTripItsOwnKeychainItem() throws {
    // Exercise the hosted application's real signing/Keychain boundary without
    // accessing the production credential service or any account credential.
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "media.workspace.qa.keychain-roundtrip",
      kSecAttrAccount as String: "hosted-qa-" + UUID().uuidString,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    let expected = Data("Studio synthetic Keychain QA item".utf8)
    var addition = query
    addition[kSecValueData as String] = expected
    let added = SecItemAdd(addition as CFDictionary, nil)
    #expect(added == errSecSuccess, "Synthetic Keychain insertion failed with OSStatus \(added)")
    guard added == errSecSuccess else { return }
    defer { SecItemDelete(query as CFDictionary) }

    var lookup = query
    lookup[kSecReturnData as String] = true
    lookup[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let read = SecItemCopyMatching(lookup as CFDictionary, &item)
    #expect(read == errSecSuccess, "Synthetic Keychain read failed with OSStatus \(read)")
    #expect(item as? Data == expected)
    let deleted = SecItemDelete(query as CFDictionary)
    #expect(deleted == errSecSuccess, "Synthetic Keychain cleanup failed with OSStatus \(deleted)")
    let afterDelete = SecItemCopyMatching(lookup as CFDictionary, nil)
    #expect(afterDelete == errSecItemNotFound)
  }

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
