import QuickLook
import SwiftUI

struct StartPage: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    let open: (URL) -> Void
    @State private var shownFolder: BookmarkFolder?
    @State private var customizing = false

    private func openFolder(_ folder: BookmarkFolder) {
        Task { if await store.bookmarks.unlock(folder) { shownFolder = folder } }
    }

    private var favoriteSites: Set<String> {
        Set(store.bookmarks.favorites.compactMap { HistoryStore.siteKey($0.url) })
    }

    private var frequentlyVisited: [HistoryEntry] {
        guard !store.privateMode, store.settings.showFrequentlyVisited else { return [] }
        return store.history.frequentlyVisited(limit: 8, excludingSites: favoriteSites)
    }

    private var unreadReadingList: [ReadingListItem] {
        guard !store.privateMode, store.settings.showReadingListOnStart else { return [] }
        return Array(store.readingList.items.filter { !$0.isRead }.prefix(3))
    }

    private func sectionHeader(_ title: String, action: String? = nil, perform: @escaping () -> Void = {}) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.title3.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if let action {
                Button(action, action: perform)
                    .font(.subheadline.weight(.medium))
            }
        }
    }

    @ViewBuilder
    private func favoriteGrid<Content: View>(columns: Int, compact: Bool, @ViewBuilder content: () -> Content) -> some View {
        if compact {
            let column = GridItem(.flexible(), spacing: 12, alignment: .top)
            LazyVGrid(columns: Array(repeating: column, count: columns), spacing: 12, content: content)
        } else {
            TileFlow(spacing: 12, maxColumns: columns) { content() }
        }
    }

    private var flowColumns: Int { typeSize.isAccessibilitySize ? 2 : 4 }

    private func moveFavorite(_ items: [String], onto target: Bookmark) {
        let favorites = store.bookmarks.favorites.filter { store.privateMode || ($0.feed == nil) == (target.feed == nil) }
        guard let value = items.first, let id = UUID(uuidString: value),
              let from = favorites.firstIndex(where: { $0.id == id }),
              let to = favorites.firstIndex(where: { $0.id == target.id }),
              from != to else { return }
        store.bookmarks.reorderFavorites(favorites, from: IndexSet(integer: from), to: from < to ? to + 1 : to)
    }

    @ViewBuilder
    private var favoritesSection: some View {
        let favoriteFolders = store.bookmarks.folders(favorite: true)
        let favorites = store.bookmarks.favorites.filter { store.privateMode || $0.feed == nil }
        VStack(alignment: .leading, spacing: 14) {
            sectionHeader("Favorites", action: favorites.isEmpty && favoriteFolders.isEmpty ? nil : "See All") {
                store.requestedSheet = .favorites
            }
            if favorites.isEmpty && favoriteFolders.isEmpty {
                Text("Tap Favorite in the More menu on any page to add a favorite here.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                favoriteGrid(columns: flowColumns, compact: favorites.count + favoriteFolders.count > 24 && favorites.allSatisfy { $0.tile == .compact }) {
                    ForEach(favoriteFolders) { folder in
                        Button { openFolder(folder) } label: {
                            VStack(spacing: 7) {
                                FolderTile(folder: folder, size: 56)
                                Text(folder.name).font(.caption).lineLimit(1).foregroundStyle(.primary)
                            }
                            .frame(maxWidth: .infinity, alignment: .top)
                        }
                        .buttonStyle(TilePressStyle())
                        .tileSpan(1)
                        .accessibilityLabel(folder.isLocked ? "\(folder.name), locked folder" : "\(folder.name), folder")
                        .contentShape(Rectangle())
                        .draggable(folder.id.uuidString)
                        .dropDestination(for: String.self) { items, _ in
                            if let value = items.first, let id = UUID(uuidString: value),
                               let from = favoriteFolders.firstIndex(where: { $0.id == id }),
                               let to = favoriteFolders.firstIndex(where: { $0.id == folder.id }) {
                                guard from != to else { return }
                                store.bookmarks.reorderFavoriteFolders(from: IndexSet(integer: from), to: from < to ? to + 1 : to)
                            } else {
                                _ = store.bookmarks.drop(items, into: folder)
                            }
                        }
                    }
                    ForEach(favorites) { bookmark in
                        FavoriteTile(bookmark: bookmark, open: open)
                            .buttonStyle(TilePressStyle())
                            .contentShape(Rectangle())
                            .contextMenu {
                                FeedMenu(title: bookmark.title, url: bookmark.url)
                                Picker("Size", selection: Binding(get: { bookmark.tile }, set: { store.bookmarks.setTile(bookmark, $0) })) {
                                    ForEach(TileSize.allCases, id: \.self) { Label($0.label, systemImage: $0.systemImage).tag($0) }
                                }
                                Button { store.bookmarks.setFavorite(bookmark, false) } label: { Label("Remove from Favorites", systemImage: "star.slash") }
                                Button(role: .destructive) { store.bookmarks.remove(bookmark) } label: { Label("Delete", systemImage: "trash") }
                            }
                            .draggable(bookmark.id.uuidString) {
                                SiteTile(url: bookmark.url, name: bookmark.displayName, cachedOnly: store.privateMode)
                                    .frame(width: 88)
                            }
                            .dropDestination(for: String.self) { items, _ in
                                moveFavorite(items, onto: bookmark)
                            }
                            .tileSpan(bookmark.tile.span)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var frequentSection: some View {
        let frequent = frequentlyVisited
        if !frequent.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                sectionHeader("Frequently Visited")
                TileFlow(spacing: 12, maxColumns: flowColumns) {
                    ForEach(frequent) { entry in
                        Button { open(entry.url) } label: {
                            let host = entry.url.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
                            SiteTile(url: entry.url, name: entry.url.port == nil ? host ?? entry.title : entry.title, cachedOnly: store.privateMode)
                        }
                        .buttonStyle(TilePressStyle())
                        .tileSpan(1)
                        .contextMenu {
                            Button {
                                store.bookmarks.toggleFavorite(title: entry.title, url: entry.url)
                                store.showToast("Added to Favorites")
                            } label: { Label("Add to Favorites", systemImage: "star") }
                            Button { store.newTab(url: entry.url) } label: { Label("Open in New Tab", systemImage: "plus.square.on.square") }
                            Button(role: .destructive) {
                                store.history.removeAll(forSiteOf: entry.url)
                            } label: { Label("Remove", systemImage: "trash") }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var readingSection: some View {
        let reading = unreadReadingList
        if !reading.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                sectionHeader("Reading List", action: "See All") { store.requestedSheet = .readingList }
                VStack(spacing: 0) {
                    ForEach(Array(reading.enumerated()), id: \.element.id) { index, item in
                        Button {
                            store.readingList.markRead(item)
                            open(item.url)
                        } label: {
                            HStack(spacing: 12) {
                                Favicon(url: item.url, size: 32)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                        .foregroundStyle(.primary)
                                    let hostLabel = item.url.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 } ?? item.url.absoluteString
                                    Text(hostLabel)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 10)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        if index < reading.count - 1 {
                            Divider().padding(.leading, 44)
                        }
                    }
                }
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                ForEach(store.settings.startPageOrder, id: \.self) { section in
                    switch section {
                    case .favorites: favoritesSection
                    case .frequentlyVisited: frequentSection
                    case .readingList: readingSection
                    case .feeds:
                        if !store.privateMode {
                            ForEach(store.bookmarks.favorites) { bookmark in
                                if let mode = bookmark.feed {
                                    FavoriteFeed(bookmark: bookmark, mode: mode, open: open)
                                        .dropDestination(for: String.self) { items, _ in
                                            moveFavorite(items, onto: bookmark)
                                        }
                                }
                            }
                        }
                    }
                }

                if !store.privateMode {
                    Button { customizing = true } label: {
                        Label("Customize Start Page", systemImage: "slider.horizontal.3")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 24)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.bottom, 36)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color(.systemBackground))
        .sheet(isPresented: $customizing) {
            StartPageCustomizeSheet()
                .environment(store)
        }
        .sheet(item: $shownFolder) { folder in
            NavigationStack {
                FolderContentsView(folder: folder, onMove: { destination in
                    shownFolder = destination.folder
                }, onOpen: { url in shownFolder = nil; open(url) })
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { shownFolder = nil }
                        }
                    }
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
        }
    }
}

private struct StartPageCustomizeSheet: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var settings = store.settings
        NavigationStack {
            Form {
                Section("Start Page Sections") {
                    ForEach(settings.startPageOrder, id: \.self) { section in
                        switch section {
                        case .favorites: Text("Favorites")
                        case .frequentlyVisited:
                            Toggle("Frequently Visited", isOn: $settings.showFrequentlyVisited)
                        case .readingList:
                            Toggle("Reading List", isOn: $settings.showReadingListOnStart)
                        case .feeds: Text("Favorite Feeds")
                        }
                    }
                    .onMove { source, destination in
                        settings.startPageOrder.move(fromOffsets: source, toOffset: destination)
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Customize Start Page")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .presentationDetents([.medium, .large])
    }
}

struct FolderTile: View {
    let folder: BookmarkFolder
    let size: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
            .fill(.fill.tertiary)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: folder.isLocked ? "lock.fill" : "folder.fill")
                    .font(.system(size: size * 0.4))
                    .foregroundStyle(.tint)
            }
    }
}

struct BookmarkListRow: View {
    @Environment(BrowserStore.self) private var store
    let bookmark: Bookmark

    var body: some View {
        HStack(spacing: 12) {
            Favicon(url: bookmark.url, size: 32, cachedOnly: store.privateMode)
            VStack(alignment: .leading, spacing: 2) {
                Text(bookmark.title).lineLimit(1)
                Text(bookmark.url.host() ?? bookmark.url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(.rect)
    }
}

struct FolderContentsView: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let folder: BookmarkFolder
    var onMove: ((BookmarkMoveDestination) -> Void)? = nil
    let onOpen: (URL) -> Void
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<UUID> = []
    @State private var moveRequest: BookmarkMoveRequest?
    @State private var movedDestination: BookmarkMoveDestination?
    @State private var confirmDelete = false

    var body: some View {
        let unlocked = store.bookmarks.isUnlocked(folder)
        let items = unlocked ? store.bookmarks.contents(of: folder) : []
        List(selection: $selection) {
            if unlocked {
                ForEach(items) { bookmark in
                    Group {
                        if editMode.isEditing {
                            BookmarkListRow(bookmark: bookmark)
                        } else {
                            Button { onOpen(bookmark.url) } label: { BookmarkListRow(bookmark: bookmark) }
                                .tint(.primary)
                        }
                    }
                    .tag(bookmark.id)
                    .swipeActions {
                        Button(role: .destructive) { store.bookmarks.remove(bookmark) } label: { Label("Delete", systemImage: "trash") }
                    }
                    .contextMenu {
                        Button { moveRequest = BookmarkMoveRequest(ids: [bookmark.id]) } label: { Label("Move to Folder", systemImage: "folder") }
                        Button { store.bookmarks.move(bookmark, to: nil) } label: { Label("Remove from Folder", systemImage: "folder.badge.minus") }
                        ShareLink(item: bookmark.url)
                        Button { UIPasteboard.general.url = bookmark.url } label: { Label("Copy Link", systemImage: "doc.on.doc") }
                    }
                }
            }
        }
        .environment(\.editMode, $editMode)
        .overlay {
            if !unlocked {
                ContentUnavailableView("Folder Locked", systemImage: "lock.fill", description: Text("Unlock to view \(folder.name)."))
            } else if items.isEmpty {
                ContentUnavailableView("Empty Folder", systemImage: "folder", description: Text("Move bookmarks here from the list."))
            }
        }
        .navigationTitle(editMode.isEditing && !selection.isEmpty ? "\(selection.count) Selected" : folder.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(editMode.isEditing)
        .onChange(of: unlocked) { _, isUnlocked in
            if !isUnlocked {
                editMode = .inactive
                selection = []
                dismiss()
            }
        }
        .onChange(of: editMode.isEditing) { _, editing in if !editing { selection = [] } }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(editMode.isEditing ? "Done" : "Edit") { editMode = editMode.isEditing ? .inactive : .active }
                    .disabled(!unlocked || (items.isEmpty && !editMode.isEditing))
            }
            if unlocked && editMode.isEditing {
                ToolbarItem(placement: .topBarLeading) {
                    let all = Set(items.map(\.id))
                    Button(!all.isEmpty && selection == all ? "Deselect All" : "Select All") {
                        selection = (!all.isEmpty && selection == all) ? [] : all
                    }
                    .disabled(all.isEmpty)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button { moveRequest = BookmarkMoveRequest(ids: Array(selection)) } label: { Label("Move", systemImage: "folder") }
                        .disabled(selection.isEmpty)
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
                        .disabled(selection.isEmpty)
                }
            }
        }
        .sheet(item: $moveRequest, onDismiss: {
            if let destination = movedDestination {
                selection = []
                editMode = .inactive
                movedDestination = nil
                onMove?(destination)
            }
        }) { request in
            BookmarkMoveView(ids: request.ids) { movedDestination = $0 }
        }
        .confirmationDialog("Delete \(selection.count) bookmark\(selection.count == 1 ? "" : "s")?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                store.bookmarks.remove(ids: selection)
                selection = []
                editMode = .inactive
            }
        }
    }
}

struct BookmarkMoveRequest: Identifiable {
    let id = UUID()
    let ids: [UUID]
}

enum BookmarkMoveDestination: Hashable {
    case favorites, bookmarks, outsideFolders, folder(BookmarkFolder)

    var folder: BookmarkFolder? {
        if case let .folder(folder) = self { return folder }
        return nil
    }

    var isFavorite: Bool {
        switch self {
        case .favorites: true
        case .bookmarks, .outsideFolders: false
        case let .folder(folder): folder.isFavorite
        }
    }

    var favorite: Bool? { self == .outsideFolders ? nil : isFavorite }

    var name: String {
        if self == .outsideFolders { return "Move Out of Folder" }
        return folder?.name ?? (isFavorite ? "Favorites" : "Bookmarks")
    }
}

struct BookmarkMoveView: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let ids: [UUID]
    let onMoved: (BookmarkMoveDestination) -> Void
    @State private var destination: BookmarkMoveDestination?
    @State private var creating = false
    @State private var newName = ""
    @State private var newFavorite = false
    @State private var newLocked = false
    @State private var unlocking = false

    private var items: [Bookmark] { store.bookmarks.items.filter { ids.contains($0.id) } }

    private func changesLocation(_ target: BookmarkMoveDestination) -> Bool {
        if target == .outsideFolders { return items.contains { $0.folderID != nil } }
        return items.contains { $0.folderID != target.folder?.id || $0.isFavorite != target.isFavorite }
    }

    private var canMove: Bool {
        destination.map(changesLocation) == true && !unlocking
    }

    var body: some View {
        NavigationStack {
            List {
                if items.contains(where: { $0.folderID != nil }) {
                    Section { destinationRow(.outsideFolders) }
                }
                destinationSection("Favorites", favorite: true)
                destinationSection("Bookmarks", favorite: false)
            }
            .navigationTitle("Move to Folder")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    Text(destination.map { $0 == .outsideFolders ? "Move \(items.count) bookmark\(items.count == 1 ? "" : "s") out of the folder" : "Move \(items.count) bookmark\(items.count == 1 ? "" : "s") to \($0.name)" } ?? "Choose a destination for \(items.count) bookmark\(items.count == 1 ? "" : "s")")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button { confirmMove() } label: { Text("Move").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .frame(maxWidth: .infinity)
                        .disabled(!canMove)
                        .accessibilityIdentifier("confirmBookmarkMove")
                }
                .padding()
                .frame(maxWidth: .infinity)
                .background(.bar)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        newName = ""
                        newFavorite = destination?.isFavorite ?? items.allSatisfy(\.isFavorite)
                        newLocked = false
                        creating = true
                    } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                    .disabled(unlocking)
                }
            }
            .sheet(isPresented: $creating) {
                NavigationStack {
                    Form {
                        TextField("Name", text: $newName)
                        Picker("Type", selection: $newFavorite) {
                            Text("Bookmarks").tag(false)
                            Text("Favorites").tag(true)
                        }
                        .pickerStyle(.segmented)
                        Toggle(isOn: $newLocked) { Label("Lock with Face ID or Passcode", systemImage: "lock") }
                    }
                    .navigationTitle("New Folder")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { creating = false } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Create") {
                                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                                destination = .folder(store.bookmarks.addFolder(name: name.isEmpty ? "New Folder" : name, favorite: newFavorite, locked: newLocked))
                                creating = false
                            }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
    }

    private func destinationSection(_ title: String, favorite: Bool) -> some View {
        Section(title) {
            destinationRow(favorite ? .favorites : .bookmarks)
            ForEach(store.bookmarks.folders(favorite: favorite)) { folder in
                destinationRow(.folder(folder))
            }
        }
    }

    private func destinationRow(_ target: BookmarkMoveDestination) -> some View {
        Button { choose(target) } label: {
            HStack(spacing: 12) {
                Image(systemName: target == .outsideFolders ? "folder.badge.minus" : target.folder.map { $0.isLocked ? "lock.fill" : "folder.fill" } ?? (target.isFavorite ? "star.fill" : "bookmark.fill"))
                    .foregroundStyle(.tint)
                    .frame(width: 24)
                Text(target.name)
                Spacer()
                if !changesLocation(target) {
                    Text("Current Location").font(.caption).foregroundStyle(.secondary)
                } else if destination == target {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .contentShape(.rect)
        }
        .tint(.primary)
        .accessibilityLabel(target.name)
        .disabled(!changesLocation(target) || unlocking)
        .accessibilityValue(destination == target ? "Selected" : (!changesLocation(target) ? "Current Location" : ""))
    }

    private func choose(_ target: BookmarkMoveDestination) {
        if let folder = target.folder, !store.bookmarks.isUnlocked(folder) {
            unlocking = true
            Task {
                if await store.bookmarks.unlock(folder) { destination = target }
                unlocking = false
            }
        } else {
            destination = target
        }
    }

    private func confirmMove() {
        guard let destination, canMove else { return }
        if let folder = destination.folder, !store.bookmarks.isUnlocked(folder) {
            choose(destination)
            return
        }
        store.bookmarks.move(ids: ids, to: destination.folder, favorite: destination.favorite)
        store.showToast(destination == .outsideFolders ? "Moved out of folder" : "Moved \(items.count) bookmark\(items.count == 1 ? "" : "s") to \(destination.name)")
        onMoved(destination)
        dismiss()
    }
}


private nonisolated struct TileSpanKey: LayoutValueKey { static let defaultValue = 1 }

extension View {
    func tileSpan(_ span: Int) -> some View { layoutValue(key: TileSpanKey.self, value: span) }
}

struct TileFlow: Layout {
    var spacing: CGFloat = 12
    var maxColumns: Int = 4

    private func effectiveColumns(for width: CGFloat) -> Int {
        let fit = Int((width + spacing) / (76 + spacing))
        return max(2, min(maxColumns, fit))
    }

    private func rows(_ subviews: Subviews, columns: Int) -> [[Int]] {
        var result: [[Int]] = [[]]
        var used = 0
        for (i, sub) in subviews.enumerated() {
            let span = min(sub[TileSpanKey.self], columns)
            if used + span > columns { result.append([]); used = 0 }
            result[result.count - 1].append(i)
            used += span
        }
        return result.filter { !$0.isEmpty }
    }

    private func minHeight(of span: Int) -> CGFloat { span == 1 ? 92 : 96 }

    private func itemWidth(for span: Int, unit: CGFloat) -> CGFloat {
        unit * CGFloat(span) + spacing * CGFloat(span - 1)
    }

    private func rowHeight(_ row: [Int], unit: CGFloat, columns: Int, subviews: Subviews) -> CGFloat {
        row.map { i in
            let span = min(subviews[i][TileSpanKey.self], columns)
            let w = itemWidth(for: span, unit: unit)
            let measured = subviews[i].sizeThatFits(ProposedViewSize(width: w, height: nil)).height
            return max(minHeight(of: span), ceil(measured))
        }.max() ?? 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 360
        let columns = effectiveColumns(for: width)
        let unit = (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        let heights = rows(subviews, columns: columns).map { rowHeight($0, unit: unit, columns: columns, subviews: subviews) }
        return CGSize(width: width, height: heights.reduce(0, +) + spacing * CGFloat(max(heights.count - 1, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let columns = effectiveColumns(for: bounds.width)
        let unit = (bounds.width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        var y = bounds.minY
        for row in rows(subviews, columns: columns) {
            var x = bounds.minX
            let h = rowHeight(row, unit: unit, columns: columns, subviews: subviews)
            for i in row {
                let span = min(subviews[i][TileSpanKey.self], columns)
                let w = itemWidth(for: span, unit: unit)
                subviews[i].place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: w, height: h))
                x += w + spacing
            }
            y += h + spacing
        }
    }
}

struct TilePressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(.spring(duration: 0.25, bounce: 0.2), value: configuration.isPressed)
    }
}

extension Bookmark {
    var displayName: String {
        let host = url.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 } ?? title
        let name = title.components(separatedBy: " | ").first ?? title
        return name.isEmpty || name.count > 32 ? host : name
    }
}

struct SiteTile: View {
    let url: URL
    let name: String
    var cachedOnly = false

    var body: some View {
        VStack(spacing: 7) {
            Favicon(url: url, size: 56, cachedOnly: cachedOnly)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16))
            Text(name).font(.caption).lineLimit(2).multilineTextAlignment(.center).foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

struct FavoriteTile: View {
    @Environment(BrowserStore.self) private var store
    let bookmark: Bookmark
    let open: (URL) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    private var site: SiteInfoStore { .shared }

    var body: some View {
        Group {
            switch bookmark.tile {
            case .compact:
                Button { open(bookmark.url) } label: {
                    SiteTile(url: bookmark.url, name: bookmark.displayName, cachedOnly: store.privateMode)
                }
            case .medium:
                Button { open(bookmark.url) } label: {
                    VStack(spacing: 8) {
                        Favicon(url: bookmark.url, size: 42, cachedOnly: store.privateMode)
                        Text(bookmark.displayName).font(.subheadline.weight(.semibold)).lineLimit(2)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24))
                }
            case .wide:
                VStack(alignment: .leading, spacing: 10) {
                    Button { open(bookmark.url) } label: {
                        HStack(spacing: 10) {
                            Favicon(url: bookmark.url, size: 32, cachedOnly: store.privateMode)
                            Text(bookmark.displayName).font(.headline).lineLimit(2)
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.up.right").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        }
                    }
                    if let info = site.info(for: bookmark.url) {
                        if info.headlines.isEmpty, let summary = info.description {
                            Button { open(bookmark.url) } label: {
                                Text(summary).font(.subheadline).lineLimit(2).foregroundStyle(.secondary)
                            }
                        } else {
                            ForEach(Array(info.headlines.prefix(2).enumerated()), id: \.offset) { index, headline in
                                Button { open(info.headlineURLs?.dropFirst(index).first ?? bookmark.url) } label: {
                                    Text(headline).font(.subheadline).lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                            }
                        }
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 26))
                .task(id: bookmark.url) {
                    if !store.privateMode { await site.refresh(bookmark.url) }
                }
            }
        }
        .accessibilityHint("Open \(bookmark.url.host() ?? bookmark.title)")
    }
}
