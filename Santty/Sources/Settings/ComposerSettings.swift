import SwiftUI

enum ComposerSlashPaletteTrigger: String, Codable, CaseIterable, Sendable {
    case atStart
    case anywhere
    case manual

    var title: String {
        switch self {
        case .atStart: "Typing / at start"
        case .anywhere: "Typing / anywhere"
        case .manual: "Shortcut or button only"
        }
    }
}

struct ComposerAccessoryPreferences: Codable, Equatable, Sendable {
    var slashPaletteTrigger: ComposerSlashPaletteTrigger = .atStart
    var showsPaletteButton: Bool = false

    init(
        slashPaletteTrigger: ComposerSlashPaletteTrigger = .atStart,
        showsPaletteButton: Bool = false
    ) {
        self.slashPaletteTrigger = slashPaletteTrigger
        self.showsPaletteButton = showsPaletteButton
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        slashPaletteTrigger = try container.decodeIfPresent(
            ComposerSlashPaletteTrigger.self,
            forKey: .slashPaletteTrigger
        ) ?? .atStart
        showsPaletteButton = try container.decodeIfPresent(
            Bool.self,
            forKey: .showsPaletteButton
        ) ?? false
    }
}

@MainActor
final class ComposerSettings: ObservableObject {
    static let shared = ComposerSettings()
    private static let key = "agent.composer.writing"
    static let accessoryKey = "agent.composer.accessory"
    @Published var value: ComposerPreferences {
        didSet {
            if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: Self.key) }
        }
    }
    @Published var accessory: ComposerAccessoryPreferences {
        didSet {
            if let data = try? JSONEncoder().encode(accessory) { UserDefaults.standard.set(data, forKey: Self.accessoryKey) }
        }
    }

    private init() {
        value = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(ComposerPreferences.self, from: $0) } ?? ComposerPreferences()
        accessory = UserDefaults.standard.data(forKey: Self.accessoryKey)
            .flatMap { try? JSONDecoder().decode(ComposerAccessoryPreferences.self, from: $0) } ?? ComposerAccessoryPreferences()
    }
}

struct ComposerSettingsSection: View {
    @ObservedObject private var store = ComposerSettings.shared
    @State private var isRecordingPaletteShortcut = false
    @State private var key = ""
    @State private var models: [String] = []
    @State private var sample = "Please review the changes and"
    @State private var result = ""
    @State private var work: Task<Void, Never>?
    private var settings: ComposerPreferences { store.value }

