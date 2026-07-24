// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "FreeFlow",
    platforms: [
        .macOS(.v13)
    ],
    targets: [
        .target(
            name: "FreeFlowShortcutCore",
            path: "Sources/ShortcutCore"
        ),
        .target(
            name: "FreeFlowCharacterizationCore",
            path: "Sources/CharacterizationCore"
        ),
        .testTarget(
            name: "FreeFlowShortcutCoreTests",
            dependencies: ["FreeFlowShortcutCore"],
            path: "Tests/ShortcutCoreTests"
        ),
        .testTarget(
            name: "FreeFlowCharacterizationCoreTests",
            dependencies: ["FreeFlowCharacterizationCore"],
            path: "Tests/CharacterizationCoreTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
