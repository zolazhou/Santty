import Foundation

public struct NativeAgentProviderID: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static let antigravity = Self(rawValue: "antigravity")
    public static let codex = Self(rawValue: "codex")
    public static let pi = Self(rawValue: "pi")
    public static let claudeCode = Self(rawValue: "claude-acp")
    public static let opencode = Self(rawValue: "opencode")
    public static let hermes = Self(rawValue: "hermes")
    public static let copilot = Self(rawValue: "copilot")
    public static let gemini = Self(rawValue: "gemini")
}

public enum NativeAgentProtocolKind: String, Codable, Sendable, Equatable {
    case acp
    case codexAppServer
    case piRPC
}

public enum NativeAgentPermissionMode: String, Codable, Sendable, CaseIterable, Equatable {
    case ask
    case autoEdit
    case auto
    case fullAccess

    public var displayName: String {
        switch self {
        case .ask: "Ask"
        case .autoEdit: "Auto Edit"
        case .auto: "Auto"
        case .fullAccess: "Full Access"
        }
    }

    public func subtitle(for provider: NativeAgentProviderID?) -> String {
        guard provider == .hermes else { return subtitle }
        return self == .autoEdit ? "Allow safe workspace and temporary edits" : "Ask before edits. Hermes checks commands."
    }

    public var subtitle: String {
        switch self {
        case .ask: "Confirm commands & edits"
        case .autoEdit: "Auto-approve workspace edits, ask on shell"
        case .auto: "Auto-approve routine actions, ask on risky ones"
        case .fullAccess: "Run without prompting"
        }
    }

    /// Standard permission modes for providers that do not advertise native Auto review.
    public static let standardWithoutAuto: [NativeAgentPermissionMode] = [.ask, .autoEdit, .fullAccess]
}

public struct NativeAgentCapabilities: Codable, Sendable, Equatable {
    public var supportsResume: Bool = false
    public var supportsSessionList: Bool = false
    public var supportsImageInput: Bool = false
    public var supportsModelSelection: Bool = false
    public var supportsPermissionModes: Bool = false
    public var supportedPermissionModes: [NativeAgentPermissionMode] = []
    public var supportsSteering: Bool = false
    public var supportsSlashCommands: Bool = false

    public init(
        supportsResume: Bool = false,
        supportsSessionList: Bool = false,
        supportsImageInput: Bool = false,
        supportsModelSelection: Bool = false,
        supportsPermissionModes: Bool = false,
        supportedPermissionModes: [NativeAgentPermissionMode] = [],
        supportsSteering: Bool = false,
        supportsSlashCommands: Bool = false
    ) {
        self.supportsResume = supportsResume
        self.supportsSessionList = supportsSessionList
        self.supportsImageInput = supportsImageInput
        self.supportsModelSelection = supportsModelSelection
        self.supportsPermissionModes = supportsPermissionModes
        self.supportedPermissionModes = supportedPermissionModes
        self.supportsSteering = supportsSteering
        self.supportsSlashCommands = supportsSlashCommands
    }

    /// Ordered permission modes supported by this provider session.
    public var effectivePermissionModes: [NativeAgentPermissionMode] {
        guard supportsPermissionModes else { return [] }
        if !supportedPermissionModes.isEmpty {
            return NativeAgentPermissionMode.allCases.filter { supportedPermissionModes.contains($0) }
        }
        return NativeAgentPermissionMode.standardWithoutAuto
    }
}

/// Fail-closed workspace containment checks used by client-side `autoEdit` policies.
/// Resolves existing ancestors via POSIX `realpath` so symlinks and `..` segments cannot escape `workingDirectory`.
public enum NativeAgentWorkspacePathPolicy {
    public static let maxCheckedPaths = 256

