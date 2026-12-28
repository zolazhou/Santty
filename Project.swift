import Foundation
import ProjectDescription

// Signing and bundle identity come from the environment so the repo carries no
// private values. Tuist only forwards TUIST_* variables to manifests; the
// maintainer sets them in `mise.local.toml` (gitignored). Contributors need
// nothing and get a locally-signed build with a placeholder bundle ID.
let environment = ProcessInfo.processInfo.environment
let developmentTeam = environment["TUIST_SANTTY_DEVELOPMENT_TEAM"] ?? ""
let bundleIdentifier = environment["TUIST_SANTTY_BUNDLE_IDENTIFIER"] ?? "dev.santty.local"
let sparkleFeedURL = environment["TUIST_SANTTY_SPARKLE_FEED_URL"] ?? ""
let sparklePublicKey = environment["TUIST_SANTTY_SPARKLE_PUBLIC_KEY"] ?? ""

// Sparkle keys are only embedded when configured; without a feed URL the
// updater stays disabled (see AppUpdater.swift).
var infoPlistEntries: [String: Plist.Value] = [
    "NSPrincipalClass": "NSApplication",
    "LSApplicationCategoryType": "public.app-category.productivity",
    "CFBundleShortVersionString": "$(MARKETING_VERSION)",
    "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
    "NSAppTransportSecurity": [
        "NSAllowsArbitraryLoadsInWebContent": true
    ],
]
if !sparkleFeedURL.isEmpty, !sparklePublicKey.isEmpty {
    infoPlistEntries["SUFeedURL"] = .string(sparkleFeedURL)
    infoPlistEntries["SUPublicEDKey"] = .string(sparklePublicKey)
    infoPlistEntries["SUEnableAutomaticChecks"] = true
}

let signingSettings: SettingsDictionary =
    developmentTeam.isEmpty
    ? [
        "CODE_SIGN_IDENTITY": "-",
        "CODE_SIGN_STYLE": "Manual",
    ]
    : [
        "CODE_SIGN_IDENTITY": "Apple Development",
        "CODE_SIGN_STYLE": "Automatic",
        "DEVELOPMENT_TEAM": .string(developmentTeam),
        "PROVISIONING_PROFILE_SPECIFIER": "",
    ]

// The application owns the sole precompiled VT + renderer/platform backend.
// Terminal regression tests import that application module, never a lab app.

let iosInfoPlistEntries: [String: Plist.Value] = [
    "CFBundleDisplayName": "Santty",
    "CFBundleShortVersionString": "$(MARKETING_VERSION)",
    "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
    "ITSAppUsesNonExemptEncryption": false,
    "UIUserInterfaceStyle": "Dark",
    "UILaunchScreen": [:],
    "UISupportedInterfaceOrientations": [
        "UIInterfaceOrientationPortrait",
        "UIInterfaceOrientationLandscapeLeft",
        "UIInterfaceOrientationLandscapeRight",
    ],
    "UISupportedInterfaceOrientations~ipad": [
        "UIInterfaceOrientationPortrait",
        "UIInterfaceOrientationPortraitUpsideDown",
        "UIInterfaceOrientationLandscapeLeft",
        "UIInterfaceOrientationLandscapeRight",
    ],
    "NSLocalNetworkUsageDescription":
        "Santty discovers and connects to santtyd on your Mac or Linux hosts over the local network or Tailscale.",
    "NSBonjourServices": ["_santty._tcp"],
    "NSCameraUsageDescription":
        "Scan the pairing QR code from Santty on your Mac to connect quickly.",
    // Only set NSAllowsArbitraryLoads; on iOS 10+ adding NSAllowsLocalNetworking
    // causes ATS to ignore NSAllowsArbitraryLoads and block Tailscale (100.64.0.0/10)
    // and MagicDNS connections.
    "NSAppTransportSecurity": [
        "NSAllowsArbitraryLoads": true
    ],
]

