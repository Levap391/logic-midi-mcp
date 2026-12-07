// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "LogicMidiMCP",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "LogicMidiMCP",
            linkerSettings: [.linkedFramework("CoreMIDI")]
        )
    ]
)
