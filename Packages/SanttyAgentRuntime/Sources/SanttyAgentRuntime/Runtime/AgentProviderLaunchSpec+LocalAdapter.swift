import Foundation

extension AgentProviderLaunchSpec {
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
