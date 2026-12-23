// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "showcase",
    platforms: [.macOS("26.0")],
    targets: [
        // The simulator's framebuffer through CoreSimulator/SimulatorKit (Objective-C: private classes and blocks).
        .target(name: "SimCapture", path: "Sources/SimCapture"),
        // The iPhone's screen over USB (CoreMediaIO), in a process of its own: inside showcase, which links
        // CoreSimulator and runs an async main, the phone only ever showed up as its Continuity cameras.
        .executableTarget(name: "showcase-iphone", path: "Sources/showcase-iphone"),
        .executableTarget(
            name: "showcase",
            dependencies: ["SimCapture"],
            path: "Sources/showcase"
        ),
        .testTarget(name: "showcaseTests", dependencies: ["showcase"], path: "Tests/showcaseTests"),
    ],
    swiftLanguageModes: [.v5]
)
