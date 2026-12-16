// swift-tools-version: 6.2
import PackageDescription

// SwiftPM and Xcode both pass the SDK via --sysroot when linking, so clang cannot read the SDK version and records the minimum OS version as the SDK version in the binary,
// and the system then applies old compatibility behavior to the app (for example, not enabling the new macOS 26 UI style).
// Here we tell the linker the real version explicitly. After upgrading Xcode, if scripts/build-app.sh reports an SDK version mismatch, change linkedSDKVersion.
let minimumMacOS = "26.0"
let linkedSDKVersion = "27.3"
let localizedStringsDirectory = "\(Context.packageDirectory)/.build/localized-strings"

let package = Package(
    name: "NotchSub",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "1.1.1"),
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .executableTarget(
            name: "NotchSub",
            dependencies: [
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Sources/NotchSub",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                // Like Xcode's "Use Compiler to Extract Swift Strings": records every localizable string the code uses
                // (String(localized:), LocalizedStringResource, SwiftUI Text/Button/…) so scripts/build-app.sh can sync
                // them into Resources/Localizable.xcstrings.
                .unsafeFlags(["-emit-localized-strings", "-emit-localized-strings-path", localizedStringsDirectory]),
            ],
            linkerSettings: [.unsafeFlags([
                "-Xlinker", "-platform_version", "-Xlinker", "macos",
                "-Xlinker", minimumMacOS, "-Xlinker", linkedSDKVersion,
            ])]
        ),
        .testTarget(
            name: "NotchSubTests",
            dependencies: ["NotchSub"],
            path: "Tests/NotchSubTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
