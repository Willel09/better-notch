// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "BetterNotch",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "BetterNotch",
            path: "Sources/BetterNotch",
            swiftSettings: [.unsafeFlags(["-Onone"], .when(configuration: .debug))],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("EventKit"),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("IOBluetooth"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("Carbon"),
            ]
        )
    ],
    swiftLanguageVersions: [.v5]
)
