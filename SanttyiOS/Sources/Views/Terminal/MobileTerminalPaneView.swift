import SanttyAgentClient
import SwiftUI
import UIKit

/// Screen 03: Terminal Pane detail with native navigation bar (`title` + `workspace · tab` breadcrumb),
/// full-bleed Ghostty VT + SwiftTerm surface, and compact bottom status/mode/keyboard bar.
struct MobileTerminalPaneView: View {
    let hostController: HostConnectionController
    let binding: MobileWorkspaceHerdrBinding
    let title: String
    let breadcrumb: String

    @Environment(SanttyMobileAppStore.self) private var store
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var session: MobileTerminalSessionController
    @State private var fontSizeOverride: CGFloat?
    @State private var isAtBottom = true
    @State private var showCommandPalette = false
    @State private var openPaletteInGoToPane = false
    @State private var restoreTerminalFocusAfterPalette = false
    @State private var showKillConfirm = false
    @State private var copiedBanner = false
    @State private var containerRef = ContainerBox()

    final class ContainerBox {
        weak var view: iOSTerminalContainerView?
    }

    init(
        hostController: HostConnectionController,
        binding: MobileWorkspaceHerdrBinding,
        title: String,
        breadcrumb: String = "",
        observeByDefault: Bool
    ) {
        self.hostController = hostController
        self.binding = binding
        self.title = title
        self.breadcrumb = breadcrumb
        self._session = State(
            initialValue: MobileTerminalSessionController(
                hostController: hostController,
                binding: binding,
                observeMode: observeByDefault
            )
        )
    }

    #if DEBUG
    init(
        session: MobileTerminalSessionController,
        title: String,
        breadcrumb: String = ""
    ) {
        self.hostController = session.hostController
        self.binding = session.binding
        self.title = title
        self.breadcrumb = breadcrumb
        self._session = State(initialValue: session)
    }
    #endif

    private var resolvedTitle: String {
        if !title.isEmpty { return title }
        if let recTitle = session.record?.title, !recTitle.isEmpty { return recTitle }
        return binding.address
    }

    private var themeBackgroundColor: Color {
        Color(store.terminalSettings.currentTheme.background.uiColor)
    }

    private var isLightTheme: Bool {
        let bg = store.terminalSettings.currentTheme.background
        let luminance = (0.299 * Double(bg.red) + 0.587 * Double(bg.green) + 0.114 * Double(bg.blue)) / 255.0
        return luminance > 0.6
    }

    private var isRegularLayout: Bool {
        MobileLayoutMode.resolve(horizontalSizeClass: horizontalSizeClass) == .regular
    }

