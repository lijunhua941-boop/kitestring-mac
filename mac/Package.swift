// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "VibeHost",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "vibe-host", targets: ["vibe-host"]),
        // Kitestring for Mac links the helper's code directly (install, pairing, diagnostics).
        .library(name: "VibeHostCore", targets: ["VibeHostCore"]),
        // Remote windows (docs/DESKTOP.md): DesktopService — capture, encoding, input — hosted by
        // Kitestring for Mac. Never linked into vibe-host (sshd's processes hold no Screen Recording grant).
        .library(name: "DesktopHostCore", targets: ["DesktopHostCore"]),
    ],
    targets: [
        .target(name: "VibeHostCore"),
        .executableTarget(name: "vibe-host", dependencies: ["VibeHostCore"]),
        // Self-contained test runner: CommandLineTools ships neither XCTest nor
        // Swift Testing, so tests are an executable that exits non-zero on failure.
        .executableTarget(name: "vibe-host-tests", dependencies: ["VibeHostCore"]),
        .target(name: "DesktopHostCore",
                swiftSettings: [.swiftLanguageMode(.v5)],
                linkerSettings: [.linkedFramework("ScreenCaptureKit"), .linkedFramework("VideoToolbox"),
                                 .linkedFramework("CoreMedia"), .linkedFramework("AppKit"), .linkedFramework("IOKit"),
                                 .linkedFramework("Carbon")]),
        // Dev only (mac/spikes/desktop/): throwaway test windows + DesktopService. Not in any release.
        .executableTarget(name: "kite-desktop-dev", dependencies: ["DesktopHostCore"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        // DesktopService checks that need no macOS grant (scripts/test_mac.sh).
        .executableTarget(name: "desktop-host-tests", dependencies: ["DesktopHostCore"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
