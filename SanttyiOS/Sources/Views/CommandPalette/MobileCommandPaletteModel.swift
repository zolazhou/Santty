import Foundation
import SanttyAgentClient

@MainActor
struct MobileCommandPaletteItem: Identifiable {
    enum Kind {
        case action(@MainActor () -> Void)
        case subpage(@MainActor () -> MobileCommandPalettePage)
    }

    let id: String
    let title: String
    let subtitle: String?
    let keywords: [String]
    let shortcutHint: String?
    let isSelected: Bool
    let isDestructive: Bool
    let kind: Kind

    init(
        id: String,
        title: String,
        subtitle: String? = nil,
        keywords: [String] = [],
        shortcutHint: String? = nil,
        isSelected: Bool = false,
        isDestructive: Bool = false,
        kind: Kind
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.keywords = keywords
        self.shortcutHint = shortcutHint
        self.isSelected = isSelected
        self.isDestructive = isDestructive
        self.kind = kind
    }

    var opensSubpage: Bool {
        if case .subpage = kind { return true }
        return false
    }
}

@MainActor
struct MobileCommandPalettePage: Identifiable {
    let id: String
    let title: String
    let placeholder: String
    let items: [MobileCommandPaletteItem]
}

/// Fast fuzzy & substring scorer for the iOS Command Palette.
enum MobileCommandPaletteFilter {
    @MainActor
    static func filter(
        _ items: [MobileCommandPaletteItem],
        query: String
    ) -> [MobileCommandPaletteItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return items }

        let needle = trimmed.lowercased()
        let tokens = needle.split(whereSeparator: \.isWhitespace).map(String.init)
        var scored: [(index: Int, score: Int, item: MobileCommandPaletteItem)] = []
        scored.reserveCapacity(items.count)

        for (index, item) in items.enumerated() {
            if let score = matchScore(item: item, needle: needle, tokens: tokens) {
                scored.append((index, score, item))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }
        return scored.map(\.item)
    }

    @MainActor
    private static func matchScore(
        item: MobileCommandPaletteItem,
        needle: String,
        tokens: [String]
    ) -> Int? {
        let title = item.title.lowercased()
        let subtitle = (item.subtitle ?? "").lowercased()
        let keywords = item.keywords.joined(separator: " ").lowercased()
        let combined = [title, subtitle, keywords].filter { !$0.isEmpty }.joined(separator: " ")

        if title == needle { return 1000 }
        if title.hasPrefix(needle) { return 850 }
        if wordPrefixMatch(in: title, needle: needle) { return 750 }
        if title.contains(needle) { return 650 }
        if !subtitle.isEmpty, subtitle.contains(needle) { return 520 }
        if !keywords.isEmpty, keywords.contains(needle) { return 480 }

        if tokens.count > 1, tokens.allSatisfy({ combined.contains($0) }) {
            return 420
        }

        if let fuzzyTitle = subsequenceScore(needle: needle, haystack: title) {
            return 300 + fuzzyTitle
        }
        if let fuzzyCombined = subsequenceScore(needle: needle, haystack: combined) {
            return 150 + fuzzyCombined
        }
        return nil
    }

    private static func wordPrefixMatch(in text: String, needle: String) -> Bool {
        let words = text.split { !$0.isLetter && !$0.isNumber }
        return words.contains { $0.hasPrefix(needle) }
    }

    private static func subsequenceScore(needle: String, haystack: String) -> Int? {
        var needleIdx = needle.startIndex
        var hayIdx = haystack.startIndex
        var consecutive = 0
        var bonus = 0
        while needleIdx < needle.endIndex, hayIdx < haystack.endIndex {
            if needle[needleIdx] == haystack[hayIdx] {
                consecutive += 1
                bonus += consecutive * 4
                needleIdx = needle.index(after: needleIdx)
            } else {
                consecutive = 0
            }
            hayIdx = haystack.index(after: hayIdx)
        }
        guard needleIdx == needle.endIndex else { return nil }
        return max(1, bonus - max(0, haystack.count - needle.count))
    }
}

/// Builds Command Palette pages wired to live `SanttyMobileAppStore` state and optional current terminal context.
@MainActor
enum MobileCommandPaletteBuilder {
    struct TerminalContext {
        let hostController: HostConnectionController
        let session: MobileTerminalSessionController
        let canKill: Bool
        let hasZoomOverride: Bool
        let onToggleObserve: @MainActor () -> Void
        let onReconnect: @MainActor () -> Void
        let onCopyVisibleText: @MainActor () -> Void
        let onPaste: @MainActor () -> Void
        let onSendInterrupt: @MainActor () -> Void
        let onClearScreen: @MainActor () -> Void
        let onZoomIn: @MainActor () -> Void
        let onZoomOut: @MainActor () -> Void
        let onResetZoom: @MainActor () -> Void
        let onRequestKill: @MainActor () -> Void
    }

