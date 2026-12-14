import AppKit
import KeyboardShortcuts
import SwiftUI

@MainActor
struct KeybindingSettingsPane: View {
    @State private var recordingAction: KeybindingAction?

    @Environment(\.settingsHighlight) private var highlight
    @State private var expanded: Set<String> = ["Application", "Tabs"]

    var body: some View {
        Form {
            if let action = KeybindingAction.allCases.first(where: { $0.title == highlight }) {
                Section(action.groupTitle) { shortcut(action) }
            } else {
                ForEach(["Application", "Workspaces", "Panes", "Tabs"], id: \.self) { title in
                    let actions = KeybindingAction.allCases.filter { $0.groupTitle == title }
                    Section {
                        DisclosureGroup(isExpanded: Binding(
                            get: { expanded.contains(title) },
                            set: { open in
                                if open { expanded.insert(title) }
                                else {
                                    expanded.remove(title)
                                    if recordingAction?.groupTitle == title { recordingAction = nil }
                                }
                            }
                        )) {
                            ForEach(actions) { action in shortcut(action) }
                        } label: {
                            HStack {
                                Text(title).fontWeight(.medium)
                                Spacer()
                                Text("\(actions.count)").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: highlight) { recordingAction = nil }
        .settingsReset("all keyboard shortcut") {
            recordingAction = nil
            KeybindingSettings.resetAllShortcuts()
        }
    }

    private func shortcut(_ action: KeybindingAction) -> some View {
        KeybindingActionRow(
            action: action,
            isRecording: recordingAction == action,
            onStartRecording: { recordingAction = action },
            onFinishRecording: { if recordingAction == action { recordingAction = nil } }
        )
        .settingsTarget(action.title)
    }
}

@MainActor
private struct KeybindingActionRow: View {
    let action: KeybindingAction
    let isRecording: Bool
    let onStartRecording: () -> Void
    let onFinishRecording: () -> Void
    @State private var shortcutDisplay = ""

    var body: some View {
        HStack(spacing: 12) {
            Text(action.title)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            if isRecording {
                FocusedShortcutRecorder(
                    action: action,
                    onChange: { KeybindingSettings.notifyChange(for: action) },
                    onFinish: onFinishRecording
                )
                .frame(width: 170, alignment: .trailing)
            } else {
                Button(shortcutDisplay.isEmpty ? "Record Shortcut" : shortcutDisplay, action: onStartRecording)
                    .accessibilityLabel("Record shortcut for \(action.title)")
                    .accessibilityValue(shortcutDisplay)
                    .contextMenu {
                        Button("Reset to Default") { KeybindingSettings.resetShortcut(for: action) }
                    }
            }
        }
        .onAppear { shortcutDisplay = KeybindingSettings.displayShortcut(for: action) ?? "" }
        .onReceive(NotificationCenter.default.publisher(for: KeybindingSettings.didChangeNotification)) { _ in
            shortcutDisplay = KeybindingSettings.displayShortcut(for: action) ?? ""
        }
    }
}

struct FocusedShortcutRecorder: NSViewRepresentable {
    let action: KeybindingAction
    let onChange: () -> Void
    let onFinish: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeNSView(context: Context) -> KeyboardShortcuts.RecorderCocoa {
        let recorder = KeyboardShortcuts.RecorderCocoa(for: action.shortcutName) { _ in
            onChange()
            onFinish()
        }
        let coordinator = context.coordinator
        coordinator.recorder = recorder
        context.coordinator.observer = NotificationCenter.default.addObserver(
            forName: NSControl.textDidEndEditingNotification,
            object: recorder,
            queue: .main
        ) { _ in
            // AppKit may end and restart editing while updating the recorder.
            Task { @MainActor in
                guard let recorder = coordinator.recorder else { return }
                if let editor = recorder.currentEditor(), recorder.window?.firstResponder === editor {
                    return
                }
                coordinator.onFinish()
            }
        }
        DispatchQueue.main.async {
            DispatchQueue.main.async {
                guard let window = recorder.window, recorder.canBecomeKeyView else { return }
                window.makeFirstResponder(recorder)
            }
        }
        return recorder
    }

    func updateNSView(_ recorder: KeyboardShortcuts.RecorderCocoa, context: Context) {
        recorder.shortcutName = action.shortcutName
    }

    static func dismantleNSView(_ recorder: KeyboardShortcuts.RecorderCocoa, coordinator: Coordinator) {
        if let observer = coordinator.observer {
            NotificationCenter.default.removeObserver(observer)
        }
        coordinator.observer = nil
        coordinator.recorder = nil
    }

    @MainActor
    final class Coordinator {
        let onFinish: () -> Void
        weak var recorder: KeyboardShortcuts.RecorderCocoa?
        var observer: NSObjectProtocol?

        init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }
    }
}

#Preview("Keybinding Settings") {
    KeybindingSettingsPane()
        .padding(24)
        .frame(width: 620)
        .background(Color(nsColor: .windowBackgroundColor))
}