    public static func isCheckablePath(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !raw.contains("\0") else { return false }
        if raw.hasPrefix("/") { return true }
        if raw.hasPrefix("~") { return false }
        if raw.contains("\\") { return false }
        // Reject URL schemes or Windows drive prefixes (e.g. `file://...`, `C:...`)
        if let colon = raw.firstIndex(of: ":"), colon > raw.startIndex {
            let prefix = raw[..<colon]
            if prefix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "." || $0 == "-") }),
               prefix.first?.isLetter == true {
                return false
            }
        }
        return true
    }

    public static func isWithinWorkspace(path rawPath: String, workingDirectory: String) -> Bool {
        guard isCheckablePath(rawPath),
              !workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let canonicalRoot = canonicalPathForContainment(workingDirectory)
        else {
            return false
        }

        let resolved: String
        if rawPath.hasPrefix("/") {
            resolved = rawPath
        } else {
            let base = workingDirectory.hasSuffix("/") ? workingDirectory : workingDirectory + "/"
            resolved = base + rawPath
        }

        guard let canonicalTarget = canonicalPathForContainment(resolved) else {
            return false
        }
        if canonicalTarget == canonicalRoot { return true }
        let rootPrefix = canonicalRoot == "/" ? "/" : canonicalRoot + "/"
        return canonicalTarget.hasPrefix(rootPrefix)
    }

    public static func allPathsWithinWorkspace(_ paths: [String], workingDirectory: String) -> Bool {
        guard !paths.isEmpty, paths.count <= maxCheckedPaths else { return false }
        return paths.allSatisfy { isWithinWorkspace(path: $0, workingDirectory: workingDirectory) }
    }

    /// Canonicalizes an existing path or the deepest existing ancestor for a new path, failing closed on I/O errors.
    /// Does not collapse `..` lexically before `realpath`, so symlink + `..` traversal cannot escape `workingDirectory`.
    public static func canonicalPathForContainment(_ rawPath: String) -> String? {
        guard !rawPath.isEmpty, !rawPath.contains("\0") else { return nil }
        var candidate = rawPath
        while candidate.count > 1, candidate.hasSuffix("/") {
            candidate.removeLast()
        }
        var missingSuffix: [String] = []

        while true {
            if let resolved = resolveRealpath(candidate) {
                if missingSuffix.isEmpty {
                    return resolved
                }
                var url = URL(fileURLWithPath: resolved)
                for component in missingSuffix {
                    url.appendPathComponent(component)
                }
                return url.path
            }

            let statResult = PlatformPOSIX.lstatExists(candidate)
            if statResult.exists {
                // Path exists (e.g. dangling symlink or unreadable target) but realpath failed -> fail closed.
                return nil
            }
            if statResult.errnoValue != ENOENT {
                return nil
            }

            guard let slashIndex = candidate.lastIndex(of: "/") else {
                return nil
            }
            let name = String(candidate[candidate.index(after: slashIndex)...])
            if name.isEmpty || name == "." || name == ".." {
                return nil
            }
            missingSuffix.insert(name, at: 0)
            if slashIndex == candidate.startIndex {
                candidate = "/"
            } else {
                candidate = String(candidate[..<slashIndex])
                while candidate.count > 1, candidate.hasSuffix("/") {
                    candidate.removeLast()
                }
            }
        }
    }

    private static func resolveRealpath(_ path: String) -> String? {
        PlatformPOSIX.resolveRealpath(path)
    }
}

public struct NativeAgentReasoningOption: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let label: String
    /// Optional underlying model ID used by providers (such as Antigravity ACP) that encode
    /// reasoning effort as distinct model IDs (e.g. `gemini-4-neon-high`).
    public let variantModelID: String?

    public init(id: String, label: String? = nil, variantModelID: String? = nil) {
        self.id = id
        self.label = label ?? Self.displayLabel(for: id)
        self.variantModelID = variantModelID
    }

    public static func displayLabel(for raw: String) -> String {
        switch raw.lowercased() {
        case "off", "none": "Off"
        case "minimal": "Minimal"
        case "low": "Low"
        case "medium": "Medium"
        case "high": "High"
        case "xhigh", "extra_high", "extra-high": "XHigh"
        default: raw.prefix(1).uppercased() + raw.dropFirst()
        }
    }

    public static func sortOrder(for raw: String) -> Int {
        switch raw.lowercased() {
        case "off", "none": 0
        case "minimal": 1
        case "low": 2
        case "medium": 3
        case "high": 4
        case "xhigh", "extra_high", "extra-high": 5
        default: 10
        }
    }

    public static let standardPiThinkingLevels: [NativeAgentReasoningOption] = [
        .init(id: "off", label: "Off"),
        .init(id: "minimal", label: "Minimal"),
        .init(id: "low", label: "Low"),
        .init(id: "medium", label: "Medium"),
        .init(id: "high", label: "High"),
        .init(id: "xhigh", label: "XHigh"),
    ]
}

