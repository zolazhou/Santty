import SwiftUI

/// Floating rounded-card Command Palette overlay styled for iOS mobile terminal workflows:
/// top search field + circular close button, highlighted first match, subpage drill-down,
/// and Return-to-execute keyboard ergonomics.
struct MobileCommandPaletteView: View {
    let initialPages: [MobileCommandPalettePage]
    let onDismiss: () -> Void

    @State private var pageStack: [MobileCommandPalettePage]
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    init(
        rootPage: MobileCommandPalettePage,
        initialSubpage: MobileCommandPalettePage? = nil,
        onDismiss: @escaping () -> Void
    ) {
        let pages = initialSubpage.map { [rootPage, $0] } ?? [rootPage]
        self.initialPages = pages
        self.onDismiss = onDismiss
        self._pageStack = State(initialValue: pages)
    }

    private var currentPage: MobileCommandPalettePage {
        pageStack.last ?? MobileCommandPalettePage(
            id: "empty",
            title: "Command Palette",
            placeholder: "Search commands…",
            items: []
        )
    }

    private var filteredItems: [MobileCommandPaletteItem] {
        MobileCommandPaletteFilter.filter(currentPage.items, query: query)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.36)
                .ignoresSafeArea()
                .onTapGesture {
                    onDismiss()
                }

            paletteCard
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
        .onAppear {
            DispatchQueue.main.async {
                searchFocused = true
            }
        }
    }

    private var paletteCard: some View {
        VStack(spacing: 0) {
            searchHeader
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 10)

            if pageStack.count > 1 {
                HStack(spacing: 6) {
                    Text(currentPage.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 6)
            }

            if filteredItems.isEmpty {
                VStack(spacing: 6) {
                    Text("No matching commands")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(filteredItems.enumerated()), id: \.element.id) { index, item in
                            paletteRow(item: item, isHighlighted: index == 0)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                }
                .scrollDismissesKeyboard(.never)
                .frame(maxHeight: 420)
            }
        }
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.38), radius: 24, x: 0, y: 12)
    }

    @ViewBuilder
    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 28, style: .continuous)
            .fill(.ultraThinMaterial)
    }

    private var searchHeader: some View {
        HStack(spacing: 10) {
            if pageStack.count > 1 {
                Button {
                    popPage()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField(currentPage.placeholder, text: $query)
                    .font(.body)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .submitLabel(.go)
                    .focused($searchFocused)
                    .onSubmit {
                        if let first = filteredItems.first {
                            activate(first)
                        }
                    }

                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Color.primary.opacity(0.08), in: Capsule())

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 40)
                    .background(Color.primary.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Command Palette")
        }
    }

    private func paletteRow(item: MobileCommandPaletteItem, isHighlighted: Bool) -> some View {
        Button {
            activate(item)
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.body)
                        .foregroundStyle(item.isDestructive ? .red : .primary)
                        .lineLimit(1)

                    if let subtitle = item.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if let hint = item.shortcutHint {
                    Text(hint)
                        .font(.subheadline.monospaced())
                        .foregroundStyle(.secondary)
                }

                if item.isSelected {
                    Image(systemName: "checkmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tint)
                }

                if item.opensSubpage {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isHighlighted ? Color.accentColor.opacity(0.20) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func activate(_ item: MobileCommandPaletteItem) {
        switch item.kind {
        case let .action(handler):
            handler()
        case let .subpage(builder):
            let nextPage = builder()
            withAnimation(.easeInOut(duration: 0.16)) {
                pageStack.append(nextPage)
                query = ""
            }
            searchFocused = true
        }
    }

    private func popPage() {
        guard pageStack.count > 1 else { return }
        withAnimation(.easeInOut(duration: 0.16)) {
            pageStack.removeLast()
            query = ""
        }
        searchFocused = true
    }
}