    var body: some View {
        ZStack {
            themeBackgroundColor
                .ignoresSafeArea()

            ZStack(alignment: .bottomTrailing) {
                iOSTerminalContainerRepresentable(
                    session: session,
                    settings: store.terminalSettings.makeSettings(fontSizeOverride: fontSizeOverride),
                    engine: store.terminalSettings.renderingEngine,
                    box: containerRef,
                    onFontScaleChange: { next in
                        fontSizeOverride = next
                    },
                    onScrolledStateChange: { atBottom in
                        isAtBottom = atBottom
                    },
                    onOpenCommandPalette: { goToPane in
                        openCommandPalette(goToPane: goToPane)
                    }
                )

                if !isAtBottom {
                    Button {
                        containerRef.view?.scrollToLiveBottom()
                    } label: {
                        Label("Bottom", systemImage: "arrow.down.to.line")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .padding(14)
                }

                if copiedBanner {
                    Text("Copied screen text")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }

                if case let .disconnected(reason) = session.state {
                    VStack(spacing: 10) {
                        Text(reason ?? "Terminal disconnected")
                            .font(.subheadline.weight(.medium))
                            .multilineTextAlignment(.center)
                        Button("Reconnect") {
                            session.reconnect()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(16)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            if showCommandPalette {
                commandPaletteOverlay
                    .zIndex(20)
            }
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(isLightTheme ? .light : .dark, for: .navigationBar)
        .mobilePaneNavigationHeader(
            title: resolvedTitle,
            subtitle: breadcrumb,
            isRegularLayout: isRegularLayout
        )
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    openCommandPalette(goToPane: false)
                } label: {
                    Image(systemName: "command")
                }
                .accessibilityLabel("Command Palette")

                Menu {
                    Button {
                        session.setObserveMode(false)
                    } label: {
                        HStack {
                            Text("Interactive (Fit Screen)")
                            if !session.observeMode { Image(systemName: "checkmark") }
                        }
                    }
                    Button {
                        session.setObserveMode(true)
                    } label: {
                        HStack {
                            Text("Observe (Read-Only)")
                            if session.observeMode { Image(systemName: "checkmark") }
                        }
                    }
                    Divider()
                    Button {
                        let cur = fontSizeOverride ?? CGFloat(store.terminalSettings.fontSize)
                        fontSizeOverride = min(28, cur + 1)
                    } label: {
                        Label("Zoom In", systemImage: "plus.magnifyingglass")
                    }
                    Button {
                        let cur = fontSizeOverride ?? CGFloat(store.terminalSettings.fontSize)
                        fontSizeOverride = max(8, cur - 1)
                    } label: {
                        Label("Zoom Out", systemImage: "minus.magnifyingglass")
                    }
                    if fontSizeOverride != nil {
                        Button("Reset Zoom") {
                            fontSizeOverride = nil
                        }
                    }
                    Divider()
                    Button {
                        copyVisibleScreenText()
                    } label: {
                        Label("Copy Visible Text", systemImage: "doc.on.doc")
                    }
                    Button {
                        session.reconnect()
                    } label: {
                        Label("Reconnect", systemImage: "arrow.clockwise")
                    }
                    if !binding.viewerOnly {
                        Divider()
                        Button(role: .destructive) {
                            showKillConfirm = true
                        } label: {
                            Label("Kill Terminal…", systemImage: "xmark.octagon")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("Terminal Options")
            }
        }
        .onAppear {
            session.attachIfNeeded()
        }
        .onChange(of: hostController.connectionGeneration) {
            session.attachIfNeeded()
        }
        .onChange(of: session.observeMode) { _, isObserve in
            if isObserve {
                containerRef.view?.dismissKeyboard()
            }
        }
        .onDisappear {
            showCommandPalette = false
            containerRef.view?.dismissKeyboard()
            session.detach()
        }
        .confirmationDialog(
            "Kill Terminal \(binding.address)?",
            isPresented: $showKillConfirm,
            titleVisibility: .visible
        ) {
            Button("Kill Process", role: .destructive) {
                Task { try? await session.killTerminal() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This ends the program running in herdr-core. Closing or going back only detaches without killing.")
        }
    }

    private var commandPaletteOverlay: some View {
        let context = MobileCommandPaletteBuilder.TerminalContext(
            hostController: hostController,
            session: session,
            canKill: !binding.viewerOnly,
            hasZoomOverride: fontSizeOverride != nil,
            onToggleObserve: {
                session.setObserveMode(!session.observeMode)
            },
            onReconnect: {
                session.reconnect()
            },
            onCopyVisibleText: {
                copyVisibleScreenText()
            },
            onPaste: {
                containerRef.view?.pasteFromClipboard()
            },
            onSendInterrupt: {
                containerRef.view?.sendCtrlLetter("c")
            },
            onClearScreen: {
                containerRef.view?.sendCtrlLetter("l")
            },
            onZoomIn: {
                let cur = fontSizeOverride ?? CGFloat(store.terminalSettings.fontSize)
                fontSizeOverride = min(28, cur + 1)
            },
            onZoomOut: {
                let cur = fontSizeOverride ?? CGFloat(store.terminalSettings.fontSize)
                fontSizeOverride = max(8, cur - 1)
            },
            onResetZoom: {
                fontSizeOverride = nil
            },
            onRequestKill: {
                showKillConfirm = true
            }
        )

        let rootPage = MobileCommandPaletteBuilder.makeRootPage(
            store: store,
            terminal: context,
            dismiss: { restoreFocus in
                dismissCommandPalette(restoreFocus: restoreFocus)
            }
        )
        let initialSubpage: MobileCommandPalettePage? = openPaletteInGoToPane
            ? MobileCommandPaletteBuilder.makeGoToPanePage(
                store: store,
                currentBindingAddress: session.binding.routedAddress,
                dismiss: { restoreFocus in
                    dismissCommandPalette(restoreFocus: restoreFocus)
                }
            )
            : nil

        return MobileCommandPaletteView(
            rootPage: rootPage,
            initialSubpage: initialSubpage,
            onDismiss: {
                dismissCommandPalette(restoreFocus: true)
            }
        )
    }

    private func openCommandPalette(goToPane: Bool) {
        restoreTerminalFocusAfterPalette = containerRef.view?.isKeyboardFocused ?? false
        openPaletteInGoToPane = goToPane
        withAnimation(.spring(duration: 0.24, bounce: 0.15)) {
            showCommandPalette = true
        }
    }

    private func dismissCommandPalette(restoreFocus: Bool) {
        let shouldRestore = restoreFocus && restoreTerminalFocusAfterPalette && !session.observeMode
        restoreTerminalFocusAfterPalette = false
        withAnimation(.easeOut(duration: 0.16)) {
            showCommandPalette = false
        }
        if shouldRestore {
            DispatchQueue.main.async {
                containerRef.view?.focusKeyboard()
            }
        }
    }

    private func copyVisibleScreenText() {
        if let text = containerRef.view?.copyVisibleText(), !text.isEmpty {
            UIPasteboard.general.string = text
            copiedBanner = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                copiedBanner = false
            }
        }
    }
}

private struct iOSTerminalContainerRepresentable: UIViewRepresentable {
    let session: MobileTerminalSessionController
    let settings: NativeTerminalSettings
    let engine: TerminalSettings.RenderingEngine
    let box: MobileTerminalPaneView.ContainerBox
    let onFontScaleChange: (CGFloat) -> Void
    let onScrolledStateChange: (Bool) -> Void
    let onOpenCommandPalette: (Bool) -> Void

    func makeUIView(context: Context) -> iOSTerminalContainerView {
        let view = iOSTerminalContainerView(session: session, settings: settings, engine: engine)
        view.onFontScaleChange = onFontScaleChange
        view.onScrolledStateChange = onScrolledStateChange
        view.onOpenCommandPalette = onOpenCommandPalette
        box.view = view
        return view
    }

    func updateUIView(_ uiView: iOSTerminalContainerView, context: Context) {
        uiView.onFontScaleChange = onFontScaleChange
        uiView.onScrolledStateChange = onScrolledStateChange
        uiView.onOpenCommandPalette = onOpenCommandPalette
        uiView.applyAppearance(settings: settings, engine: engine)
        box.view = uiView
    }

    static func dismantleUIView(_ uiView: iOSTerminalContainerView, coordinator: ()) {
        uiView.dismissKeyboard()
    }
}
