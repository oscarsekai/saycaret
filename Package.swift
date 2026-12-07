// swift-tools-version: 6.0
// 編譯要用 Xcode 的工具鏈：DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer（見 scripts/build.sh）
import PackageDescription

let package = Package(
    name: "SayCaret",
    platforms: [.macOS("14.2")],
    targets: [
        .target(name: "SayCaretCore"),
        .executableTarget(name: "SayCaret", dependencies: ["SayCaretCore"]),
    ],
    swiftLanguageModes: [.v5]
)