    static func makeRootPage(
        store: SanttyMobileAppStore,
        terminal: TerminalContext?,
        dismiss: @escaping @MainActor (_ restoreFocus: Bool) -> Void
    ) -> MobileCommandPalettePage {
        var items: [MobileCommandPaletteItem] = []

        let currentAddress = terminal?.session.binding.routedAddress
        let targetHostID = terminal?.hostController.id ?? store.activeController?.id

        // 1. Navigation subpages
        items.append(MobileCommandPaletteItem(
            id: "nav.goToPane",
            title: "Go to Pane…",
            keywords: ["session", "terminal", "agent", "switch", "jump", "tab", "workspace"],
            shortcutHint: "⌘K",
            kind: .subpage {
                makeGoToPanePage(store: store, currentBindingAddress: currentAddress, dismiss: dismiss)
            }
        ))

        if !store.hosts.isEmpty {
            items.append(MobileCommandPaletteItem(
                id: "nav.switchHost",
                title: "Switch Host…",
                subtitle: store.activeController?.host.name,
                keywords: ["machine", "server", "mac", "linux", "tailscale"],
                kind: .subpage {
                    makeSwitchHostPage(store: store, dismiss: dismiss)
                }
            ))
        }

        if store.terminalSettings.catalog != nil {
            items.append(MobileCommandPaletteItem(
                id: "settings.switchTheme",
                title: "Switch Theme…",
                subtitle: store.terminalSettings.themeName,
                keywords: ["color", "appearance", "palette", "dark", "light"],
                kind: .subpage {
                    makeSwitchThemePage(store: store, dismiss: dismiss)
                }
            ))
        }

        // 2. Current Terminal actions
        if let terminal {
            let isObserve = terminal.session.observeMode
            items.append(MobileCommandPaletteItem(
                id: "terminal.toggleObserve",
                title: isObserve ? "Switch to Interactive (Fit Screen)" : "Switch to Observe (Read-Only)",
                subtitle: isObserve ? "Currently read-only" : "Currently interactive",
                keywords: ["mode", "observe", "fit", "readonly", "edit", "input"],
                kind: .action {
                    terminal.onToggleObserve()
                    dismiss(true)
                }
            ))

            items.append(MobileCommandPaletteItem(
                id: "terminal.reconnect",
                title: "Reconnect Terminal",
                keywords: ["refresh", "reload", "reattach", "stream"],
                kind: .action {
                    terminal.onReconnect()
                    dismiss(true)
                }
            ))

            items.append(MobileCommandPaletteItem(
                id: "terminal.copy",
                title: "Copy Visible Text",
                keywords: ["clipboard", "screen", "export"],
                kind: .action {
                    terminal.onCopyVisibleText()
                    dismiss(true)
                }
            ))

            if !isObserve {
                items.append(MobileCommandPaletteItem(
                    id: "terminal.paste",
                    title: "Paste from Clipboard",
                    keywords: ["clipboard", "insert"],
                    kind: .action {
                        terminal.onPaste()
                        dismiss(true)
                    }
                ))

                items.append(MobileCommandPaletteItem(
                    id: "terminal.interrupt",
                    title: "Send Interrupt",
                    keywords: ["ctrl+c", "sigint", "stop", "cancel"],
                    shortcutHint: "⌃C",
                    kind: .action {
                        terminal.onSendInterrupt()
                        dismiss(true)
                    }
                ))

                items.append(MobileCommandPaletteItem(
                    id: "terminal.clear",
                    title: "Clear Screen",
                    keywords: ["ctrl+l", "reset", "cls"],
                    shortcutHint: "⌃L",
                    kind: .action {
                        terminal.onClearScreen()
                        dismiss(true)
                    }
                ))
            }

            items.append(MobileCommandPaletteItem(
                id: "terminal.zoomIn",
                title: "Zoom In",
                keywords: ["font", "larger", "bigger", "text"],
                kind: .action {
                    terminal.onZoomIn()
                    dismiss(true)
                }
            ))

            items.append(MobileCommandPaletteItem(
                id: "terminal.zoomOut",
                title: "Zoom Out",
                keywords: ["font", "smaller", "text"],
                kind: .action {
                    terminal.onZoomOut()
                    dismiss(true)
                }
            ))

            if terminal.hasZoomOverride {
                items.append(MobileCommandPaletteItem(
                    id: "terminal.resetZoom",
                    title: "Reset Zoom",
                    keywords: ["font", "default", "size"],
                    kind: .action {
                        terminal.onResetZoom()
                        dismiss(true)
                    }
                ))
            }
        }

        // 3. Global & Creation actions
        if let targetHostID {
            items.append(MobileCommandPaletteItem(
                id: "global.newTerminal",
                title: "New Terminal…",
                keywords: ["create", "shell", "herdr", "open"],
                kind: .action {
                    dismiss(false)
                    store.selectedTab = .workspaces
                    store.pendingGlobalAction = .newTerminal(hostID: targetHostID)
                }
            ))

            if store.controllers[targetHostID]?.allowsStandaloneThreads == true {
                items.append(MobileCommandPaletteItem(
                    id: "global.newAgent",
                    title: "New Agent Thread…",
                    keywords: ["create", "codex", "claude", "ai", "chat"],
                    kind: .action {
                        dismiss(false)
                        store.selectedTab = .workspaces
                        store.pendingGlobalAction = .newAgent(hostID: targetHostID)
                    }
                ))
            }
        }

        items.append(MobileCommandPaletteItem(
            id: "global.addHost",
            title: "Add Remote Host…",
            keywords: ["pair", "qr", "lan", "tailscale", "relay", "server"],
            kind: .action {
                dismiss(false)
                store.selectedTab = .workspaces
                store.pendingGlobalAction = .addHost
            }
        ))

        items.append(MobileCommandPaletteItem(
            id: "global.openInbox",
            title: "View Inbox & Activity",
            keywords: ["notifications", "agents", "attention", "status"],
            kind: .action {
                dismiss(false)
                store.selectedTab = .inbox
            }
        ))

        items.append(MobileCommandPaletteItem(
            id: "global.openHostsSettings",
            title: "Open Hosts & Settings",
            keywords: ["preferences", "font", "engine", "config"],
            kind: .action {
                dismiss(false)
                store.selectedTab = .hosts
            }
        ))

        if let terminal, terminal.canKill {
            items.append(MobileCommandPaletteItem(
                id: "terminal.kill",
                title: "Kill Terminal…",
                keywords: ["terminate", "close", "destroy", "process"],
                isDestructive: true,
                kind: .action {
                    dismiss(false)
                    terminal.onRequestKill()
                }
            ))
        }

        return MobileCommandPalettePage(
            id: "root",
            title: "Command Palette",
            placeholder: "Search commands, panes…",
            items: items
        )
    }

