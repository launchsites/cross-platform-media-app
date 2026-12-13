// swift-tools-version: 5.9
// Flutter's generated SwiftPM wrapper supplies FlutterFramework beside this package.
import PackageDescription
import Foundation

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let tdlibEnabled = FileManager.default.fileExists(atPath: packageRoot.appendingPathComponent("Frameworks/TDJson.xcframework/Info.plist").path)
let tdSymbols = ["td_json_client_create", "td_json_client_send", "td_json_client_receive", "td_json_client_execute", "td_json_client_destroy"]
let tdTargets: [Target] = tdlibEnabled ? [.binaryTarget(name: "TDJson", path: "Frameworks/TDJson.xcframework")] : []
let tdDependencies: [Target.Dependency] = tdlibEnabled ? [.target(name: "TDJson")] : []
// -u retains the exported C ABI without restricting other Flutter/SQLite symbols.
let tdLinker: [LinkerSetting] = tdlibEnabled ? [.linkedLibrary("z"), .linkedLibrary("c++"), .unsafeFlags(tdSymbols.flatMap { ["-Xlinker", "-u", "-Xlinker", "_" + $0] })] : []

let package = Package(
    name: "studio_apple",
    platforms: [.iOS(.v17)],
    products: [.library(name: "studio-apple", targets: ["studio_apple"])],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        .package(url: "https://github.com/HaishinKit/HaishinKit.swift", exact: "2.3.3"),
        .package(url: "https://github.com/shogo4405/Logboard.git", exact: "2.6.0")
    ],
    targets: tdTargets + [
        .target(name: "studio_apple", dependencies: [
            .product(name: "FlutterFramework", package: "FlutterFramework"),
            .product(name: "HaishinKit", package: "HaishinKit.swift"),
            .product(name: "RTMPHaishinKit", package: "HaishinKit.swift"),
            .product(name: "Logboard", package: "Logboard")
        ] + tdDependencies, resources: [.process("PrivacyInfo.xcprivacy"), .copy("Licenses")], linkerSettings: tdLinker)
    ],
    swiftLanguageVersions: [.v5]
)
