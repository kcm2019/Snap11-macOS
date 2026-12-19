// swift-tools-version: 5.9
//
// Fallback build route for Snap11 if the Xcode project misbehaves:
//
//     swift build            # debug build of the Snap11 executable
//     swift build -c release
//     swift test             # geometry unit tests
//
// Caveats vs. the Xcode project:
//   * `swift build` produces a bare executable (.build/debug/Snap11), not a
//     Snap11.app bundle: no Info.plist (so no LSUIElement — it will show a
//     Dock icon), no bundle ID, no entitlements.
//   * TCC permissions (Accessibility, Screen Recording) are keyed to the
//     responsible process. A bare executable run from Terminal inherits
//     Terminal's identity, so grants apply to Terminal, not to Snap11.
//     For real use, build the .app with Xcode / ./build.sh.
//   * Frameworks (AppKit, SwiftUI, ScreenCaptureKit, ServiceManagement,
//     ApplicationServices) autolink from their import statements; no
//     explicit linker settings are needed.

import PackageDescription

let package = Package(
    name: "Snap11",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .executableTarget(
            name: "Snap11",
            path: "Snap11",
            exclude: [
                "Info.plist",
                "Snap11.entitlements",
            ]
        ),
        .testTarget(
            name: "Snap11Tests",
            dependencies: ["Snap11"],
            path: "Tests/Snap11Tests"
        ),
    ]
)
