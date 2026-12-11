// swift-tools-version: 6.0
import PackageDescription

var targets: [Target] = []

#if os(Linux)
targets.append(
    .systemLibrary(
        name: "CSQLite",
        path: "Sources/CSQLite",
        pkgConfig: "sqlite3",
        providers: [
            .apt(["libsqlite3-dev"]),
            .yum(["sqlite-devel"]),
        ]
    )
)
let runtimeDependencies: [Target.Dependency] = ["CSQLite"]
#else
let runtimeDependencies: [Target.Dependency] = []
#endif

targets.append(contentsOf: [
    .target(
        name: "SanttyAgentRuntime",
        dependencies: runtimeDependencies,
        path: "Sources/SanttyAgentRuntime",
        swiftSettings: [
            .swiftLanguageMode(.v6),
        ]
    ),
    .executableTarget(
        name: "santtyd",
        dependencies: ["SanttyAgentRuntime"],
        path: "Sources/santtyd",
        swiftSettings: [
            .swiftLanguageMode(.v6),
        ]
    ),
    .testTarget(
        name: "SanttyAgentRuntimeTests",
        dependencies: ["SanttyAgentRuntime"],
        path: "Tests/SanttyAgentRuntimeTests",
        swiftSettings: [
            .swiftLanguageMode(.v6),
        ]
    ),
])

let package = Package(
    name: "SanttyAgentRuntime",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "SanttyAgentRuntime",
            targets: ["SanttyAgentRuntime"]
        ),
        .executable(
            name: "santtyd",
            targets: ["santtyd"]
        ),
    ],
    targets: targets
)
