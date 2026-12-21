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
    @State private var session: MobileTerminalSessionController
    @State private var fontSizeOverride: CGFloat?
    @State private var isAtBottom = true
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

    var body: some View {
        VStack(spacing: 0) {
            Divider()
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
                    }
                )
                .ignoresSafeArea(.container, edges: .horizontal)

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

            terminalBottomBar
        }
        .background(Color(.systemBackground))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(resolvedTitle)
                        .font(.headline)
                        .lineLimit(1)
                    if !breadcrumb.isEmpty {
                        Text(breadcrumb)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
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
                        if let text = containerRef.view?.copyVisibleText(), !text.isEmpty {
                            UIPasteboard.general.string = text
                            copiedBanner = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                copiedBanner = false
                            }
                        }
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
        .onDisappear {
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

    private var terminalBottomBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                Text("\(session.viewportCols) × \(session.viewportRows)")
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Menu {
                Button {
                    session.setObserveMode(true)
                } label: {
                    HStack {
                        Text("Observe (Keep Desktop Size)")
                        if session.observeMode { Image(systemName: "checkmark") }
                    }
                }
                Button {
                    session.setObserveMode(false)
                } label: {
                    HStack {
                        Text("Fit to Screen")
                        if !session.observeMode { Image(systemName: "checkmark") }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(session.observeMode ? "Observe" : "Fit")
                        .font(.subheadline.weight(.medium))
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .padding(.horizontal, 4)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(.primary)

            Button {
                containerRef.view?.focusKeyboard()
            } label: {
                Image(systemName: "keyboard")
                    .font(.subheadline)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .tint(.primary)
            .accessibilityLabel("Show Keyboard")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(.systemBackground))
    }

    private var statusDotColor: Color {
        switch session.state {
        case .live: .green
        case .connecting: .orange
        case .disconnected: .red
        case .idle, .finished: .secondary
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

    func makeUIView(context: Context) -> iOSTerminalContainerView {
        let view = iOSTerminalContainerView(session: session, settings: settings, engine: engine)
        view.onFontScaleChange = onFontScaleChange
        view.onScrolledStateChange = onScrolledStateChange
        box.view = view
        return view
    }

    func updateUIView(_ uiView: iOSTerminalContainerView, context: Context) {
        uiView.onFontScaleChange = onFontScaleChange
        uiView.onScrolledStateChange = onScrolledStateChange
        uiView.applyAppearance(settings: settings, engine: engine)
        box.view = uiView
    }
}