public struct NativeAgentModelInfo: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let displayName: String
    public let detail: String?
    public let reasoningOptions: [NativeAgentReasoningOption]
    public let defaultReasoningID: String?

    public init(
        id: String,
        displayName: String? = nil,
        detail: String? = nil,
        reasoningOptions: [NativeAgentReasoningOption] = [],
        defaultReasoningID: String? = nil
    ) {
        self.id = id
        self.displayName = displayName ?? id
        self.detail = detail
        self.reasoningOptions = reasoningOptions
        self.defaultReasoningID = defaultReasoningID
    }

    /// Resolves the concrete wire model ID for a selected reasoning effort.
    public func wireModelID(forReasoning reasoningID: String?) -> String {
        if let reasoningID,
           let matched = reasoningOptions.first(where: { $0.id.lowercased() == reasoningID.lowercased() }),
           let variant = matched.variantModelID {
            return variant
        }
        if let defaultID = defaultReasoningID,
           let matched = reasoningOptions.first(where: { $0.id.lowercased() == defaultID.lowercased() }),
           let variant = matched.variantModelID {
            return variant
        }
        return reasoningOptions.first?.variantModelID ?? id
    }

    /// Collapses flat variant lists such as `gemini-4-neon-high` ("Gemini 4 Neon (High)")
    /// into grouped model families with reasoning effort tiers.
    public static func groupedFromVariantEntries(
        _ entries: [(id: String, name: String, detail: String?)],
        selectedRawID: String?
    ) -> (models: [NativeAgentModelInfo], selectedModelID: String?, selectedReasoningID: String?) {
        let knownLevels = ["xhigh", "high", "medium", "low", "minimal", "off"]

        func splitVariant(id: String, name: String) -> (baseID: String, baseName: String, level: String)? {
            let lowerID = id.lowercased()
            for level in knownLevels {
                if lowerID.hasSuffix("-\(level)") || lowerID.hasSuffix("_\(level)") {
                    let baseID = String(id.dropLast(level.count + 1))
                    guard !baseID.isEmpty else { continue }
                    var baseName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let parenSuffix = "(\(NativeAgentReasoningOption.displayLabel(for: level)))"
                    if baseName.lowercased().hasSuffix(parenSuffix.lowercased()) {
                        baseName = String(baseName.dropLast(parenSuffix.count)).trimmingCharacters(in: .whitespaces)
                    } else if baseName.lowercased().hasSuffix(" \(level)") {
                        baseName = String(baseName.dropLast(level.count + 1)).trimmingCharacters(in: .whitespaces)
                    }
                    return (baseID, baseName.isEmpty ? baseID : baseName, level)
                }
            }
            return nil
        }

        struct Bucket {
            public let id: String
            public var name: String
            public var detail: String?
            public var variants: [NativeAgentReasoningOption]
        }

        var order: [String] = []
        var buckets: [String: Bucket] = [:]
        var rawToSelection: [String: (modelID: String, reasoningID: String?)] = [:]

        for entry in entries {
            if let split = splitVariant(id: entry.id, name: entry.name) {
                if buckets[split.baseID] == nil {
                    order.append(split.baseID)
                    buckets[split.baseID] = Bucket(id: split.baseID, name: split.baseName, detail: entry.detail, variants: [])
                }
                let option = NativeAgentReasoningOption(id: split.level, variantModelID: entry.id)
                if buckets[split.baseID]?.variants.contains(where: { $0.id == option.id }) == false {
                    buckets[split.baseID]?.variants.append(option)
                }
                rawToSelection[entry.id] = (split.baseID, split.level)
            } else {
                if buckets[entry.id] == nil {
                    order.append(entry.id)
                    buckets[entry.id] = Bucket(id: entry.id, name: entry.name, detail: entry.detail, variants: [])
                }
                rawToSelection[entry.id] = (entry.id, nil)
            }
        }

        let models: [NativeAgentModelInfo] = order.compactMap { key in
            guard let bucket = buckets[key] else { return nil }
            let sortedVariants = bucket.variants.sorted {
                NativeAgentReasoningOption.sortOrder(for: $0.id) < NativeAgentReasoningOption.sortOrder(for: $1.id)
            }
            if sortedVariants.count == 1, let sole = sortedVariants.first {
                // Keep single-variant model with its single reasoning badge so the UI shows e.g. "Gemini 4 Carbon · Medium"
                return NativeAgentModelInfo(
                    id: bucket.id,
                    displayName: bucket.name,
                    detail: bucket.detail,
                    reasoningOptions: [sole],
                    defaultReasoningID: sole.id
                )
            }
            let preferredDefault = sortedVariants.first(where: { $0.id == "medium" })?.id
                ?? sortedVariants.first(where: { $0.id == "high" })?.id
                ?? sortedVariants.first?.id
            return NativeAgentModelInfo(
                id: bucket.id,
                displayName: bucket.name,
                detail: bucket.detail,
                reasoningOptions: sortedVariants,
                defaultReasoningID: preferredDefault
            )
        }

        let resolvedSelection = selectedRawID.flatMap { rawToSelection[$0] }
        let selectedModelID = resolvedSelection?.modelID ?? models.first?.id
        let selectedReasoningID = resolvedSelection?.reasoningID
            ?? models.first(where: { $0.id == selectedModelID })?.defaultReasoningID

        return (models, selectedModelID, selectedReasoningID)
    }

    /// Resolves a requested `(modelID, reasoningEffort)` against an available model list.
    /// Returns `nil` when `models` is non-empty and the requested model is no longer available.
    public static func resolveSelection(
        requestedModelID: String?,
        requestedReasoningEffort: String?,
        in models: [NativeAgentModelInfo]
    ) -> (modelID: String, reasoningEffort: String?)? {
        guard let rawModelID = requestedModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawModelID.isEmpty
        else {
            return nil
        }
        let normalizedEffort: String? = {
            let trimmed = requestedReasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty == false) ? trimmed : nil
        }()
        guard !models.isEmpty else {
            return (rawModelID, normalizedEffort)
        }

        if let matched = models.first(where: { $0.id == rawModelID }) {
            let resolvedReasoning: String?
            if matched.reasoningOptions.isEmpty {
                resolvedReasoning = nil
            } else if let normalizedEffort,
                      let option = matched.reasoningOptions.first(where: {
                          $0.id.lowercased() == normalizedEffort.lowercased()
                      }) {
                resolvedReasoning = option.id
            } else {
                resolvedReasoning = matched.defaultReasoningID ?? matched.reasoningOptions.first?.id
            }
            return (matched.id, resolvedReasoning)
        }

        for model in models {
            if let variantOption = model.reasoningOptions.first(where: { $0.variantModelID == rawModelID }) {
                let resolvedReasoning = normalizedEffort.flatMap { effort in
                    model.reasoningOptions.first(where: { $0.id.lowercased() == effort.lowercased() })?.id
                } ?? variantOption.id
                return (model.id, resolvedReasoning)
            }
        }

        return nil
    }
}

