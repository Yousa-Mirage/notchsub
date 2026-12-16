// swift-tools-version: 6.2
import PackageDescription

// SwiftPM 和 Xcode 链接时都用 --sysroot 传 SDK，clang 因此读不到 SDK 版本，会把二进制里记录的
// SDK 版本写成最低系统版本，系统随之对应用套用旧版兼容行为（例如不启用 macOS 26 的新界面风格）。
// 这里显式告诉链接器真实的版本。升级 Xcode 后，如果 scripts/build-app.sh 提示 SDK 版本不符，改 linkedSDKVersion。
let minimumMacOS = "26.0"
let linkedSDKVersion = "27.3"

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
            swiftSettings: [.swiftLanguageMode(.v5)],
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
