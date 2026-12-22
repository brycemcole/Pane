import SwiftUI

enum LibraryRoute: Hashable {
    case favorites, bookmarks, readingList, history, downloads, downloadFile(URL)
}

extension EnvironmentValues {
    @Entry var dismissLibrary: DismissAction? = nil
}

struct LibraryView: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var path = NavigationPath()

    init(initial: LibraryRoute? = nil) {
        var path = NavigationPath()
        if let initial { path.append(initial) }
        _path = State(initialValue: path)
    }

    private func open(_ url: URL) {
        store.open(url.absoluteString)
        dismiss()
    }

    private func openFolder(_ folder: BookmarkFolder) {
        Task { if await store.bookmarks.unlock(folder) { path.append(folder) } }
    }

    private func showMoved(_ destination: BookmarkMoveDestination) {
        guard let folder = destination.folder else { return }
        path = NavigationPath()
        path.append(destination.isFavorite ? LibraryRoute.favorites : LibraryRoute.bookmarks)
        path.append(folder)
    }

    var body: some View {
        NavigationStack(path: $path) {
            root
                .navigationDestination(for: LibraryRoute.self) { destination($0) }
                .navigationDestination(for: BookmarkFolder.self) { folder in
                    FolderContentsView(folder: folder, onMove: showMoved, onOpen: open)
                }
                .navigationDestination(for: DownloadFolder.self) { folder in
                    DownloadsContent(folder: folder, openFolder: { path.append($0) })
                }
        }
        .environment(\.dismissLibrary, dismiss)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .overlay(alignment: .top) {
            if let toast = store.toast {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.top, 8)
                    .allowsHitTesting(false)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .default : .spring(duration: 0.28, bounce: 0.05), value: store.toast)
        .onChange(of: store.toast) { _, newValue in
            if let newValue { UIAccessibility.post(notification: .announcement, argument: newValue) }
        }
        .onDisappear {
            store.downloads.lockAll()
            store.bookmarks.lockAll()
        }
    }

    @ViewBuilder
    private func destination(_ route: LibraryRoute) -> some View {
        switch route {
        case .favorites:
            BookmarkCollectionView(favorite: true, onOpenFolder: openFolder, onMoved: showMoved)
        case .bookmarks:
            BookmarkCollectionView(favorite: false, onOpenFolder: openFolder, onMoved: showMoved)
        case .readingList:
            ReadingListContentView(onOpen: open)
                .navigationTitle("Reading List")
                .navigationBarTitleDisplayMode(.inline)
        case .history:
            HistoryListContentView(onOpen: open)
                .navigationTitle("History")
                .navigationBarTitleDisplayMode(.inline)
        case .downloads:
            DownloadsContent(folder: nil, openFolder: { path.append($0) })
        case .downloadFile(let file):
            DownloadsContent(folder: nil, openFolder: { path.append($0) }, initialFile: file)
        }
    }

    private var root: some View {
        let favorites = store.bookmarks.favorites
        let recentFiles = Array(store.downloads.files.prefix(12))
        let recentPages = store.privateMode ? [] : store.history.recent(limit: 4)
        return List {
            Section {
                row(.favorites, "Favorites", "star", detail: count(favorites.count))
                row(.bookmarks, "Bookmarks", "bookmark", detail: count(store.bookmarks.bookmarks.count))
                row(.readingList, "Reading List", "eyeglasses", detail: store.readingList.unreadCount > 0 ? "\(store.readingList.unreadCount) unread" : nil)
                row(.history, "History", "clock", detail: nil)
                row(.downloads, "Downloads", "arrow.down.circle", detail: downloadsDetail)
            }

            if !favorites.isEmpty {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 14) {
                            ForEach(favorites.prefix(12)) { bookmark in
                                Button { open(bookmark.url) } label: {
                                    VStack(spacing: 6) {
                                        Favicon(url: bookmark.url, size: 48, cachedOnly: store.privateMode)
                                            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 14))
                                        Text(bookmark.displayName)
                                            .font(.caption)
                                            .lineLimit(1)
                                            .foregroundStyle(.primary)
                                            .frame(width: 64)
                                    }
                                }
                                .buttonStyle(TilePressStyle())
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                } header: {
                    header("Favorites", see: .favorites)
                }
            }

            if !recentFiles.isEmpty {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(recentFiles, id: \.self) { file in
                                Button { path.append(LibraryRoute.downloadFile(file)) } label: {
                                    Color.clear
                                        .frame(width: 76, height: 76)
                                        .overlay { LocalThumb(url: file, size: 160) }
                                        .overlay(alignment: .bottomLeading) {
                                            if MediaKind(file) == .video {
                                                Image(systemName: "play.fill")
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(.white)
                                                    .padding(5)
                                                    .shadow(color: .black.opacity(0.4), radius: 2)
                                            }
                                        }
                                        .clipShape(.rect(cornerRadius: 10))
                                }
                                .buttonStyle(TilePressStyle())
                                .accessibilityLabel(file.lastPathComponent)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                } header: {
                    header("Recent Downloads", see: .downloads)
                }
            }

            if !recentPages.isEmpty {
                Section {
                    ForEach(recentPages) { entry in
                        Button { open(entry.url) } label: {
                            HStack(spacing: 12) {
                                Favicon(url: entry.url, size: 30, cachedOnly: store.privateMode)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title.isEmpty ? (entry.url.host() ?? entry.url.absoluteString) : entry.title).lineLimit(1)
                                    let hostLabel = entry.url.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 } ?? entry.url.absoluteString
                                    Text(hostLabel)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Text(entry.date, format: .relative(presentation: .named))
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                            .contentShape(.rect)
                        }
                        .tint(.primary)
                    }
                } header: {
                    header("Recently Visited", see: .history)
                }
            }
        }
        .navigationTitle("Library")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        .onAppear { store.downloads.refresh() }
    }

    private var downloadsDetail: String? {
        let running = store.downloads.runningCount
        if running > 0 { return "\(running) downloading" }
        return count(store.downloads.files.count)
    }

    private func count(_ value: Int) -> String? { value > 0 ? "\(value)" : nil }

    private func row(_ route: LibraryRoute, _ title: String, _ icon: String, detail: String?) -> some View {
        NavigationLink(value: route) {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                if let detail {
                    Text(detail).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
    }

    private func header(_ title: String, see route: LibraryRoute) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button("See All") { path.append(route) }
                .font(.subheadline)
                .textCase(nil)
        }
    }
}