public struct NativeAgentProviderDescriptor: Codable, Sendable, Equatable {
    public let id: NativeAgentProviderID
    public let displayName: String
    public let brandIconID: String?
    public let executableName: String
    public let defaultArguments: [String]
    public let protocolKind: NativeAgentProtocolKind

    public init(
        id: NativeAgentProviderID,
        displayName: String,
        brandIconID: String? = nil,
        executableName: String,
        defaultArguments: [String],
        protocolKind: NativeAgentProtocolKind
    ) {
        self.id = id
        self.displayName = displayName
        self.brandIconID = brandIconID
        self.executableName = executableName
        self.defaultArguments = defaultArguments
        self.protocolKind = protocolKind
    }

    public static let antigravity = NativeAgentProviderDescriptor(
        id: .antigravity,
        displayName: "Antigravity",
        brandIconID: "antigravity",
        executableName: "agy",
        defaultArguments: ["acp", "--stdio"],
        protocolKind: .acp
    )

    public static let codex = NativeAgentProviderDescriptor(
        id: .codex,
        displayName: "Codex",
        brandIconID: "codex",
        executableName: "codex",
        defaultArguments: ["app-server"],
        protocolKind: .codexAppServer
    )

    public static let pi = NativeAgentProviderDescriptor(
        id: .pi,
        displayName: "pi",
        brandIconID: "pi",
        executableName: "pi",
        defaultArguments: ["--mode", "rpc"],
        protocolKind: .piRPC
    )

    public static let claudeCode = NativeAgentProviderDescriptor(
        id: .claudeCode,
        displayName: "Claude Code",
        brandIconID: "claudecode",
        executableName: "claude-agent-acp",
        defaultArguments: [],
        protocolKind: .acp
    )

    public static let opencode = NativeAgentProviderDescriptor(
        id: .opencode,
        displayName: "OpenCode",
        brandIconID: "opencode",
        executableName: "opencode",
        defaultArguments: ["acp"],
        protocolKind: .acp
    )

    public static let hermes = NativeAgentProviderDescriptor(
        id: .hermes,
        displayName: "Hermes Agent",
        brandIconID: "hermes",
        executableName: "hermes-acp",
        defaultArguments: [],
        protocolKind: .acp
    )

    public static let builtInDefaults: [NativeAgentProviderDescriptor] = [
        .antigravity,
        .codex,
        .pi,
        .claudeCode,
        .opencode,
        .hermes,
    ]

    public static func builtIn(for id: NativeAgentProviderID) -> NativeAgentProviderDescriptor? {
        builtInDefaults.first { $0.id == id }
    }
}