    var body: some View {
        Section("Composer Accessory") {
            Picker("Open Palette", selection: $store.accessory.slashPaletteTrigger) {
                ForEach(ComposerSlashPaletteTrigger.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            Toggle("Show Palette Button", isOn: $store.accessory.showsPaletteButton)
            KeybindingActionRow(
                action: .openComposerPalette,
                isRecording: isRecordingPaletteShortcut,
                onStartRecording: { isRecordingPaletteShortcut = true },
                onFinishRecording: { isRecordingPaletteShortcut = false }
            )
            Text("The shortcut opens the palette in all modes. Enable Show Palette Button to keep a quick-access button at the bottom-left of the composer.")
                .font(.callout).foregroundStyle(.secondary)
        }
        Section("Writing Assistance") {
            Toggle("Inline Completions", isOn: $store.value.completions)
            Toggle("Grammar & Spelling", isOn: $store.value.corrections)
            Picker("Completion Length", selection: $store.value.short) {
                Text("Short phrase").tag(true)
                Text("Full clause").tag(false)
            }
            Picker("Suggestion Delay", selection: $store.value.delay) {
                ForEach([150, 300, 500, 800], id: \.self) { Text("\($0) ms").tag($0) }
            }
            Text("Tab accepts the suggestion. Esc dismisses it. Return sends only your text.")
                .font(.callout).foregroundStyle(.secondary)
        }
        Section("Intelligence Provider") {
            Picker("Provider", selection: $store.value.provider) {
                ForEach(ComposerPreferences.Provider.allCases, id: \.self) { provider in
                    Text(provider.rawValue).tag(provider)
                }
            }
            if settings.provider == .apple {
                Text(ComposerPreferences.appleStatus ?? "Available on this Mac · On-device processing")
                    .foregroundStyle(.secondary)
                Toggle("Use Recent Conversation", isOn: $store.value.appleContext)
            } else {
                serverFields
            }
        }
        Section("Try Suggestions") {
            TextField("Sample text", text: $sample, axis: .vertical).lineLimit(1...4)
            HStack {
                Button("Try Completion") { trySample(.complete) }
                Button("Check Grammar") { trySample(.correct) }
            }.disabled(sample.isEmpty || work != nil)
            if work != nil { ProgressView().controlSize(.small) }
            if !result.isEmpty { Text(result).textSelection(.enabled) }
        }
        .onChange(of: settings) { old, new in
            cancel()
            if old.provider != new.provider || old.server.address != new.server.address {
                key = ""
                models = []
            }
        }
        .onChange(of: sample) { cancel() }
        .onDisappear { cancel() }
    }

    @ViewBuilder private var serverFields: some View {
        let local = settings.provider == .local
        if local {
            Picker("Server", selection: Binding(get: {
                switch settings.server.address {
                case "http://localhost:11434/v1": "Ollama"
                case "http://localhost:1234/v1": "LM Studio"
                default: "Custom"
                }
            }, set: { name in
                store.value.server = .init(address: name == "Custom" ? "" :
                    (name == "Ollama" ? "http://localhost:11434/v1" : "http://localhost:1234/v1"))
            })) {
                ForEach(["Ollama", "LM Studio", "Custom"], id: \.self) { Text($0) }
            }
        }
        TextField("Base URL", text: Binding(get: { settings.server.address }, set: {
            store.value.server = .init(address: $0, model: settings.server.model)
        }))
        HStack {
            SecureField("API Key", text: $key, prompt: Text("Stored in Keychain"))
            Button("Save") { save(key) }.disabled(key.isEmpty)
            Button("Remove", role: .destructive) { save("") }
        }.disabled(work != nil)
        HStack {
            TextField("Model ID", text: $store.value.server.model)
            if !models.isEmpty {
                Menu("Choose") {
                    ForEach(models, id: \.self) { name in Button(name) { store.value.server.model = name } }
                }.fixedSize()
            }
            Button("Load Models") {
                let snapshot = settings
                run {
                    let list = try await ComposerWritingService.models(snapshot)
                    try Task.checkCancellation()
                    models = list
                    return "\(list.count) models available."
                }
            }
            Button("Test Connection") { trySample(.complete, test: true) }
        }.disabled(work != nil)
        Text("Automatic suggestions send unsent draft text to this server. Recent conversation adds up to three turns. The server may forward data to other services. Tests send only sample text.")
            .font(.callout).foregroundStyle(.secondary)
        Toggle("Allow Drafts for This Server", isOn: $store.value.server.enabled)
            .disabled((try? settings.server.url(local: local)) == nil || settings.server.model.isEmpty)
        Toggle("Use Recent Conversation", isOn: $store.value.server.context)
            .disabled(!settings.server.enabled)
    }

    private func cancel() {
        work?.cancel()
        work = nil
        result = ""
    }

    private func run(_ operation: @escaping @MainActor () async throws -> String) {
        cancel()
        work = Task {
            do {
                let message = try await operation()
                guard !Task.isCancelled else { return }
                result = message
            } catch {
                guard !Task.isCancelled else { return }
                result = (error as? WritingError)?.rawValue ?? "Request failed. Check the model and connection."
            }
            work = nil
        }
    }

    private func save(_ secret: String) {
        let snapshot = settings
        run {
            let url = try snapshot.server.url(local: snapshot.provider == .local)
            try await Task.detached { try ComposerAPIKey.save(secret, for: url) }.value
            key = ""
            return secret.isEmpty ? "Key removed." : "Key saved in Keychain."
        }
    }

    private func trySample(_ action: ComposerWritingService.Action, test: Bool = false) {
        let input = ComposerWritingService.Input(conversation: "", draft: test ? "Please review the" : sample)
        let snapshot = settings
        run {
            let start = ContinuousClock.now
            let answer = try await ComposerWritingService.generate(action, input: input, settings: snapshot)
            let time = start.duration(to: .now).components
            let ms = time.seconds * 1000 + time.attoseconds / 1_000_000_000_000_000
            let preview: String
            if test { preview = "Connected" }
            else if action == .complete {
                preview = ComposerSuggestion.suffix(answer, after: input.draft, short: snapshot.short) ?? "No suggestion"
            } else if let fix = ComposerSuggestion.correction(answer, in: input.draft) {
                preview = "\(fix.original) → \(fix.replacement)"
            } else { preview = "No correction" }
            return "\(preview) · \(ms) ms"
        }
    }
}
