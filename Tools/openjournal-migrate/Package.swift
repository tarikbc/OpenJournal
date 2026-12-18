// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "openjournal-migrate",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "AppleJournalExport", targets: ["AppleJournalExport"]),
        .library(name: "MediaMatcher", targets: ["MediaMatcher"]),
        .library(name: "JournalImport", targets: ["JournalImport"]),
        .library(name: "TimelinePlaces", targets: ["TimelinePlaces"]),
        .executable(name: "openjournal-migrate", targets: ["openjournal-migrate"]),
    ],
    dependencies: [
        .package(path: "../../Packages/OpenJournalCore")
    ],
    targets: [
        .target(name: "AppleJournalExport"),
        .target(
            name: "MediaMatcher",
            dependencies: [
                "AppleJournalExport",
                .product(name: "OpenJournalCore", package: "OpenJournalCore"),
            ]),
        .target(
            name: "JournalImport",
            dependencies: [
                "AppleJournalExport", "MediaMatcher",
                .product(name: "OpenJournalCore", package: "OpenJournalCore"),
            ]),
        .target(
            name: "TimelinePlaces",
            dependencies: [
                "JournalImport", "MediaMatcher",
                .product(name: "OpenJournalCore", package: "OpenJournalCore"),
            ]),
        .executableTarget(
            name: "openjournal-migrate",
            dependencies: [
                "AppleJournalExport", "MediaMatcher", "JournalImport", "TimelinePlaces",
                .product(name: "OpenJournalCore", package: "OpenJournalCore"),
            ]),
        .testTarget(
            name: "AppleJournalExportTests",
            dependencies: [
                "AppleJournalExport",
                .product(name: "OpenJournalCore", package: "OpenJournalCore"),
            ],
            resources: [.copy("Fixtures")]),
        .testTarget(
            name: "MediaMatcherTests",
            dependencies: [
                "MediaMatcher", "AppleJournalExport",
                .product(name: "OpenJournalCore", package: "OpenJournalCore"),
            ]),
        .testTarget(
            name: "TimelinePlacesTests",
            dependencies: [
                "TimelinePlaces", "JournalImport", "MediaMatcher",
                .product(name: "OpenJournalCore", package: "OpenJournalCore"),
            ]),
        .testTarget(
            name: "JournalImportTests",
            dependencies: [
                "JournalImport", "MediaMatcher", "AppleJournalExport",
                .product(name: "OpenJournalCore", package: "OpenJournalCore"),
            ],
            resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v6]
)
