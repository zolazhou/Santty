// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SanttyAgentClient",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "SanttyAgentClient", targets: ["SanttyAgentClient"])],
    targets: [
        .target(name: "SanttyAgentClient"),
        .testTarget(name: "SanttyAgentClientTests", dependencies: ["SanttyAgentClient"]),
    ]
)
