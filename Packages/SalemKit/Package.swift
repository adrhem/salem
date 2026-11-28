// swift-tools-version: 6.4
// Tools version 6.x builds every target in the Swift 6 language mode,
// which turns on complete strict concurrency checking.

import PackageDescription

// Each module and the modules it may import. This is the dependency
// direction from AGENTS.md: Core <- Library <- Playback, Core <- Sync <- Source*.
let modules: [(name: String, dependencies: [String])] = [
    ("SalemCore", []),
    ("SalemLibrary", ["SalemCore"]),
    ("SalemPlayback", ["SalemCore", "SalemLibrary"]),
    ("SalemSync", ["SalemCore"]),
    ("SalemSourceWebDAV", ["SalemCore", "SalemSync"]),
]

let package = Package(
    name: "SalemKit",
    // iOS is what ships; macOS lets `swift test` run without a simulator.
    platforms: [.iOS(.v27), .macOS(.v27)],
    products: modules.map { .library(name: $0.name, targets: [$0.name]) },
    targets: modules.flatMap { module in
        [
            .target(
                name: module.name,
                dependencies: module.dependencies.map { .target(name: $0) }
            ),
            .testTarget(
                name: "\(module.name)Tests",
                dependencies: [.target(name: module.name)]
            ),
        ]
    }
)