    static func makeGoToPanePage(
        store: SanttyMobileAppStore,
        currentBindingAddress: String?,
        dismiss: @escaping @MainActor (_ restoreFocus: Bool) -> Void
    ) -> MobileCommandPalettePage {
        var items: [MobileCommandPaletteItem] = []
        var seenAddresses: Set<String> = []
        var seenThreads: Set<UUID> = []
        let multiHost = store.hosts.count > 1

        for host in store.hosts {
            guard let controller = store.controllers[host.id] else { continue }

            // Workspace panes first (terminals & agents)
            for workspace in controller.workspaceSnapshot.workspaces {
                for tab in workspace.tabs {
                    for pane in tab.panes {
                        let breadcrumb = multiHost
                            ? "\(host.name) · \(workspace.name) · \(tab.title)"
                            : "\(workspace.name) · \(tab.title)"

                        if pane.kind == .herdrTerminal, let binding = pane.herdr {
                            seenAddresses.insert("\(host.id.uuidString):\(binding.routedAddress)")
                            let isCurrent = binding.routedAddress == currentBindingAddress
                            items.append(MobileCommandPaletteItem(
                                id: "pane.term.\(host.id.uuidString).\(pane.id.uuidString)",
                                title: pane.displayTitle,
                                subtitle: breadcrumb,
                                keywords: [binding.address, workspace.name, tab.title, host.name, "terminal"],
                                isSelected: isCurrent,
                                kind: .action {
                                    dismiss(false)
                                    store.selectedTab = .workspaces
                                    store.pendingNavigationTarget = .terminal(
                                        hostID: host.id,
                                        binding: binding,
                                        title: pane.displayTitle
                                    )
                                }
                            ))
                        } else if pane.kind == .agentSession, let agent = pane.agentSession, let threadID = agent.threadID {
                            seenThreads.insert(threadID)
                            items.append(MobileCommandPaletteItem(
                                id: "pane.agent.\(host.id.uuidString).\(threadID.uuidString)",
                                title: pane.displayTitle,
                                subtitle: breadcrumb,
                                keywords: [agent.providerID, workspace.name, tab.title, host.name, "agent"],
                                kind: .action {
                                    dismiss(false)
                                    store.selectedTab = .workspaces
                                    store.pendingNavigationTarget = .agentThread(
                                        hostID: host.id,
                                        threadID: threadID,
                                        providerID: agent.providerID,
                                        workingDirectory: pane.cwd
                                    )
                                }
                            ))
                        }
                    }
                }
            }

            // Standalone live herdr-core terminals
            for term in controller.terminals where term.isLive {
                let key = "\(host.id.uuidString):\(term.routedAddress)"
                guard !seenAddresses.contains(key) else { continue }
                seenAddresses.insert(key)
                let binding = MobileWorkspaceHerdrBinding(
                    coreID: term.coreID,
                    address: term.address,
                    remote: term.remote
                )
                let title = term.title.isEmpty ? term.address : term.title
                items.append(MobileCommandPaletteItem(
                    id: "live.term.\(key)",
                    title: title,
                    subtitle: "\(host.name) · \(term.address)",
                    keywords: [term.address, term.cwd, host.name, "terminal"],
                    isSelected: term.routedAddress == currentBindingAddress,
                    kind: .action {
                        dismiss(false)
                        store.selectedTab = .workspaces
                        store.pendingNavigationTarget = .terminal(
                            hostID: host.id,
                            binding: binding,
                            title: title
                        )
                    }
                ))
            }

            // Standalone runtime agent sessions
            for session in controller.runtimeSessions where !seenThreads.contains(session.threadID) {
                seenThreads.insert(session.threadID)
                let title = session.title.isEmpty ? session.providerDisplayName : session.title
                items.append(MobileCommandPaletteItem(
                    id: "live.agent.\(host.id.uuidString).\(session.threadID.uuidString)",
                    title: title,
                    subtitle: "\(host.name) · \(session.providerDisplayName)",
                    keywords: [session.providerDisplayName, session.workingDirectory, host.name, "agent"],
                    kind: .action {
                        dismiss(false)
                        store.selectedTab = .workspaces
                        store.pendingNavigationTarget = .agentThread(
                            hostID: host.id,
                            threadID: session.threadID,
                            providerID: session.providerID.rawValue,
                            workingDirectory: session.workingDirectory
                        )
                    }
                ))
            }
        }

        return MobileCommandPalettePage(
            id: "goToPane",
            title: "Go to Pane",
            placeholder: "Filter terminals & agents…",
            items: items
        )
    }

