// swift-tools-version:5.9
// The Rust engine for Swift. Built by scripts/build-ios-core.sh, which
// produces MiisiijFFI.xcframework and Sources/MiisiijCore/miisiij_ffi.swift.
import PackageDescription

let package = Package(
    name: "MiisiijCore",
    platforms: [.iOS(.v17)],
    products: [.library(name: "MiisiijCore", targets: ["MiisiijCore"])],
    targets: [
        .binaryTarget(name: "miisiij_ffiFFI", path: "MiisiijFFI.xcframework"),
        .target(
            name: "MiisiijCore",
            dependencies: ["miisiij_ffiFFI"],
            path: "Sources/MiisiijCore",
            linkerSettings: [.linkedLibrary("resolv"), .linkedFramework("Security"), .linkedFramework("SystemConfiguration")]
        ),
    ]
)
