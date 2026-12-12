import Foundation

/// Serializable launch specification passed from a UI client to `santtyd` (or `AgentRuntimeManager`)
/// so the daemon never depends on macOS `UserDefaults` or app-only settings stores.
public struct AgentProviderLaunchSpec: Codable, Sendable, Equatable {
    public let providerID: NativeAgentProviderID
    public let displayName: String
    public let protocolKind: NativeAgentProtocolKind
    public let executableName: String
    public let defaultArguments: [String]
    public let executableOverridePath: String?
    public let extraArguments: [String]
    public let extraEnvironment: [String: String]

    public init(
        providerID: NativeAgentProviderID,
        displayName: String,
        protocolKind: NativeAgentProtocolKind,
        executableName: String,
        defaultArguments: [String],
        executableOverridePath: String? = nil,
        extraArguments: [String] = [],
        extraEnvironment: [String: String] = [:]
    ) {
        self.providerID = providerID
        self.displayName = displayName
        self.protocolKind = protocolKind
        self.executableName = executableName
        self.defaultArguments = defaultArguments
        self.executableOverridePath = executableOverridePath
        self.extraArguments = extraArguments
        self.extraEnvironment = extraEnvironment
    }

    public static func builtIn(
        for providerID: NativeAgentProviderID,
        executableOverridePath: String? = nil,
        extraArguments: [String] = [],
        extraEnvironment: [String: String] = [:]
    ) -> AgentProviderLaunchSpec? {
        guard let descriptor = NativeAgentProviderDescriptor.builtIn(for: providerID) else {
            return nil
        }
        return AgentProviderLaunchSpec(
            providerID: descriptor.id,
            displayName: descriptor.displayName,
            protocolKind: descriptor.protocolKind,
            executableName: descriptor.executableName,
            defaultArguments: descriptor.defaultArguments,
            executableOverridePath: executableOverridePath,
            extraArguments: extraArguments,
            extraEnvironment: extraEnvironment
        )
    }

    public func mergingExtraEnvironment(
        _ entries: [String: String],
        overwrite: Bool = true
    ) -> AgentProviderLaunchSpec {
        guard !entries.isEmpty else { return self }
        var merged = extraEnvironment
        for (key, value) in entries where !value.isEmpty {
            if overwrite || merged[key]?.isEmpty != false {
                merged[key] = value
            }
        }
        return AgentProviderLaunchSpec(
            providerID: providerID,
            displayName: displayName,
            protocolKind: protocolKind,
            executableName: executableName,
            defaultArguments: defaultArguments,
            executableOverridePath: executableOverridePath,
            extraArguments: extraArguments,
            extraEnvironment: merged
        )
    }

    public func makeLocalAdapter() -> any AgentProviderAdapter {
        switch protocolKind {
        case .acp:
            let descriptor = NativeAgentProviderDescriptor(
                id: providerID,
                displayName: displayName,
                brandIconID: nil,
                executableName: executableName,
                defaultArguments: defaultArguments,
                protocolKind: .acp
            )
            return ACPAdapter.localProcess(
                descriptor: descriptor,
                executableOverridePath: executableOverridePath,
                extraArguments: extraArguments,
                extraEnvironment: extraEnvironment
            )
        case .codexAppServer:
            return CodexAppServerAdapter.localProcess(
                executableOverridePath: executableOverridePath,
                extraArguments: extraArguments,
                extraEnvironment: extraEnvironment
            )
        case .piRPC:
            return PiRPCAdapter.localProcess(
                executableOverridePath: executableOverridePath,
                extraArguments: extraArguments,
                extraEnvironment: extraEnvironment
            )
        }
    }
}
