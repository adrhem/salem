// swift-tools-version: 6.4
// Tools version 6.x builds every target in the Swift 6 language mode,
// which turns on complete strict concurrency checking.

import Foundation
import PackageDescription

// Third-party products. Every one is pinned `exact:` (the generated .xcodeproj, which would hold the app's
// Package.resolved, is not committed) and listed in AGENTS.md (Decision log) and THIRD_PARTY_NOTICES.md.
let grdb: Target.Dependency = .product(name: "GRDB", package: "GRDB.swift")

// Each module and what it may import. This is the dependency
// direction from AGENTS.md: Core <- Library <- Playback and Sync; Core <- SourceHTTP <- Source* (backends see only the
// contract).
let modules: [(name: String, dependencies: [Target.Dependency])] = [
    ("SalemCore", []),
    ("SalemLibrary", ["SalemCore", grdb]),
    ("SalemPlayback", ["SalemCore", "SalemLibrary"]),
    ("SalemSync", ["SalemCore", "SalemLibrary"]),
    ("SalemSourceHTTP", ["SalemCore"]),
    ("SalemSourceWebDAV", ["SalemCore", "SalemSourceHTTP"]),
    ("SalemSourceSubsonic", ["SalemCore", "SalemSourceHTTP"]),
]

/// Copies `Tests/<target>/Fixtures` into the test bundle when that folder exists.
func fixtures(of testTarget: String) -> [Resource]? {
    let path = "\(Context.packageDirectory)/Tests/\(testTarget)/Fixtures"
    return FileManager.default.fileExists(atPath: path) ? [.copy("Fixtures")] : nil
}

let package = Package(
    name: "SalemKit",
    // iOS is what ships; macOS lets `swift test` run without a simulator.
    platforms: [.iOS(.v27), .macOS(.v27)],
    products: modules.map { .library(name: $0.name, targets: [$0.name]) },
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.0")
    ],
    targets: modules.flatMap { module in
        [
            .target(
                name: module.name,
                dependencies: module.dependencies
            ),
            .testTarget(
                name: "\(module.name)Tests",
                // Tests may also import what the module imports (e.g. GRDB, to build in-memory databases).
                dependencies: [.target(name: module.name)] + module.dependencies,
                // Tiny generated files (`make fixtures`), read through `Bundle.module` in the tests.
                resources: fixtures(of: "\(module.name)Tests")
            ),
        ]
    }
)
