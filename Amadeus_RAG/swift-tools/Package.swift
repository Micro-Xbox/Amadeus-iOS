// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AmadeusRAGChecks",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.executable(name: "e5-check", targets: ["E5Check"])],
    targets: [
        .executableTarget(name: "E5Check")
    ]
)
