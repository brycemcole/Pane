import SwiftUI

struct DownloadsContent: View {
    let folder: DownloadFolder?
    let openFolder: (DownloadFolder) -> Void
    var initialFile: URL? = nil

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", photos = "Photos", videos = "Videos", files = "Files"
        var id: Self { self }
    }

    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismissView
    @Environment(\.dismissLibrary) private var dismissLibrary
    @Environment(\.openURL) private var openURL
    @AppStorage("downloadsGrid") private var grid = true
    @State private var filter: Filter = .all
    @State private var search = ""
    @State private var preview: URL?
    @State private var viewer: ViewerSession?
    @State private var selecting = false
    @State private var selected: Set<URL> = []
    @State private var confirmDelete = false
    @State private var deletingFile: URL?
    @State private var openedInitialFile = false
    @State private var creating = false
    @State private var newName = ""
    @State private var renaming: DownloadFolder?
    @State private var renameText = ""
    @State private var deletingFolder: DownloadFolder?
    @State private var movingFiles: [URL] = []
    @State private var showingMove = false

    private var activeItems: [DownloadItem] {
        folder == nil ? store.downloads.items.filter { $0.state != .finished } : []
    }

    private var scoped: [URL] { folder.map { store.downloads.files(in: $0) } ?? store.downloads.files }

    private var searching: Bool { !search.isEmpty }

    private var shownFolders: [DownloadFolder] { folder == nil && !searching ? store.downloads.folders : [] }

    private var visible: [URL] {
        (folder == nil && searching ? store.downloads.searchable : scoped).filter { file in
            matchesFilterAndSearch(file)
        }
    }

    private var visiblePrivate: [URL] {
        guard folder == nil, !searching, store.privateMode else { return [] }
        return store.downloads.privateFiles.filter { matchesFilterAndSearch($0) }
    }

    private func matchesFilterAndSearch(_ file: URL) -> Bool {
        let matches: Bool = switch filter {
        case .all: true
        case .photos: MediaKind(file) == .image
        case .videos: MediaKind(file) == .video
        case .files: MediaKind(file) == .other
        }
        return matches && (search.isEmpty || file.lastPathComponent.localizedCaseInsensitiveContains(search))
    }

    var body: some View {
        let files = visible
        let privateList = visiblePrivate
        let isLockedFolder = folder.map { !store.downloads.isUnlocked($0) } ?? false
        Group {
            if let folder, isLockedFolder {
                ContentUnavailableView("Folder Locked", systemImage: "lock.fill", description: Text("Unlock to view downloads in \(folder.name)."))
            } else if grid {
                gridContent(files, privateList: privateList)
            } else {
                listContent(files, privateList: privateList)
            }
        }
            .overlay {
                if !isLockedFolder {
                    if scoped.isEmpty && shownFolders.isEmpty && activeItems.isEmpty && privateList.isEmpty && !searching {
                        ContentUnavailableView(
                            filter == .all ? "No Downloads" : "No \(filter.rawValue)",
                            systemImage: filter == .photos ? "photo" : (filter == .videos ? "film" : "arrow.down.circle"),
                            description: Text(filter == .all ? "Files, videos, and images you save appear here." : "No \(filter.rawValue.lowercased()) saved yet.")
                        )
                    } else if files.isEmpty && activeItems.isEmpty && privateList.isEmpty && (searching || shownFolders.isEmpty) {
                        if searching {
                            ContentUnavailableView.search(text: search)
                        } else {
                            ContentUnavailableView(
                                filter == .all ? "No Downloads" : "No \(filter.rawValue)",
                                systemImage: filter == .photos ? "photo" : (filter == .videos ? "film" : "doc"),
                                description: Text("No matching downloads here.")
                            )
                        }
                    }
                }
            }
            .searchable(text: $search, prompt: "Search Downloads")
            .quickLookPreview($preview, in: files + privateList)
            .fullScreenCover(item: $viewer) { session in
                MediaViewer(session: session, onDelete: { store.downloads.delete($0.url) })
                    .environment(store)
            }
            .navigationTitle(selecting ? (selected.isEmpty ? "Select Items" : "\(selected.count) Selected") : (folder?.name ?? "Downloads"))
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(selecting)
            .toolbar { toolbar(files) }
            .sheet(isPresented: $showingMove) {
                DownloadMoveView(files: movingFiles) {
                    selected = []
                    selecting = false
                }
            }
            .modifier(FolderDialogs(creating: $creating, newName: $newName, renaming: $renaming, renameText: $renameText, deleting: $deletingFolder))
            .confirmationDialog("Delete \(selected.count) \(selected.count == 1 ? "item" : "items")?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    for file in selected { store.downloads.delete(file) }
                    selected = []
                    selecting = false
                }
            }
            .confirmationDialog("Delete \(deletingFile?.lastPathComponent ?? "item")?", isPresented: Binding(
                get: { deletingFile != nil },
                set: { if !$0 { deletingFile = nil } }
            ), titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let file = deletingFile {
                        deletingFile = nil
                        store.downloads.delete(file)
                    }
                }
            }
            .onChange(of: files) { _, updated in
                selected.formIntersection(updated)
            }
            .onChange(of: folder.map { store.downloads.isUnlocked($0) } ?? true) { _, unlocked in
                if !unlocked { dismissView() }
            }
            .onAppear {
                store.downloads.refresh()
                store.downloads.clearFinished()
                if !openedInitialFile, let target = initialFile, FileManager.default.fileExists(atPath: target.path) {
                    openedInitialFile = true
                    tap(target, in: visible)
                }
            }
    }

    private func dismiss() { dismissLibrary?() }

    private var fileSharing: Bool { store.settings.fileSharing && Paths.sharesCurrentDownloads }

    @ToolbarContentBuilder
    private func toolbar(_ files: [URL]) -> some ToolbarContent {
        if selecting {
            ToolbarItem(placement: .topBarLeading) {
                Button("Cancel") { selecting = false; selected = [] }
            }
            ToolbarItem(placement: .topBarTrailing) {
                let all = Set(files)
                Button(!all.isEmpty && selected == all ? "Deselect All" : "Select All") {
                    selected = (!all.isEmpty && selected == all) ? [] : all
                }
                .disabled(all.isEmpty)
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Button { withAnimation(.smooth) { grid.toggle() } } label: {
                    Image(systemName: grid ? "list.bullet" : "square.grid.2x2")
                }
                .accessibilityLabel(grid ? "Show as List" : "Show as Grid")
            }
            ToolbarItem(placement: .topBarTrailing) {
                let hasVideos = files.contains { MediaKind($0) == .video }
                let hasPhotos = files.contains { ImageCompressor.canCompress($0) }
                Menu {
                    Button { selecting = true } label: { Label("Select", systemImage: "checkmark.circle") }
                        .disabled(files.isEmpty)
                    if store.downloads.batch == nil, hasVideos || hasPhotos {
                        if hasVideos {
                            Menu {
                                ForEach(VideoExport.allCases.filter { $0 != .original }) { mode in
                                    Button { compressAll(files, mode: mode) } label: { Label(mode.title, systemImage: mode.systemImage) }
                                }
                            } label: { Label("Compress All", systemImage: "rectangle.compress.vertical") }
                        } else {
                            Button { compressAll(files, mode: nil) } label: { Label("Compress All Photos", systemImage: "rectangle.compress.vertical") }
                        }
                    }
                    if folder == nil { Button { newName = ""; creating = true } label: { Label("New Folder", systemImage: "folder.badge.plus") } }
                    if fileSharing, folder == nil { Button {
                        if let url = URL(string: "shareddocuments://\(Paths.downloads.path(percentEncoded: true))") { openURL(url) }
                    } label: { Label("Show in Files", systemImage: "folder") } }
                } label: { Image(systemName: "ellipsis") }
                .accessibilityLabel("Download Options")
            }
        }
        if selecting {
            ToolbarItem(placement: .bottomBar) {
                ShareLink(items: Array(selected)) { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share Selected")
                    .disabled(selected.isEmpty)
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button { movingFiles = Array(selected); showingMove = true } label: { Label("Move", systemImage: "folder") }
                    .disabled(selected.isEmpty)
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Menu { bulkCompressMenu } label: { Label("Compress", systemImage: "rectangle.compress.vertical") }
                    .disabled(selected.isEmpty || store.downloads.batch != nil)
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button(role: .destructive) { confirmDelete = true } label: { Image(systemName: "trash") }
                    .accessibilityLabel("Delete Selected")
                    .disabled(selected.isEmpty)
            }
        }
    }

    private func folderRow(_ item: DownloadFolder) -> some View {
        Button {
            Task { if await store.downloads.unlock(item) { openFolder(item) } }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: item.isLocked ? "lock.fill" : "folder.fill").foregroundStyle(.tint).frame(width: 32)
                Text(item.name).lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .tint(.primary)
        .accessibilityLabel(item.isLocked ? "\(item.name), locked folder" : "\(item.name), folder")
        .contextMenu {
            Button { renameText = item.name; renaming = item } label: { Label("Rename", systemImage: "pencil") }
            Button { Task { await store.downloads.setLocked(item, !item.isLocked) } } label: {
                Label(item.isLocked ? "Remove Lock" : "Lock with Face ID or Passcode", systemImage: item.isLocked ? "lock.open" : "lock")
            }
            Button(role: .destructive) { deletingFolder = item } label: { Label("Delete Folder", systemImage: "trash") }
        }
    }

    private var filterPicker: some View {
        Picker("Show", selection: $filter) {
            ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
    }

    private func gridContent(_ files: [URL], privateList: [URL]) -> some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                filterPicker.padding(.horizontal, 16)
                if store.downloads.batch != nil {
                    batchBanner
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.background.secondary, in: .rect(cornerRadius: 16))
                        .padding(.horizontal, 16)
                }
                if !shownFolders.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(shownFolders) { folderRow($0).padding(.horizontal, 16).padding(.vertical, 10) }
                    }
                    .background(.background.secondary, in: .rect(cornerRadius: 16))
                    .padding(.horizontal, 16)
                }
                if !activeItems.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(activeItems) { item in
                            ActiveDownloadRow(item: item).padding(.horizontal, 16).padding(.vertical, 10)
                        }
                    }
                    .background(.background.secondary, in: .rect(cornerRadius: 16))
                    .padding(.horizontal, 16)
                }
                if !privateList.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Private Session · cleared when private tabs close")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 3), spacing: 3) {
                            ForEach(privateList, id: \.self) { file in
                                cell(file, in: privateList, isPrivateItem: true)
                            }
                        }
                    }
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 3), spacing: 3) {
                    ForEach(files, id: \.self) { file in
                        cell(file, in: files, isPrivateItem: false)
                    }
                }
                if folder == nil, fileSharing {
                    Text("Downloads are also in the Files app under On My iPhone › Pane. Locked folders stay out of Files.")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.top, 6)
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func listContent(_ files: [URL], privateList: [URL]) -> some View {
        List {
            Section { filterPicker }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            if store.downloads.batch != nil {
                Section { batchBanner }
            }
            if !shownFolders.isEmpty {
                Section("Folders") { ForEach(shownFolders) { folderRow($0) } }
            }
            if !activeItems.isEmpty {
                Section("In Progress") {
                    ForEach(activeItems) { ActiveDownloadRow(item: $0) }
                }
            }
            if !privateList.isEmpty {
                Section {
                    ForEach(privateList, id: \.self) { file in
                        Button { tap(file, in: privateList) } label: {
                            FileRow(url: file, record: nil, compression: nil)
                        }
                        .tint(.primary)
                        .swipeActions {
                            Button(role: .destructive) { deletingFile = file } label: { Label("Delete", systemImage: "trash") }
                            ShareLink(item: file) { Label("Share", systemImage: "square.and.arrow.up") }.tint(.blue)
                        }
                    }
                } header: { Text("Private Session") } footer: {
                    Text("Saved during your private browsing session and removed when private tabs close.")
                }
            }
            Section {
                ForEach(files, id: \.self) { file in
                    Button { tap(file, in: files) } label: {
                        HStack(spacing: 10) {
                            if selecting { selectionMark(file) }
                            FileRow(url: file, record: store.downloads.record(for: file), compression: store.downloads.compressing[file])
                        }
                    }
                    .tint(.primary)
                    .contextMenu { fileActions(file) }
                    .swipeActions {
                        Button(role: .destructive) { deletingFile = file } label: { Label("Delete", systemImage: "trash") }
                        ShareLink(item: file) { Label("Share", systemImage: "square.and.arrow.up") }.tint(.blue)
                    }
                }
            } footer: {
                if folder == nil, fileSharing {
                    Text("Downloads are also in the Files app under On My iPhone › Pane. Locked folders stay out of Files.")
                }
            }
        }
    }

    private func selectionMark(_ file: URL) -> some View {
        Image(systemName: selected.contains(file) ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .foregroundStyle(selected.contains(file) ? Color.accentColor : .secondary)
    }

    private func cell(_ file: URL, in files: [URL], isPrivateItem: Bool = false) -> some View {
        let kind = MediaKind(file)
        let kindLabel = kind == .video ? "Video" : (kind == .image ? "Image" : "File")
        return Button {
            if isPrivateItem {
                if kind == .other { preview = file } else {
                    let media = files.filter { MediaKind($0) != .other }
                    viewer = ViewerSession(items: media.map { ViewerItem(url: $0, kind: MediaKind($0), isLocal: true) }, index: media.firstIndex(of: file) ?? 0)
                }
            } else {
                tap(file, in: files)
            }
        } label: {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay { LocalThumb(url: file) }
                .overlay(alignment: .bottomLeading) { if kind == .video { DurationBadge(url: file) } }
                .overlay(alignment: .bottom) {
                    if kind == .other {
                        Text(file.lastPathComponent)
                            .font(.caption2).lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .frame(maxWidth: .infinity)
                            .background(.ultraThinMaterial)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if !isPrivateItem && selecting {
                        selectionMark(file).padding(6).shadow(color: .black.opacity(0.4), radius: 2)
                    }
                }
                .overlay { if !isPrivateItem && selecting && selected.contains(file) { Color.black.opacity(0.25) } }
                .overlay(alignment: .bottom) {
                    if let status = store.downloads.compressing[file] {
                        CompressionProgress(status: status)
                            .padding(.horizontal, 6).padding(.vertical, 5)
                            .background(.ultraThinMaterial)
                            .transition(.opacity)
                    }
                }
                .clipped()
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(kindLabel): \(file.lastPathComponent)")
        .accessibilityValue(!isPrivateItem && selecting ? (selected.contains(file) ? "Selected" : "Not selected") : "")
        .contextMenu {
            if isPrivateItem {
                ShareLink(item: file) { Label("Share", systemImage: "square.and.arrow.up") }
                Button(role: .destructive) { deletingFile = file } label: { Label("Delete", systemImage: "trash") }
            } else {
                fileActions(file)
            }
        }
    }

    private func tap(_ file: URL, in files: [URL]) {
        if selecting {
            if selected.contains(file) { selected.remove(file) } else { selected.insert(file) }
            return
        }
        switch MediaKind(file) {
        case .image, .video:
            let media = files.filter { MediaKind($0) != .other }
            let list = media.contains(file) ? media : [file]
            viewer = ViewerSession(items: list.map { ViewerItem(url: $0, kind: MediaKind($0), isLocal: true) }, index: list.firstIndex(of: file) ?? 0)
        case .other:
            preview = file
        }
    }

    private func compressOne(_ file: URL, mode: VideoExport?) {
        Task {
            do {
                let before = FileSize.of(file)
                let result = try await store.downloads.compress(file, to: mode)
                store.showToast("Compressed \(result.lastPathComponent) · \(FileSize.label(from: before, to: FileSize.of(result)))")
            } catch is CancellationError {
                store.showToast("Compression cancelled")
            } catch {
                store.showToast(error.localizedDescription)
            }
        }
    }

    private func compressAll(_ files: [URL], mode: VideoExport?) {
        Task {
            let summary = await store.downloads.compress(batch: files, videoMode: mode)
            store.showToast(summary.message)
        }
    }

    private func compressSelection(_ mode: VideoExport?) {
        let files = Array(selected)
        selected = []
        selecting = false
        Task {
            let summary = await store.downloads.compress(batch: files, videoMode: mode)
            store.showToast(summary.message)
        }
    }

    @ViewBuilder
    private var bulkCompressMenu: some View {
        let videos = selected.filter { MediaKind($0) == .video }.count
        let photos = selected.filter { ImageCompressor.canCompress($0) }.count
        if videos > 0 {
            Section(photos > 0 ? "Videos · photos are compressed too" : "Videos") {
                ForEach(VideoExport.allCases.filter { $0 != .original }) { mode in
                    Button { compressSelection(mode) } label: { Label(mode.title, systemImage: mode.systemImage) }
                }
            }
        }
        if photos > 0 {
            Button { compressSelection(nil) } label: {
                Label(videos > 0 ? "Photos Only" : "Compress \(photos) \(photos == 1 ? "Photo" : "Photos")", systemImage: "photo")
            }
        }
        if videos + photos == 0 {
            Text("None of the selected items can be compressed")
        }
    }

    @ViewBuilder
    private var batchBanner: some View {
        if let batch = store.downloads.batch {
            BatchProgressRow(batch: batch, status: batch.current.flatMap { store.downloads.compressing[$0] }) {
                store.downloads.cancelBatch()
            }
        }
    }

    @ViewBuilder
    private func fileActions(_ file: URL) -> some View {
        let record = store.downloads.record(for: file)
        if let page = record?.page {
            Button { store.newTab(url: page); dismiss() } label: { Label("Go to Original Page", systemImage: "safari") }
        }
        if let source = record?.source {
            Button { store.newTab(url: source); dismiss() } label: { Label("Open Download Link", systemImage: "link") }
            Button { UIPasteboard.general.url = source } label: { Label("Copy Source Link", systemImage: "doc.on.doc") }
        }
        ShareLink(item: file) { Label("Share", systemImage: "square.and.arrow.up") }
        Button { movingFiles = [file]; showingMove = true } label: { Label("Move to Folder", systemImage: "folder") }
        if store.downloads.compressing[file] != nil {
            Button(role: .destructive) { store.downloads.cancelCompression(file) } label: { Label("Cancel Compression", systemImage: "xmark.circle") }
        } else if MediaKind(file) == .video {
            Menu {
                ForEach(VideoExport.allCases.filter { $0 != .original }) { mode in
                    Button { compressOne(file, mode: mode) } label: { Label(mode.title, systemImage: mode.systemImage) }
                }
            } label: { Label("Compress", systemImage: "rectangle.compress.vertical") }
        } else if ImageCompressor.canCompress(file) {
            Button { compressOne(file, mode: nil) } label: { Label("Compress", systemImage: "rectangle.compress.vertical") }
        }
        if MediaKind(file).savableToPhotos {
            Button {
                Task {
                    do {
                        try await PhotoSaver.save(file)
                        store.showToast("Saved to Photos")
                    } catch {
                        store.showToast(error.localizedDescription)
                    }
                }
            } label: { Label("Save to Photos", systemImage: "photo.badge.plus") }
        }
        if ["html", "htm", "pdf", "txt"].contains(file.pathExtension.lowercased()) {
            Button { store.newTab(url: file); dismiss() } label: { Label("Open in Pane", systemImage: "doc.text") }
        }
        Button(role: .destructive) { deletingFile = file } label: { Label("Delete", systemImage: "trash") }
    }
}

private struct DownloadMoveView: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let files: [URL]
    let onMoved: () -> Void
    @State private var creating = false
    @State private var newName = ""
    @State private var failure: String?

    private var targets: [DownloadFolder] {
        store.downloads.folders.filter { target in
            files.contains { $0.deletingLastPathComponent() != target.url }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if files.contains(where: { $0.deletingLastPathComponent() != Paths.downloads }) {
                    Button { move(to: nil) } label: { Label("Downloads", systemImage: "arrow.down.circle") }
                }
                ForEach(targets) { folder in
                    Button {
                        Task { if await store.downloads.unlock(folder) { move(to: folder) } }
                    } label: { Label(folder.name, systemImage: folder.isLocked ? "lock" : "folder") }
                }
                Button { newName = ""; creating = true } label: { Label("New Folder", systemImage: "folder.badge.plus") }
            }
            .navigationTitle("Move to Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .alert("New Folder", isPresented: $creating) {
                TextField("Name", text: $newName)
                Button("Create") { create(locked: false) }
                Button("Create Locked") { create(locked: true) }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Couldn't Move Downloads", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK") { failure = nil }
            } message: { Text(failure ?? "") }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
    }

    private func create(locked: Bool) {
        do {
            let folder = try store.downloads.createFolder(name: newName, locked: locked)
            move(to: folder)
        } catch { failure = error.localizedDescription }
    }

    private func move(to folder: DownloadFolder?) {
        do {
            try store.downloads.move(files, to: folder)
            onMoved()
            dismiss()
        } catch { failure = error.localizedDescription }
    }
}

private struct FolderDialogs: ViewModifier {
    @Environment(BrowserStore.self) private var store
    @Binding var creating: Bool
    @Binding var newName: String
    @Binding var renaming: DownloadFolder?
    @Binding var renameText: String
    @Binding var deleting: DownloadFolder?

    func body(content: Content) -> some View {
        content
            .alert("New Folder", isPresented: $creating) {
                TextField("Name", text: $newName)
                Button("Create") { create(locked: false) }
                Button("Create Locked") { create(locked: true) }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Rename Folder", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $renameText)
                Button("Save") { if let renaming { Task { await store.downloads.rename(renaming, to: renameText) } } }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Delete \(deleting?.name ?? "folder") and everything in it?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("Delete Folder", role: .destructive) { if let deleting { Task { await store.downloads.delete(deleting) } } }
            }
    }

    private func create(locked: Bool) {
        do { _ = try store.downloads.createFolder(name: newName, locked: locked) }
        catch { store.showToast(error.localizedDescription) }
    }

}

private struct CompressionProgress: View {
    let status: CompressionStatus

    var body: some View {
        HStack(spacing: 6) {
            if let fraction = status.fraction {
                ProgressView(value: fraction)
                Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.mini)
                Text("Compressing…").font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .animation(.easeOut(duration: 0.2), value: status.fraction)
    }
}

private struct BatchProgressRow: View {
    let batch: BatchStatus
    let status: CompressionStatus?
    let cancel: () -> Void

    private var fraction: Double {
        guard batch.total > 0 else { return 0 }
        return (Double(batch.done) + (status?.fraction ?? 0)) / Double(batch.total)
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Compressing \(min(batch.done + 1, batch.total)) of \(batch.total)").lineLimit(1)
                ProgressView(value: fraction)
                    .animation(.easeOut(duration: 0.2), value: fraction)
                if let current = batch.current {
                    Text(current.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button(action: cancel) {
                Image(systemName: "xmark.circle.fill").font(.title2).symbolRenderingMode(.hierarchical)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Cancel Compression")
        }
    }
}

private struct FileRow: View {
    let url: URL
    let record: DownloadRecord?
    var compression: CompressionStatus?
    @State private var info: (size: String?, date: String?) = (nil, nil)

    var body: some View {
        let shown = info.size != nil || info.date != nil ? info : (MediaLoader.cachedFileInfo(for: url) ?? (nil, nil))
        let host = record?.page?.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
        HStack(spacing: 12) {
            Color.clear
                .frame(width: 52, height: 52)
                .overlay { LocalThumb(url: url, size: 120) }
                .overlay(alignment: .bottomTrailing) {
                    if MediaKind(url) == .video { Image(systemName: "play.fill").font(.system(size: 9)).foregroundStyle(.white).padding(3).shadow(radius: 2) }
                }
                .clipShape(.rect(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent).lineLimit(1)
                if let compression {
                    CompressionProgress(status: compression)
                } else {
                    Text([shown.size, shown.date, host].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .task(id: "\(url.path)#\(compression == nil)") {
            if let cached = MediaLoader.cachedFileInfo(for: url) {
                info = cached
                return
            }
            info = await MediaLoader.fileInfo(for: url)
        }
    }
}

struct MediaView: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var media: PageMedia?
    @State private var viewer: ViewerSession?

    private var referer: URL? { store.activeTab?.url }
    private var isPrivateTab: Bool { store.activeTab?.isPrivate ?? store.privateMode }

    var body: some View {
        NavigationStack {
            List {
                if let media {
                    Section("Videos") {
                        if media.videos.isEmpty {
                            Text("No videos found on this page.").foregroundStyle(.secondary)
                        }
                        ForEach(media.videos, id: \.self) { videoRow($0, in: media) }
                    }
                    Section("Images") {
                        if media.images.isEmpty {
                            Text("No large images found on this page.").foregroundStyle(.secondary)
                        } else {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                                ForEach(Array(media.images.enumerated()), id: \.element) { position, image in
                                    imageCell(image, position: position, in: media)
                                }
                            }
                            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                        }
                    }
                }
            }
            .overlay { if media == nil { ProgressView() } }
            .navigationTitle("Page Media")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) {
                    Button { Task { await scan() } } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("Refresh Page Media")
                }
            }
            .overlay(alignment: .top) {
                if viewer == nil, let toast = store.toast {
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
                if viewer == nil, let newValue {
                    UIAccessibility.post(notification: .announcement, argument: newValue)
                }
            }
            .alert("Already Downloaded", isPresented: Binding(
                get: { viewer == nil && !store.downloads.duplicatePrompts.isEmpty },
                set: { if !$0 && !store.downloads.duplicatePrompts.isEmpty { store.downloads.resolveDuplicate(download: false) } }
            ), presenting: store.downloads.duplicatePrompts.first) { _ in
                Button("Download Again") { store.downloads.resolveDuplicate(download: true) }
                Button("Cancel", role: .cancel) { store.downloads.resolveDuplicate(download: false) }
            } message: { prompt in
                Text(prompt.message)
            }
            .fullScreenCover(item: $viewer) { session in
                MediaViewer(session: session, onDownload: { item in save(item.url) })
                    .environment(store)
            }
            .task { await scan() }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
    }

    private func imageCell(_ image: PageMedia.Image, position: Int, in media: PageMedia) -> some View {
        let url = URL(string: image.src)
        return Button {
            let items = media.images.compactMap { URL(string: $0.src) }.map { ViewerItem(url: $0, kind: .image, isLocal: false) }
            let index = url.flatMap { target in items.firstIndex { $0.url == target } } ?? min(position, max(items.count - 1, 0))
            viewer = ViewerSession(items: items, index: index, referer: referer)
        } label: {
            Color.clear
                .frame(height: 104)
                .overlay { RemoteThumb(url: url, referer: referer, isPrivate: isPrivateTab) }
                .clipShape(.rect(cornerRadius: 10))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Image \(position + 1)")
        .contextMenu {
            if let url {
                Button { save(url) } label: { Label("Download", systemImage: "arrow.down.to.line") }
                ShareLink(item: url)
                Button { UIPasteboard.general.url = url } label: { Label("Copy Address", systemImage: "doc.on.doc") }
            }
        }
    }

    private func isPlayable(_ video: PageMedia.Video) -> Bool { !video.src.hasPrefix("blob:") && URL(string: video.src) != nil }

    @ViewBuilder
    private func videoRow(_ video: PageMedia.Video, in media: PageMedia) -> some View {
        let url = URL(string: video.src)
        let hls = url.map { StreamDownloader.isPlaylist($0) } ?? false
        let streaming = video.src.hasPrefix("blob:") || hls
        VStack(alignment: .leading, spacing: 10) {
            Button {
                let playable = media.videos.filter(isPlayable)
                let items = playable.compactMap { URL(string: $0.src) }.map { ViewerItem(url: $0, kind: .video, isLocal: false) }
                viewer = ViewerSession(items: items, index: playable.firstIndex(of: video) ?? 0, referer: referer)
            } label: {
                HStack(spacing: 12) {
                    Color.clear
                        .frame(width: 96, height: 58)
                        .overlay {
                            if let poster = video.poster.flatMap(URL.init(string:)) {
                                RemoteThumb(url: poster, referer: referer, isPrivate: isPrivateTab)
                            } else if !streaming {
                                RemoteThumb(url: url, referer: referer, isVideo: true, isPrivate: isPrivateTab)
                            } else {
                                Rectangle().fill(.fill.tertiary)
                            }
                        }
                        .overlay { if isPlayable(video) { Image(systemName: "play.fill").foregroundStyle(.white).shadow(radius: 3) } }
                        .clipShape(.rect(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(url?.lastPathComponent.removingPercentEncoding ?? video.src).font(.subheadline.weight(.medium)).lineLimit(1)
                        Text(details(video, hls: hls)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!isPlayable(video))
            if let url, !streaming || hls {
                Button { save(url) } label: { Label(hls ? "Download Stream" : "Download", systemImage: "arrow.down.to.line") }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button { UIPasteboard.general.string = video.src } label: { Label("Copy Video Address", systemImage: "doc.on.doc") }
        }
    }

    private func details(_ video: PageMedia.Video, hls: Bool) -> String {
        var parts: [String] = []
        if let w = video.width, let h = video.height, w > 0, h > 0 { parts.append("\(Int(w))×\(Int(h))") }
        if let d = video.duration, d > 0 { parts.append(MediaLoader.format(duration: d)) }
        if video.src.hasPrefix("blob:") { parts.append("Stream – can't be played or saved here") }
        else if hls { parts.append("Stream – can be saved as a file") }
        else { parts.append(URL(string: video.src)?.host() ?? "") }
        return parts.joined(separator: " · ")
    }

    private func save(_ url: URL) {
        guard let tab = store.activeTab else { return }
        store.saveMedia(url, to: .downloads, from: tab)
    }

    private func scan() async {
        guard let webView = store.activeTab?.webView else {
            media = PageMedia(videos: [], images: [])
            return
        }
        let json = (try? await webView.callAsyncJavaScript(Scripts.pageMedia, contentWorld: .defaultClient)) as? String
        media = json.flatMap { try? JSONDecoder().decode(PageMedia.self, from: Data($0.utf8)) } ?? PageMedia(videos: [], images: [])
    }
}
