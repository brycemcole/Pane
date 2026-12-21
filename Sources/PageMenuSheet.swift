import SwiftUI
import WebKit

struct PageMenuSheet: View {
    @AppStorage("autoTranslate") private var autoTranslate = true
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let tab: BrowserTab
    let onAskPage: () -> Void
    let onOpenSheet: (BrowserSheet) -> Void
    let onFindOnPage: () -> Void
    let onPrint: () -> Void

    @State private var confirmClearData = false
    private var url: URL? { tab.url }
    private var host: String? { url?.host()?.lowercased() }
    private var displayHost: String {
        guard let raw = url?.host() else { return "" }
        return raw.hasPrefix("www.") ? String(raw.dropFirst(4)) : raw
    }
    private var isSecure: Bool { url?.scheme?.lowercased() == "https" }
    private var isLocalFile: Bool { url?.scheme?.lowercased() == "file" }
    private var canActOnPage: Bool { url != nil && tab.loadError == nil }
    private var globalNetShieldEnabled: Bool { store.settings.blockTrackers || store.settings.blockThirdPartyCookies }

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            List {
                Section {
                    shortcuts
                        .listRowSeparator(.hidden)
                    if url != nil { zoomRow }
                    if tab.isReaderMode {
                        readerAppearanceControls
                    }
                }

                Section {
                    if tab.canAsk {
                        Button {
                            onAskPage()
                        } label: {
                            Label("Ask Page", systemImage: "bubble.left")
                        }
                        .disabled(!canActOnPage)
                    }

                    Button {
                        onOpenSheet(.summary)
                    } label: {
                        Label("Summarize", systemImage: "text.append")
                    }
                    .disabled(!canActOnPage)

                    Button {
                        onOpenSheet(.media)
                    } label: {
                        Label("View Page Media", systemImage: "photo.on.rectangle.angled")
                    }
                    .disabled(!canActOnPage)

                }

                Section {
                    if tab.inspectionHost != nil {
                        let blockedCount = tab.inspectionHost.map {
                            store.elementRules.selectors(for: $0, isPrivate: tab.isPrivate).count
                        } ?? 0
                        Button {
                            dismiss()
                            tab.startInspecting()
                        } label: {
                            HStack {
                                Label("Hide Distracting Items", systemImage: "scope")
                                Spacer()
                                if blockedCount > 0 {
                                    Text("\(blockedCount) hidden")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(!canActOnPage)
                    }

                    if let url, !BrowserStore.isChromeWebStore(url) {
                        let desktop = store.wantsDesktop(url)
                        Button {
                            store.toggleDesktop(for: tab)
                            dismiss()
                        } label: {
                            Label(
                                desktop ? "Use Mobile Site" : "Use Desktop Site",
                                systemImage: desktop ? "iphone" : "desktopcomputer"
                            )
                        }
                    }

                    if autoTranslate && (tab.hasTranslation || tab.showOriginal) {
                        Button {
                            tab.showOriginal.toggle()
                            dismiss()
                        } label: {
                            Label(
                                tab.showOriginal ? "Translate Page" : "Show Original",
                                systemImage: "translate"
                            )
                        }
                    }

                    Toggle(isOn: $autoTranslate) {
                        Label("Auto Translate", systemImage: "translate")
                    }
                        .tint(.green)

                    Button {
                        tab.toggleMute()
                    } label: {
                        Label(
                            tab.isMuted ? "Unmute Tab" : "Mute Tab",
                            systemImage: tab.isMuted ? "speaker.wave.2" : "speaker.slash"
                        )
                    }
                }

                Section {
                    Button {
                        onPrint()
                    } label: {
                        Label("Print", systemImage: "printer")
                    }
                    .disabled(!canActOnPage)

                    Button {
                        dismiss()
                        tab.exportPDF(saveToDownloads: true)
                    } label: {
                        Label("Save Page as PDF", systemImage: "arrow.down.doc")
                    }
                    .disabled(!canActOnPage)
                }

                if let host {
                    Section {
                        Toggle(isOn: Binding(
                            get: { globalNetShieldEnabled && !store.isNetShieldDisabled(for: host) },
                            set: { enabled in
                                store.setNetShieldDisabled(!enabled, forHost: host, reload: tab)
                            }
                        )) {
                            Label("Net Shield Protection", systemImage: "shield")
                        }
                        .tint(.green)
                        .disabled(!globalNetShieldEnabled)

                        if !globalNetShieldEnabled {
                            Text("Turn on Block Trackers or Block Third-Party Cookies in Settings to use Net Shield.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Button {
                            onOpenSheet(.perSiteSettings)
                        } label: {
                            Label("Website Settings", systemImage: "gear")
                        }

                        if let inspectionHost = tab.inspectionHost,
                           !store.elementRules.selectors(for: inspectionHost, isPrivate: tab.isPrivate).isEmpty {
                            Button {
                                onOpenSheet(.blockedElements)
                            } label: {
                                Label("Blocked Elements", systemImage: "eye.slash")
                            }
                        }

                        Button(role: .destructive) {
                            confirmClearData = true
                        } label: {
                            Label("Clear Cookies & Data", systemImage: "trash")
                        }
                        .tint(.red)
                    }
                }
            }
            .listStyle(.plain)
            .tint(.primary)
            .listSectionSpacing(8)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let url {
                    ToolbarItem(placement: .topBarLeading) {
                        ShareLink(item: url)
                            .labelStyle(.iconOnly)
                            .accessibilityLabel("Share Page")
                    }
                    ToolbarItem(placement: .principal) {
                        HStack(spacing: 6) {
                            Favicon(url: url, size: 22, cachedOnly: tab.isPrivate)
                            if isLocalFile {
                                Image(systemName: "doc.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Local File")
                            } else {
                                Image(systemName: isSecure ? "lock.fill" : "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(isSecure ? Color.secondary : .orange)
                                    .accessibilityLabel(isSecure ? "Secure Connection" : "Not Secure")
                            }
                            Text(displayHost.isEmpty ? tab.displayTitle : displayHost)
                                .font(.headline)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .overlay(alignment: .top) {
            if let toast = store.toast {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.top, 12)
                    .allowsHitTesting(false)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .default : .spring(duration: 0.28, bounce: 0.05), value: store.toast)
        .onChange(of: store.toast) { _, newValue in
            if let newValue { UIAccessibility.post(notification: .announcement, argument: newValue) }
        }
        .confirmationDialog("Clear cookies and data for \(displayHost.isEmpty ? (host ?? "this site") : displayHost)?", isPresented: $confirmClearData, titleVisibility: .visible) {
            Button("Clear Cookies & Data", role: .destructive) {
                if let host {
                    let dataStore = tab.isPrivate ? tab.webView.configuration.websiteDataStore : ProfileStorage.websiteDataStore
                    Task {
                        await store.clearWebsiteData(forHost: host, in: dataStore)
                        tab.webView.reload()
                    }
                }
                dismiss()
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }


    private func shortcut(_ title: String, _ icon: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon).font(.title3)
            Text(title).font(.footnote.weight(.medium))
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, minHeight: 68)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
        .contentShape(Rectangle())
    }

    private var shortcuts: some View {
        let count = typeSize.isAccessibilitySize ? 2 : 4
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: count), spacing: 16) {
            Button {
                let wasReader = tab.isReaderMode
                tab.toggleReaderMode()
                if wasReader { dismiss() }
            } label: {
                shortcut("Reader", tab.isReaderMode ? "doc.plaintext.fill" : "doc.plaintext")
                    .foregroundStyle(tab.isReaderMode ? Color.accentColor : .primary)
            }
            .accessibilityLabel(tab.isReaderMode ? "Hide Reader" : "Show Reader")
            .disabled(!canActOnPage)
            .opacity(canActOnPage ? 1 : 0.4)

            Button {
                onFindOnPage()
            } label: {
                shortcut("Find", "magnifyingglass")
            }
            .accessibilityLabel("Find on Page")
            .disabled(!canActOnPage)
            .opacity(canActOnPage ? 1 : 0.4)

            if let url {
                Menu {
                    saveActions(url)
                } label: {
                    shortcut("Save", "bookmark")
                }
                .menuStyle(.button)

                Button {
                    UIPasteboard.general.url = url.strippedOfTrackingParameters
                    store.showToast("Copied Clean Link")
                    dismiss()
                } label: {
                    shortcut("Copy", "link")
                }
                .accessibilityLabel("Copy Clean Link")
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func saveActions(_ url: URL) -> some View {
        let bookmarked = store.bookmarks.isBookmarked(url)
        Button {
            store.bookmarks.toggleBookmark(title: tab.title, url: url)
            store.showToast(bookmarked ? "Removed Bookmark" : "Bookmarked")
            dismiss()
        } label: {
            Label(
                bookmarked ? "Remove Bookmark" : "Add Bookmark",
                systemImage: bookmarked ? "bookmark.slash" : "bookmark"
            )
        }

        let favorite = store.bookmarks.isFavorite(url)
        Button {
            store.bookmarks.toggleFavorite(title: tab.title, url: url)
            store.showToast(favorite ? "Removed from Favorites" : "Added to Favorites")
            dismiss()
        } label: {
            Label(
                favorite ? "Remove from Favorites" : "Add to Favorites",
                systemImage: favorite ? "star.slash" : "star"
            )
        }

        let inReadingList = store.readingList.contains(url)
        Button {
            if inReadingList {
                store.readingList.remove(url: url)
                store.showToast("Removed from Reading List")
            } else {
                store.addToReadingList(tab)
            }
            dismiss()
        } label: {
            Label(
                inReadingList ? "Remove from Reading List" : "Add to Reading List",
                systemImage: "eyeglasses"
            )
        }

        if favorite {
            FeedMenu(title: tab.title, url: url)
        }

        if !tab.isPrivate {
            Button {
                store.togglePin(tab)
                dismiss()
            } label: {
                Label(tab.isPinned ? "Unpin Tab" : "Pin Tab", systemImage: tab.isPinned ? "pin.slash" : "pin")
            }
        }
    }

    private var zoomRow: some View {
        let zoom = store.pageZoom(for: url)
        let percent = Int((zoom * 100).rounded())
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout())
        return layout {
            Text("Page Zoom")
            if !typeSize.isAccessibilitySize { Spacer() }
            HStack(spacing: 6) {
                Button {
                    store.stepZoom(for: tab, direction: -1)
                } label: {
                    Image(systemName: "minus")
                        .frame(width: 48, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Zoom Out")
                .disabled(zoom <= 0.51)
                .opacity(zoom <= 0.51 ? 0.35 : 1)

                Button {
                    store.stepZoom(for: tab, direction: 0)
                } label: {
                    Text("\(percent)%")
                        .font(.subheadline.monospacedDigit().weight(.medium))
                        .frame(minWidth: 54, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reset zoom to 100 percent")
                .accessibilityValue("\(percent) percent")

                Button {
                    store.stepZoom(for: tab, direction: 1)
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 48, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Zoom In")
                .disabled(zoom >= 2.99)
                .opacity(zoom >= 2.99 ? 0.35 : 1)
            }
            .background(Color.primary.opacity(0.06), in: Capsule())
        }
    }

    private var readerAppearanceControls: some View {
        let minScale = ReaderPreferences.scales.first ?? 0.85
        let maxScale = ReaderPreferences.scales.last ?? 1.65
        let fontLayout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout())
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 4) {
                ForEach(ReaderTheme.allCases) { theme in
                    let selected = store.reader.theme == theme
                    Button {
                        store.reader.theme = theme
                        store.updateReaderAppearance()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(theme.swatchColor)
                                .frame(width: 34, height: 34)
                                .overlay {
                                    Circle()
                                        .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.2), lineWidth: selected ? 2.5 : 1)
                                }
                            Text(theme == .auto ? "A" : "Aa")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(theme.swatchTextColor)
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(theme.label) Reader Theme")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                Spacer(minLength: 0)
            }

            fontLayout {
                Picker("Font", selection: Binding(
                    get: { store.reader.font },
                    set: {
                        store.reader.font = $0
                        store.updateReaderAppearance()
                    }
                )) {
                    ForEach(ReaderFont.allCases) { font in
                        Text(font.label).tag(font)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)

                if !typeSize.isAccessibilitySize { Spacer() }

                HStack(spacing: 6) {
                    Button {
                        store.reader.stepScale(-1)
                        store.updateReaderAppearance()
                    } label: {
                        Text("A")
                            .font(.caption.weight(.semibold))
                            .frame(width: 48, height: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Smaller Reader Text")
                    .disabled(store.reader.scale <= minScale + 0.01)

                    Button {
                        store.reader.stepScale(1)
                        store.updateReaderAppearance()
                    } label: {
                        Text("A")
                            .font(.body.weight(.semibold))
                            .frame(width: 48, height: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Larger Reader Text")
                    .disabled(store.reader.scale >= maxScale - 0.01)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
