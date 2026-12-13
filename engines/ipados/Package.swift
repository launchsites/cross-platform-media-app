// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CaptureCore",
    platforms: [.iOS(.v17)],
    products: [.library(name: "CaptureCore", targets: ["CaptureCore"])],
    dependencies: [
        .package(url: "https://github.com/HaishinKit/HaishinKit.swift", exact: "2.3.3"),
        .package(url: "https://github.com/shogo4405/Logboard.git", exact: "2.6.0")
    ],
    targets: [
        .target(name: "CaptureCore", dependencies: [
            .product(name: "HaishinKit", package: "HaishinKit.swift"),
            .product(name: "RTMPHaishinKit", package: "HaishinKit.swift"),
            .product(name: "Logboard", package: "Logboard")
        ], path: "ios/studio_apple/Sources/studio_apple", exclude: ["StudioCapturePlugin.swift", "NativeOAuthSession.swift", "PrivacyInfo.xcprivacy"], resources: [.copy("Licenses")]),
        .testTarget(name: "CaptureCoreTests", dependencies: ["CaptureCore"], path: "Tests/CaptureCoreTests")
    ],
    swiftLanguageVersions: [.v5]
)
