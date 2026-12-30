// swift-tools-version:5.9
import PackageDescription

// SwiftPM is used for type-checking and for running the unit tests with only the Command Line Tools.
// The shippable, signed DictationMenu.app is assembled by Scripts/build.sh.
let package = Package(
    name: "DictationMenu",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "DictationMenuCore", path: "Sources/DictationMenuCore"),
        .executableTarget(name: "DictationMenu", dependencies: ["DictationMenuCore"], path: "Sources/DictationMenu"),
        .testTarget(name: "DictationMenuCoreTests", dependencies: ["DictationMenuCore"], path: "Tests/DictationMenuCoreTests"),
        .testTarget(name: "DictationMenuRecorderTests", dependencies: ["DictationMenu"], path: "Tests/DictationMenuRecorderTests"),
    ],
    swiftLanguageVersions: [.v5]
)