let project = Project(
    name: "Santty",
    options: .options(
        automaticSchemesOptions: .disabled
    ),
    packages: [
        .local(path: "Vendor/native-terminal/SwiftTerm"),
        .local(path: "Packages/SanttyAgentRuntime"),
        .remote(
            url: "https://github.com/sindresorhus/KeyboardShortcuts",
            requirement: .upToNextMajor(from: "3.1.0")
        ),
        .remote(
            url: "https://github.com/sparkle-project/Sparkle",
            requirement: .upToNextMajor(from: "2.8.0")
        ),
        .remote(
            url: "https://github.com/swiftlang/swift-markdown",
            requirement: .upToNextMajor(from: "0.5.0")
        ),
        .remote(
            url: "https://github.com/lukilabs/beautiful-mermaid-swift",
            requirement: .upToNextMajor(from: "1.0.4")
        ),
    ],
    settings: .settings(
        base: [
            "SWIFT_VERSION": "6.0",
            "SWIFT_STRICT_CONCURRENCY": "complete",
        ]
    ),
    targets: [
        .target(
            name: "Santty",
            destinations: .macOS,
            product: .app,
            bundleId: "$(SANTTY_BUNDLE_IDENTIFIER)",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .extendingDefault(with: infoPlistEntries),
            sources: ["Santty/Sources/**", "Santty/Shared/**"],
            resources: [
                .glob(pattern: "Santty/Resources/**", excluding: ["Santty/Resources/Skills/**"]),
                .folderReference(path: "Santty/Resources/Skills"),
            ],
            scripts: [
                .post(
                    script: """
                        set -eu
                        mkdir -p "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
                        /usr/bin/ditto "$BUILT_PRODUCTS_DIR/santty" "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/santty"
                        """,
                    name: "Embed Santty CLI",
                    inputPaths: ["$(BUILT_PRODUCTS_DIR)/santty"],
                    outputPaths: ["$(TARGET_BUILD_DIR)/$(CONTENTS_FOLDER_PATH)/Helpers/santty"]
                ),
                .post(
                    script: """
                        set -eu
                        mkdir -p "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
                        /usr/bin/ditto "$BUILT_PRODUCTS_DIR/santtyd" "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/santtyd"
                        """,
                    name: "Embed Santty Daemon",
                    inputPaths: ["$(BUILT_PRODUCTS_DIR)/santtyd"],
                    outputPaths: ["$(TARGET_BUILD_DIR)/$(CONTENTS_FOLDER_PATH)/Helpers/santtyd"]
                ),
            ],
            dependencies: [
                .target(name: "SanttyCLI"),
                .target(name: "SanttyDaemon"),
                .package(product: "SanttyAgentRuntime"),
                .package(product: "SwiftTerm"),
                .xcframework(path: "Vendor/native-terminal/ghostty-vt.xcframework"),
                .package(product: "KeyboardShortcuts"),
                .package(product: "Sparkle"),
                .package(product: "Markdown"),
                .package(product: "BeautifulMermaid"),
                .sdk(name: "AppKit", type: .framework),
                .sdk(name: "CoreGraphics", type: .framework),
                .sdk(name: "CoreText", type: .framework),
                .sdk(name: "QuartzCore", type: .framework),
                .sdk(name: "WebKit", type: .framework),
                .sdk(name: "Metal", type: .framework),
                .sdk(name: "MetalKit", type: .framework),
                .sdk(name: "IOKit", type: .framework),
                .sdk(name: "Carbon", type: .framework),
                .sdk(name: "sqlite3", type: .library),
            ],
            settings: .settings(
                base: [
                    "ASSETCATALOG_COMPILER_APPICON_NAME": "$(SANTTY_APP_ICON_NAME)",
                    "OTHER_LDFLAGS": ["$(inherited)", "-lc++"],
                ],
                configurations: [
                    .debug(
                        name: "Debug",
                        settings: signingSettings.merging([
                            "SANTTY_APP_ICON_NAME": "AppIconDev",
                            "SANTTY_BUNDLE_IDENTIFIER": "\(bundleIdentifier).dev",
                        ]) { _, new in new },
                        xcconfig: "Santty/Version.xcconfig"
                    ),
                    .release(
                        name: "Release",
                        settings: signingSettings.merging([
                            "ENABLE_HARDENED_RUNTIME": "YES",
                            "SANTTY_APP_ICON_NAME": "AppIcon",
                            "SANTTY_BUNDLE_IDENTIFIER": .string(bundleIdentifier),
                        ]) { _, new in new },
                        xcconfig: "Santty/Version.xcconfig"
                    ),
                ]
            )
        ),
        .target(
            name: "SanttyCLI",
            destinations: .macOS,
            product: .commandLineTool,
            productName: "santty",
            bundleId: "\(bundleIdentifier).cli",
            deploymentTargets: .macOS("14.0"),
            infoPlist: nil,
            sources: ["SanttyCLI/**", "Santty/Shared/**"],
            settings: .settings(
                base: signingSettings.merging([
                    "PRODUCT_MODULE_NAME": "SanttyCLI",
                    "SKIP_INSTALL": "YES",
                    "ENABLE_HARDENED_RUNTIME": "YES",
                ]) { _, new in new })
        ),
        .target(
            name: "SanttyDaemon",
            destinations: .macOS,
            product: .commandLineTool,
            productName: "santtyd",
            bundleId: "\(bundleIdentifier).daemon",
            deploymentTargets: .macOS("14.0"),
            infoPlist: nil,
            sources: ["SanttyDaemon/SanttyDaemonMain.swift"],
            dependencies: [
                .package(product: "SanttyAgentRuntime"),
                .sdk(name: "sqlite3", type: .library),
            ],
            settings: .settings(
                base: signingSettings.merging([
                    "PRODUCT_MODULE_NAME": "SanttyDaemon",
                    // The embedded helper must resolve the runtime after the app leaves DerivedData.
                    "LD_RUNPATH_SEARCH_PATHS": "@executable_path/../Frameworks $(inherited)",
                    "SKIP_INSTALL": "YES",
                    "ENABLE_HARDENED_RUNTIME": "YES",
                ]) { _, new in new })
        ),
        .target(
            name: "SanttyTests",
            destinations: .macOS,
            product: .unitTests,
            bundleId: "\(bundleIdentifier).tests",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .default,
            sources: ["Santty/Tests/**"],
            dependencies: [
                .target(name: "Santty"),
                .package(product: "SanttyAgentRuntime"),
                .package(product: "SwiftTerm"),
                .package(product: "KeyboardShortcuts"),
            ]
        ),
        .target(
            name: "SanttyTerminalTests",
            destinations: .macOS,
            product: .unitTests,
            bundleId: "\(bundleIdentifier).terminal-tests",
            deploymentTargets: .macOS("14.0"),
            infoPlist: .default,
            sources: ["Santty/TerminalTests/**"],
            dependencies: [
                .target(name: "Santty"),
                .package(product: "SwiftTerm"),
            ]
        ),
        .target(
            name: "SanttyiOS",
            destinations: [.iPhone, .iPad],
            product: .app,
            productName: "Santty",
            bundleId: "$(SANTTY_IOS_BUNDLE_IDENTIFIER)",
            deploymentTargets: .iOS("17.0"),
            infoPlist: .extendingDefault(with: iosInfoPlistEntries),
            sources: [
                "SanttyiOS/Sources/**",
                "Santty/Sources/DesignSystem/BorderBeam.swift",
                "Santty/Sources/DesignSystem/BorderBeam.metal",
                "Santty/Sources/Terminal/NativeCore/**",
                "Santty/Sources/NativeAgents/SharedCore/**",
            ],
            resources: [
                "Santty/Resources/TerminalThemes.json",
                "Santty/Resources/Assets.xcassets",
                "Santty/Resources/AppIcon.icon",
            ],
            dependencies: [
                .package(product: "SanttyAgentClient"),
                .package(product: "SwiftTerm"),
                .xcframework(path: "Vendor/native-terminal/ghostty-vt.xcframework"),
                .package(product: "Markdown"),
                .package(product: "BeautifulMermaid"),
                .sdk(name: "UIKit", type: .framework),
                .sdk(name: "CoreGraphics", type: .framework),
                .sdk(name: "CoreText", type: .framework),
                .sdk(name: "QuartzCore", type: .framework),
                .sdk(name: "Metal", type: .framework),
                .sdk(name: "MetalKit", type: .framework),
                .sdk(name: "Network", type: .framework),
                .sdk(name: "AVFoundation", type: .framework),
            ],
            settings: .settings(
                base: [
                    "PRODUCT_MODULE_NAME": "SanttyiOS",
                    "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
                    "OTHER_LDFLAGS": ["$(inherited)", "-lc++"],
                    "TARGETED_DEVICE_FAMILY": "1,2",
                ],
                configurations: [
                    .debug(
                        name: "Debug",
                        settings: signingSettings.merging([
                            "SANTTY_IOS_BUNDLE_IDENTIFIER": "\(bundleIdentifier).ios.dev"
                        ]) { _, new in new },
                        xcconfig: "SanttyiOS/Version.xcconfig"
                    ),
                    .release(
                        name: "Release",
                        settings: signingSettings.merging([
                            "SANTTY_IOS_BUNDLE_IDENTIFIER": "\(bundleIdentifier).ios"
                        ]) { _, new in new },
                        xcconfig: "SanttyiOS/Version.xcconfig"
                    ),
                ]
            )
        ),
        .target(
            name: "SanttyiOSTests",
            destinations: [.iPhone, .iPad],
            product: .unitTests,
            bundleId: "\(bundleIdentifier).ios.tests",
            deploymentTargets: .iOS("17.0"),
            infoPlist: .default,
            sources: ["SanttyiOS/Tests/**"],
            dependencies: [
                .target(name: "SanttyiOS"),
                .package(product: "SanttyAgentClient"),
                .package(product: "SwiftTerm"),
            ],
            settings: .settings(base: signingSettings)
        ),
    ],
    schemes: [
        .scheme(
            name: "Santty",
            shared: true,
            buildAction: .buildAction(targets: ["Santty", "SanttyCLI", "SanttyDaemon"]),
            testAction: .targets(["SanttyTests", "SanttyTerminalTests"]),
            runAction: .runAction(executable: "Santty")
        ),
        .scheme(
            name: "SanttyiOS",
            shared: true,
            buildAction: .buildAction(targets: ["SanttyiOS"]),
            testAction: .targets(["SanttyiOSTests"]),
            runAction: .runAction(executable: "SanttyiOS")
        ),
    ]
)