    static func makeSwitchHostPage(
        store: SanttyMobileAppStore,
        dismiss: @escaping @MainActor (_ restoreFocus: Bool) -> Void
    ) -> MobileCommandPalettePage {
        let items = store.hosts.map { host -> MobileCommandPaletteItem in
            let ctrl = store.controllers[host.id]
            let statusText = ctrl?.state.label ?? "Offline"
            let isSelected = store.selectedHostID == host.id
                || (store.selectedHostID == nil && store.hosts.first?.id == host.id)
            return MobileCommandPaletteItem(
                id: "host.\(host.id.uuidString)",
                title: host.name,
                subtitle: statusText,
                keywords: [host.name, statusText, host.hostID ?? ""].filter { !$0.isEmpty },
                isSelected: isSelected,
                kind: .action {
                    store.selectedHostID = host.id
                    if let ctrl, !ctrl.state.isConnected {
                        ctrl.connect()
                    }
                    dismiss(true)
                }
            )
        }
        return MobileCommandPalettePage(
            id: "switchHost",
            title: "Switch Host",
            placeholder: "Filter hosts…",
            items: items
        )
    }

    static func makeSwitchThemePage(
        store: SanttyMobileAppStore,
        dismiss: @escaping @MainActor (_ restoreFocus: Bool) -> Void
    ) -> MobileCommandPalettePage {
        let names = store.terminalSettings.catalog?.names ?? []
        let current = store.terminalSettings.themeName
        let items = names.map { name in
            MobileCommandPaletteItem(
                id: "theme.\(name)",
                title: name,
                keywords: ["theme", "color"],
                isSelected: name == current,
                kind: .action {
                    store.terminalSettings.themeName = name
                    dismiss(true)
                }
            )
        }
        return MobileCommandPalettePage(
            id: "switchTheme",
            title: "Switch Theme",
            placeholder: "Filter terminal themes…",
            items: items
        )
    }
}
