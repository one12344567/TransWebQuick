// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "SpotTrans", platforms: [.macOS(.v14)],
    products: [.executable(name: "SpotTrans", targets: ["SpotTrans"])],
    targets: [
        .target(name: "SpotTransCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "SpotTrans", dependencies: ["SpotTransCore"]),
        .executableTarget(name: "SpotTransChecks", dependencies: ["SpotTransCore"], path: "Tests/SpotTransCoreTests")
    ], swiftLanguageModes: [.v5]
)
