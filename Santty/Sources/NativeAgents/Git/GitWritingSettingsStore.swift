import Combine
import Foundation

/// Central `@MainActor` settings store for Git commit & PR writing preferences.
@MainActor
final class GitWritingSettingsStore: ObservableObject {
    static let shared = GitWritingSettingsStore()

    private let defaults: UserDefaults

    private let styleModeKey = "nativeAgents.git.styleMode.v1"
    private let customInstructionsKey = "nativeAgents.git.customInstructions.v1"
    private let followPRTemplatesKey = "nativeAgents.git.followPRTemplates.v1"
    private let writerCLIKey = "nativeAgents.git.writerCLI.v1"
    private let modelOverrideKey = "nativeAgents.git.modelOverride.v1"
    private let defaultActionKey = "nativeAgents.git.defaultAction.v1"

    @Published var styleMode: GitWritingStyleMode {
        didSet { defaults.set(styleMode.rawValue, forKey: styleModeKey) }
    }

    @Published var customInstructions: String {
        didSet { defaults.set(customInstructions, forKey: customInstructionsKey) }
    }

    @Published var followChangeRequestTemplates: Bool {
        didSet { defaults.set(followChangeRequestTemplates, forKey: followPRTemplatesKey) }
    }

    @Published var writerCLI: GitTextGeneratorCLI {
        didSet { defaults.set(writerCLI.rawValue, forKey: writerCLIKey) }
    }

    @Published var modelOverride: String {
        didSet { defaults.set(modelOverride, forKey: modelOverrideKey) }
    }

    @Published var defaultAction: GitStackedAction {
        didSet { defaults.set(defaultAction.rawValue, forKey: defaultActionKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let rawStyle = defaults.string(forKey: styleModeKey),
           let decoded = GitWritingStyleMode(rawValue: rawStyle) {
            self.styleMode = decoded
        } else {
            self.styleMode = .conventionalCommits
        }

        self.customInstructions = defaults.string(forKey: customInstructionsKey) ?? ""

        if defaults.object(forKey: followPRTemplatesKey) != nil {
            self.followChangeRequestTemplates = defaults.bool(forKey: followPRTemplatesKey)
        } else {
            self.followChangeRequestTemplates = true
        }

        if let rawCLI = defaults.string(forKey: writerCLIKey),
           let decoded = GitTextGeneratorCLI(rawValue: rawCLI) {
            self.writerCLI = decoded
        } else {
            self.writerCLI = .auto
        }

        self.modelOverride = defaults.string(forKey: modelOverrideKey) ?? ""

        if let rawAction = defaults.string(forKey: defaultActionKey),
           let decoded = GitStackedAction(rawValue: rawAction) {
            self.defaultAction = decoded
        } else {
            self.defaultAction = .commit
        }
    }

    func makeWritingSettings(
        styleOverride: GitWritingStyleMode? = nil,
        isRemote: Bool = false
    ) -> GitWritingSettings {
        let trimmedModel = modelOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCustom = customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        let executableOverride: String?
        if !isRemote {
            switch writerCLI {
            case .codex:
                executableOverride = NativeAgentSettingsStore.shared.executableOverride(for: .codex)
            case .pi:
                executableOverride = NativeAgentSettingsStore.shared.executableOverride(for: .pi)
            case .claude, .auto:
                executableOverride = nil
            }
        } else {
            executableOverride = nil
        }

        let settings = GitWritingSettings(
            styleMode: styleOverride ?? styleMode,
            customInstructions: trimmedCustom.isEmpty ? nil : trimmedCustom,
            followChangeRequestTemplates: followChangeRequestTemplates,
            writerCLI: writerCLI,
            modelOverride: trimmedModel.isEmpty ? nil : trimmedModel,
            executableOverridePath: executableOverride
        )
        return isRemote ? settings.sanitizedForRemote() : settings
    }
}
