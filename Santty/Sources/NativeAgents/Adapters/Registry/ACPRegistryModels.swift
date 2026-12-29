import Foundation

/// Models for the official ACP Registry (`https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json`).
struct ACPRegistryCatalog: Codable, Sendable, Equatable {
    let version: String?
    let agents: [ACPRegistryEntry]
}

struct ACPRegistryEntry: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let version: String
    let description: String?
    let repository: String?
    let distribution: ACPDistribution

    var brandIcon: BrandIcon? {
        let lower = id.lowercased()
        if lower.contains("claude") { return .claudeCode }
        if lower.contains("codex") { return .codex }
        if lower.contains("opencode") || lower.contains("open-code") { return .opencode }
        if lower == "hermes" || lower == "hermes-agent" || lower == "hermes-acp" { return .hermes }
        if lower.contains("freehand") { return .freehand }
        if lower.contains("copilot") { return .copilot }
        if lower.contains("antigravity") || lower == "agy" { return .antigravity }
        if lower == "pi" || lower.hasPrefix("pi-") { return .pi }
        return nil
    }
}

struct ACPDistribution: Codable, Sendable, Equatable {
    let binary: [String: ACPBinaryTarget]?
    let npx: ACPPackageTarget?
    let uvx: ACPPackageTarget?

    enum PreferredChannel: Sendable, Equatable {
        case binary(platformKey: String, target: ACPBinaryTarget)
        case npx(ACPPackageTarget)
        case uvx(ACPPackageTarget)
    }

    static var currentMacPlatformKey: String {
        #if arch(arm64)
        return "darwin-aarch64"
        #else
        return "darwin-x86_64"
        #endif
    }

    func preferredChannel(platformKey: String = Self.currentMacPlatformKey) -> PreferredChannel? {
        if let target = binary?[platformKey] {
            return .binary(platformKey: platformKey, target: target)
        }
        if let npx {
            return .npx(npx)
        }
        if let uvx {
            return .uvx(uvx)
        }
        return nil
    }
}

struct ACPBinaryTarget: Codable, Sendable, Equatable {
    let archive: String
    let cmd: String
    let args: [String]?
    let env: [String: String]?
}

struct ACPPackageTarget: Codable, Sendable, Equatable {
    let package: String
    let args: [String]?
    let env: [String: String]?
}

struct InstalledManagedAdapter: Codable, Sendable, Equatable, Identifiable {
    enum InstallKind: String, Codable, Sendable, Equatable {
        case binary
        case npmPrefix
    }

    let id: String
    let name: String
    let version: String
    let executablePath: String
    let arguments: [String]
    let environment: [String: String]
    let installKind: InstallKind
    let installedAt: Date
}

struct CustomACPAgentConfig: Codable, Sendable, Equatable, Identifiable {
    let id: String
    var name: String
    var executablePath: String
    var arguments: [String]

    init(id: String = "custom-\(UUID().uuidString.prefix(8).lowercased())", name: String, executablePath: String, arguments: [String] = []) {
        self.id = id
        self.name = name
        self.executablePath = executablePath
        self.arguments = arguments
    }
}
