import Foundation

struct AgentKind: RawRepresentable, Codable, Sendable, Equatable {
    let rawValue: String
    let customDisplayName: String?

    init(rawValue: String) {
        self.rawValue = rawValue.lowercased()
        self.customDisplayName = nil
    }

    init(rawValue: String, displayName: String?) {
        self.rawValue = rawValue.lowercased()
        let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.customDisplayName = trimmed?.isEmpty == false ? trimmed : nil
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue == rhs.rawValue && lhs.displayName == rhs.displayName
    }

    static let claude = Self(rawValue: "claude")
    static let codex = Self(rawValue: "codex")
    var brandIcon: BrandIcon? {
        switch rawValue {
        case "claude", "claude-code", "claude_code", "claude code", "claude-acp": .claudeCode
        case "codex": .codex
        case "pi", "pi-coding-agent": .pi
        case "opencode", "open-code": .opencode
        case "hermes", "hermes-agent", "hermes-acp": .hermes
        case "freehand": .freehand
        case "copilot", "github-copilot", "github_copilot", "github copilot", "copilot-cli": .copilot
        case "antigravity", "google-antigravity", "google_antigravity", "google antigravity", "agy": .antigravity
        default: nil
        }
    }
    var displayName: String {
        if let customDisplayName { return customDisplayName }
        switch brandIcon {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .pi: return "pi"
        case .opencode: return "OpenCode"
        case .hermes: return "Hermes Agent"
        case .freehand: return "Freehand"
        case .copilot: return "GitHub Copilot"
        case .antigravity: return "Antigravity"
        case .herdr, nil:
            if rawValue == "gemini" || rawValue == "gemini-cli" { return "Gemini" }
            return rawValue.isEmpty || rawValue == "agent" ? "Agent" : rawValue
        }
    }
}
