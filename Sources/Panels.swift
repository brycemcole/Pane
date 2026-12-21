import SwiftUI

struct BookmarkCollectionView: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismissLibrary) private var dismissLibrary
    let favorite: Bool
    let onOpenFolder: (BookmarkFolder) -> Void
    let onMoved: (BookmarkMoveDestination) -> Void
    @State private var creating = false
    @State private var newName = ""
    @State private var newLocked = false
    @State private var renaming: BookmarkFolder?
    @State private var renameText = ""
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<UUID> = []
    @State private var moveRequest: BookmarkMoveRequest?
    @State private var movedDestination: BookmarkMoveDestination?
    @State private var confirmDelete = false
    @State private var deletingFolder: BookmarkFolder?

    private var title: String { favorite ? "Favorites" : "Bookmarks" }
    private var items: [Bookmark] { favorite ? store.bookmarks.favorites : store.bookmarks.bookmarks }
    private var folders: [BookmarkFolder] { store.bookmarks.folders(favorite: favorite) }

    private func open(_ url: URL, newTab: Bool = false) {
        if newTab { store.newTab(url: url) } else { store.open(url.absoluteString) }
        dismissLibrary?()
    }

    var body: some View {
        List(selection: $selection) {
            if !folders.isEmpty {
                Section("Folders") {
                    ForEach(folders) { folder in
                        HStack(spacing: 12) {
                            Image(systemName: folder.isLocked ? "lock.fill" : "folder.fill")
                                .foregroundStyle(.tint)
                                .frame(width: 32)
                            Text(folder.name)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { if !editMode.isEditing { onOpenFolder(folder) } }
                        .selectionDisabled()
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel(folder.isLocked ? "\(folder.name), Locked" : folder.name)
                        .dropDestination(for: String.self, isEnabled: store.bookmarks.isUnlocked(folder)) { items, _ in
                            _ = store.bookmarks.drop(items, into: folder)
                        }
                        .contextMenu {
                            Button {
                                Task {
                                    if await store.bookmarks.unlock(folder) {
                                        renameText = folder.name
                                        renaming = folder
                                    }
                                }
                            } label: { Label("Rename", systemImage: "pencil") }
                            Button { Task { await store.bookmarks.setLocked(folder, !folder.isLocked) } } label: {
                                Label(folder.isLocked ? "Remove Lock" : "Lock with Face ID or Passcode", systemImage: folder.isLocked ? "lock.open" : "lock")
                            }
                            Button(role: .destructive) { deletingFolder = folder } label: { Label("Delete Folder", systemImage: "trash") }
                        }
                    }
                }
            }
            if !items.isEmpty {
                Section(folders.isEmpty ? "" : title) {
                    ForEach(items) { bookmark in
                        Group {
                            if editMode.isEditing {
                                BookmarkListRow(bookmark: bookmark)
                            } else {
                                Button { open(bookmark.url) } label: { BookmarkListRow(bookmark: bookmark) }
                                    .tint(.primary)
                                    .draggable(bookmark.id.uuidString)
                            }
                        }
                        .tag(bookmark.id)
                        .swipeActions {
                            Button(role: .destructive) { store.bookmarks.remove(bookmark) } label: { Label("Delete", systemImage: "trash") }
                        }
                        .contextMenu {
                            Button { open(bookmark.url, newTab: true) } label: { Label("Open in New Tab", systemImage: "plus.square.on.square") }
                            Button { store.bookmarks.setFavorite(bookmark, !favorite) } label: {
                                Label(favorite ? "Move to Bookmarks" : "Move to Favorites", systemImage: favorite ? "bookmark" : "star")
                            }
                            Button { moveRequest = BookmarkMoveRequest(ids: [bookmark.id]) } label: { Label("Move to Folder", systemImage: "folder") }
                            ShareLink(item: bookmark.url)
                            Button { UIPasteboard.general.url = bookmark.url } label: { Label("Copy Link", systemImage: "doc.on.doc") }
                            Button(role: .destructive) { store.bookmarks.remove(bookmark) } label: { Label("Delete", systemImage: "trash") }
                        }
                    }
                    .onMove { store.bookmarks.move(favorite: favorite, fromOffsets: $0, toOffset: $1) }
                }
            }
        }
        .environment(\.editMode, $editMode)
        .overlay {
            if items.isEmpty && folders.isEmpty {
                ContentUnavailableView(
                    favorite ? "No Favorites" : "No Bookmarks",
                    systemImage: favorite ? "star" : "bookmark",
                    description: Text(favorite
                        ? "Tap Favorite at the top of the More menu on any page. Favorites show up on new tabs."
                        : "Tap Bookmark at the top of the More menu on any page.")
                )
            }
        }
        .navigationTitle(editMode.isEditing && !selection.isEmpty ? "\(selection.count) Selected" : title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(editMode.isEditing)
        .onChange(of: editMode.isEditing) { _, editing in if !editing { selection = [] } }
        .toolbar {
            if editMode.isEditing {
                ToolbarItem(placement: .topBarLeading) {
                    let all = Set(items.map(\.id))
                    Button(selection == all ? "Deselect All" : "Select All") { selection = selection == all ? [] : all }
                        .disabled(all.isEmpty)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(editMode.isEditing ? "Done" : "Edit") { withAnimation { editMode = editMode.isEditing ? .inactive : .active } }
                    .disabled(items.isEmpty && !editMode.isEditing)
            }
            if editMode.isEditing {
                ToolbarItem(placement: .bottomBar) {
                    Button { moveRequest = BookmarkMoveRequest(ids: Array(selection)) } label: { Label("Move", systemImage: "folder") }
                        .disabled(selection.isEmpty)
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
                        .disabled(selection.isEmpty)
                }
            } else {
                ToolbarItem(placement: .bottomBar) {
                    Button { newName = ""; newLocked = false; creating = true } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                }
            }
        }
        .confirmationDialog("Delete \(selection.count) bookmark\(selection.count == 1 ? "" : "s")?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                store.bookmarks.remove(ids: selection)
                selection = []
                editMode = .inactive
            }
        }
        .confirmationDialog("Delete “\(deletingFolder?.name ?? "Folder")” and all bookmarks inside?", isPresented: Binding(get: { deletingFolder != nil }, set: { if !$0 { deletingFolder = nil } }), titleVisibility: .visible) {
            Button("Delete Folder", role: .destructive) {
                if let folder = deletingFolder {
                    deletingFolder = nil
                    Task { await store.bookmarks.deleteFolder(folder) }
                }
            }
        }
        .sheet(item: $moveRequest, onDismiss: {
            if let destination = movedDestination {
                selection = []
                editMode = .inactive
                movedDestination = nil
                onMoved(destination)
            }
        }) { request in
            BookmarkMoveView(ids: request.ids) { movedDestination = $0 }
        }
        .sheet(isPresented: $creating) {
            NavigationStack {
                Form {
                    TextField("Name", text: $newName)
                    Toggle(isOn: $newLocked) { Label("Lock with Face ID or Passcode", systemImage: "lock") }
                }
                .navigationTitle("New Folder")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { creating = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Create") {
                            let name = newName.trimmingCharacters(in: .whitespaces)
                            store.bookmarks.addFolder(name: name.isEmpty ? "New Folder" : name, favorite: favorite, locked: newLocked)
                            creating = false
                        }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .alert("Rename Folder", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Save") {
                if let renaming, !renameText.trimmingCharacters(in: .whitespaces).isEmpty { store.bookmarks.renameFolder(renaming, to: renameText) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }
}

struct ActiveDownloadRow: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismissLibrary) private var dismissLibrary
    let item: DownloadItem

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(item.filename).lineLimit(1)
                if item.state == .running && !item.compressionQueued && !item.downloadQueued {
                    if !item.isStream && item.totalBytes == 0 && item.receivedBytes == 0 {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        ProgressView(value: item.progress)
                    }
                }
                Text(status).font(.caption).foregroundStyle(isFailure ? .red : .secondary).lineLimit(2)
            }
            Spacer(minLength: 4)
            Button(action: toggle) {
                Image(systemName: (item.compressing || (item.isStream && item.state == .running)) ? "xmark.circle.fill" : item.state == .running ? "pause.circle.fill" : (item.state == .paused ? "play.circle.fill" : "arrow.clockwise.circle.fill"))
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .accessibilityLabel(toggleAccessibilityLabel)
        }
        .swipeActions {
            Button(role: .destructive) { store.downloads.remove(item) } label: { Label("Remove", systemImage: "trash") }
        }
        .contextMenu {
            if let page = item.sourcePage {
                Button {
                    store.newTab(url: page)
                    dismissLibrary?()
                } label: { Label("Go to Original Page", systemImage: "safari") }
            }
            Button(role: .destructive) { store.downloads.remove(item) } label: {
                Label(item.compressing ? "Skip Compression" : "Cancel Download", systemImage: "xmark")
            }
        }
    }

    private var toggleAccessibilityLabel: String {
        if item.compressing { return "Skip Compression" }
        if item.isStream && item.state == .running { return "Stop Stream" }
        switch item.state {
        case .running: return "Pause Download"
        case .paused: return "Resume Download"
        case .failed: return "Retry Download"
        case .finished: return "Done"
        }
    }

    private var isFailure: Bool {
        if case .failed = item.state { return true }
        return false
    }

    private var status: String {
        if item.compressing {
            if item.compressionQueued { return "Waiting to compress…" }
            return "Compressing · \(item.progress.formatted(.percent.precision(.fractionLength(0))))"
        }
        if item.downloadQueued { return "Queued" }
        let received = Self.byteFormatter.string(fromByteCount: item.receivedBytes)
        let sizes = item.totalBytes > 0 ? "\(received) of \(Self.byteFormatter.string(fromByteCount: item.totalBytes))" : received
        switch item.state {
        case .running where item.isStream: return "Stream · \(item.progress.formatted(.percent.precision(.fractionLength(0))))"
        case .running where item.receivedBytes == 0: return item.totalBytes > 0 ? "Starting · \(Self.byteFormatter.string(fromByteCount: item.totalBytes))" : "Starting…"
        case .running: return item.segments > 1 ? "\(sizes) · \(item.segments) connections" : sizes
        case .paused: return "Paused · \(sizes)"
        case .failed(let reason): return reason == "Interrupted" ? "Interrupted · tap to resume" : reason
        case .finished: return "Done"
        }
    }

    private func toggle() {
        if item.compressing { store.downloads.remove(item); return }
        if item.state == .running { store.downloads.pause(item) } else { store.downloads.resume(item) }
    }
}

struct PageMedia: Decodable {
    struct Video: Decodable, Hashable {
        let src: String
        var poster: String?
        var width: Double?
        var height: Double?
        var duration: Double?
    }

    struct Image: Decodable, Hashable {
        let src: String
        let width: Double
        let height: Double
    }

    let videos: [Video]
    let images: [Image]
}

