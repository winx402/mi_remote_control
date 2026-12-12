// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "MiRemote",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "MiRemote",
            path: "Sources/MiRemote"
        ),
        .executableTarget(
            name: "RemoteHIDProbe",
            path: "tools",
            exclude: ["eventmon.swift", "rawdump.swift", "taptest.swift"],
            sources: ["hidprobe.swift"]
        ),
    ]
)
