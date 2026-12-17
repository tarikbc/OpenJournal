// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OpenJournalCore",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "OpenJournalCore", targets: ["OpenJournalCore"])
    ],
    targets: [
        .target(name: "OpenJournalCore"),
        .testTarget(
            name: "OpenJournalCoreTests", dependencies: ["OpenJournalCore"],
            resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v6]
)
