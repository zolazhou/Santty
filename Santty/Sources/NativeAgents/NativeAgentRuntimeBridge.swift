@_exported import SanttyAgentRuntime
import Foundation

extension NativeAgentProviderDescriptor {
    var brandIcon: BrandIcon? {
        guard let brandIconID else { return nil }
        switch brandIconID.lowercased() {
        case "antigravity": return .antigravity
        case "codex": return .codex
        case "pi": return .pi
        case "claudecode", "claude": return .claudeCode
        case "opencode": return .opencode
        case "copilot": return .copilot
        default: return nil
        }
    }

    init(
        id: NativeAgentProviderID,
        displayName: String,
        brandIcon: BrandIcon?,
        executableName: String,
        defaultArguments: [String],
        protocolKind: NativeAgentProtocolKind
    ) {
        let iconID: String? = switch brandIcon {
        case .antigravity: "antigravity"
        case .codex: "codex"
        case .pi: "pi"
        case .claudeCode: "claudecode"
        case .opencode: "opencode"
        case .copilot: "copilot"
        case .herdr: "herdr"
        case nil: nil
        }
        self.init(
            id: id,
            displayName: displayName,
            brandIconID: iconID,
            executableName: executableName,
            defaultArguments: defaultArguments,
            protocolKind: protocolKind
        )
    }
}

extension NativeAgentSettingsStore {
    /// Builds a portable `AgentProviderLaunchSpec` for `santtyd` (including local CLI socket
    /// context when CLI access is enabled in Santty).
    func launchSpec(for providerID: NativeAgentProviderID) -> AgentProviderLaunchSpec? {
        var extraEnv: [String: String] = [:]
        if CLIControlServer.isEnabled {
            extraEnv["SANTTY_CONTROL_SOCKET"] = CLITransport.socketPath
        }
        let overridePath = executableOverride(for: providerID)
        switch providerID {
        case .antigravity, .codex, .pi:
            return AgentProviderLaunchSpec.builtIn(
                for: providerID,
                executableOverridePath: overridePath,
                extraEnvironment: extraEnv
            )
        default:
            if let managed = installedManagedAdapters.first(where: { NativeAgentProviderID(rawValue: $0.id) == providerID }) {
                var mergedEnv = managed.environment
                for (k, v) in extraEnv where mergedEnv[k]?.isEmpty != false {
                    mergedEnv[k] = v
                }
                return AgentProviderLaunchSpec(
                    providerID: providerID,
                    displayName: managed.name,
                    protocolKind: .acp,
                    executableName: managed.executablePath,
                    defaultArguments: managed.arguments,
                    executableOverridePath: managed.executablePath,
                    extraEnvironment: mergedEnv
                )
            }
            if let custom = customAgents.first(where: { NativeAgentProviderID(rawValue: $0.id) == providerID }) {
                return AgentProviderLaunchSpec(
                    providerID: providerID,
                    displayName: custom.name,
                    protocolKind: .acp,
                    executableName: custom.executablePath,
                    defaultArguments: custom.arguments,
                    executableOverridePath: custom.executablePath.hasPrefix("/") ? custom.executablePath : nil,
                    extraEnvironment: extraEnv
                )
            }
            return nil
        }
    }
}

/// Application-wide registry owning the production `SanttyDaemonClient` (or fallback in-process
/// manager when running inside test hosts without `Contents/Helpers/santtyd`).
@MainActor
final class SanttyAgentServiceRegistry {
    static let shared = SanttyAgentServiceRegistry()

    let daemonClient: SanttyDaemonClient
    private let fallbackService: InProcessAgentSessionService
    private(set) var lastDaemonInfo: AgentDaemonInfo?
    private(set) var lastDaemonError: String?

    private init() {
        LoginShellEnvironment.configureLocalCLIContextProvider {
            let enabled = UserDefaults.standard.bool(forKey: "cliAccessEnabled")
            return (enabled, CLITransport.socketPath)
        }
        self.daemonClient = SanttyDaemonClient()
        self.fallbackService = InProcessAgentSessionService(threadStore: .shared)
    }

    /// True when the bundled `Contents/Helpers/santtyd` binary (or an already-running daemon socket)
    /// is available for out-of-process session hosting. Disabled automatically inside `XCTest` hosts
    /// so unit tests never touch the user's live `~/.santty/run/santtyd.sock`.
    var isDaemonAvailable: Bool {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
        {
            return false
        }
        if SanttyDaemonClient.defaultDaemonExecutablePath() != nil {
            return true
        }
        return FileManager.default.fileExists(atPath: daemonClient.socketPath)
    }

    var productionService: any AgentSessionService {
        isDaemonAvailable ? daemonClient : fallbackService
    }

    func refreshDaemonStatus() async -> AgentDaemonInfo? {
        do {
            let info = try await productionService.daemonInfo()
            lastDaemonInfo = info
            lastDaemonError = nil
            return info
        } catch {
            lastDaemonError = error.localizedDescription
            return nil
        }
    }
}
