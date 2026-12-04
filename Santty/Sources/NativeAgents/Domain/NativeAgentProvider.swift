import Foundation

struct NativeAgentProviderID: RawRepresentable, Codable, Sendable, Hashable {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static let antigravity = Self(rawValue: "antigravity")
    static let codex = Self(rawValue: "codex")
    static let pi = Self(rawValue: "pi")
    static let opencode = Self(rawValue: "opencode")
    static let copilot = Self(rawValue: "copilot")
    static let gemini = Self(rawValue: "gemini")
}

enum NativeAgentProtocolKind: String, Codable, Sendable, Equatable {
    case acp
    case codexAppServer
    case piRPC
}

enum NativeAgentPermissionMode: String, Codable, Sendable, CaseIterable, Equatable {
    case ask
    case autoEdit
    case fullAccess

    var displayName: String {
        switch self {
        case .ask: "Ask"
        case .autoEdit: "Auto Edit"
        case .fullAccess: "Full Access"
        }
    }
}

struct NativeAgentCapabilities: Sendable, Equatable {
    var supportsResume: Bool = false
    var supportsSessionList: Bool = false
    var supportsImageInput: Bool = false
    var supportsModelSelection: Bool = false
    var supportsPermissionModes: Bool = false
    var supportsSteering: Bool = false
    var supportsSlashCommands: Bool = false
}

struct NativeAgentReasoningOption: Codable, Sendable, Equatable, Hashable, Identifiable {
    let id: String
    let label: String
    /// Optional underlying model ID used by providers (such as Antigravity ACP) that encode
    /// reasoning effort as distinct model IDs (e.g. `gemini-4-neon-high`).
    let variantModelID: String?

    init(id: String, label: String? = nil, variantModelID: String? = nil) {
        self.id = id
        self.label = label ?? Self.displayLabel(for: id)
        self.variantModelID = variantModelID
    }

    static func displayLabel(for raw: String) -> String {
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

    static func sortOrder(for raw: String) -> Int {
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

    static let standardPiThinkingLevels: [NativeAgentReasoningOption] = [
        .init(id: "off", label: "Off"),
        .init(id: "minimal", label: "Minimal"),
        .init(id: "low", label: "Low"),
        .init(id: "medium", label: "Medium"),
        .init(id: "high", label: "High"),
        .init(id: "xhigh", label: "XHigh"),
    ]
}

struct NativeAgentModelInfo: Codable, Sendable, Equatable, Hashable, Identifiable {
    let id: String
    let displayName: String
    let detail: String?
    let reasoningOptions: [NativeAgentReasoningOption]
    let defaultReasoningID: String?

    init(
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
    func wireModelID(forReasoning reasoningID: String?) -> String {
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
    static func groupedFromVariantEntries(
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
            let id: String
            var name: String
            var detail: String?
            var variants: [NativeAgentReasoningOption]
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
}

struct NativeAgentProviderDescriptor: Sendable, Equatable {
    let id: NativeAgentProviderID
    let displayName: String
    let brandIcon: BrandIcon?
    let executableName: String
    let defaultArguments: [String]
    let protocolKind: NativeAgentProtocolKind

    static let antigravity = NativeAgentProviderDescriptor(
        id: .antigravity,
        displayName: "Antigravity",
        brandIcon: .antigravity,
        executableName: "agy",
        defaultArguments: ["acp", "--stdio"],
        protocolKind: .acp
    )

    static let codex = NativeAgentProviderDescriptor(
        id: .codex,
        displayName: "Codex",
        brandIcon: .codex,
        executableName: "codex",
        defaultArguments: ["app-server"],
        protocolKind: .codexAppServer
    )

    static let pi = NativeAgentProviderDescriptor(
        id: .pi,
        displayName: "pi",
        brandIcon: .pi,
        executableName: "pi",
        defaultArguments: ["--mode", "rpc"],
        protocolKind: .piRPC
    )

    static let builtInDefaults: [NativeAgentProviderDescriptor] = [
        .antigravity,
        .codex,
        .pi,
    ]

    static func builtIn(for id: NativeAgentProviderID) -> NativeAgentProviderDescriptor? {
        builtInDefaults.first { $0.id == id }
    }
}
