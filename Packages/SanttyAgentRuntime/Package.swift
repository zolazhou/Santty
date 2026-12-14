// swift-tools-version: 6.0
import PackageDescription

let embedSQLite = Context.environment["SANTTY_EMBED_SQLITE"] == "1"

var targets: [Target] = []
let runtimeDependencies: [Target.Dependency]

if embedSQLite {
    targets.append(
        .target(
            name: "CSQLite",
            path: "Sources/CSQLiteAmalgamation",
            publicHeadersPath: "include",
            cSettings: [
                .define("SQLITE_ENABLE_FTS5"),
                .define("SQLITE_THREADSAFE", to: "1"),
                .define("SQLITE_DQS", to: "0"),
                .define("SQLITE_DEFAULT_MEMSTATUS", to: "0"),
                .define("SQLITE_OMIT_DEPRECATED"),
                .define("SQLITE_OMIT_LOAD_EXTENSION"),
                .define("SQLITE_TEMP_STORE", to: "2"),
            ]
        )
    )
    runtimeDependencies = [
        .target(name: "CSQLite", condition: .when(platforms: [.linux])),
    ]
} else {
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
    runtimeDependencies = ["CSQLite"]
    #else
    runtimeDependencies = []
    #endif
}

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
