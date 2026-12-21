import SwiftUI

struct ReadingListContentView: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismissLibrary) private var dismissLibrary
    @State private var search = ""
    @State private var showUnreadOnly = false
    @State private var confirmClearRead = false
    let onOpen: (URL) -> Void

    private var canAddCurrentPage: Bool {
        guard let tab = store.activeTab, let url = tab.url else { return false }
        return ["http", "https"].contains(url.scheme?.lowercased() ?? "") && !store.readingList.contains(url)
    }

    private var filtered: [ReadingListItem] {
        let base = showUnreadOnly ? store.readingList.items.filter { !$0.isRead } : store.readingList.items
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.title.lowercased().contains(q)
                || $0.url.absoluteString.lowercased().contains(q)
                || $0.excerpt.lowercased().contains(q)
        }
    }

    var body: some View {
        let isSearching = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        List {
            if let tab = store.activeTab, canAddCurrentPage {
                Section {
                    Button {
                        store.addToReadingList(tab)
                    } label: {
                        Label("Add Current Page", systemImage: "plus.circle")
                    }
                }
            }

            if filtered.isEmpty && canAddCurrentPage {
                Section {
                    ContentUnavailableView(
                        isSearching ? "No Results" : (showUnreadOnly ? "No Unread Items" : "No Reading List Items"),
                        systemImage: isSearching ? "magnifyingglass" : "eyeglasses",
                        description: Text(isSearching ? "Check the spelling or try a new search." : (showUnreadOnly ? "Everything in your Reading List has been read." : "Save articles from the Page Menu or by long-pressing any link."))
                    )
                    .listRowBackground(Color.clear)
                }
            }

            ForEach(filtered) { item in
                Button {
                    store.readingList.markRead(item)
                    onOpen(item.url)
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Favicon(url: item.url, size: 34, cachedOnly: store.privateMode)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                if !item.isRead {
                                    Circle()
                                        .fill(.tint)
                                        .frame(width: 7, height: 7)
                                        .accessibilityLabel("Unread")
                                }
                                Text(item.title)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(2)
                                    .foregroundStyle(.primary)
                            }
                            Text(item.url.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 } ?? item.url.absoluteString)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if !item.excerpt.isEmpty {
                                Text(item.excerpt)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 2)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .swipeActions(edge: .leading) {
                    Button {
                        store.readingList.toggleRead(item)
                    } label: {
                        Label(item.isRead ? "Mark Unread" : "Mark Read", systemImage: item.isRead ? "circle.fill" : "checkmark.circle")
                    }
                    .tint(.blue)
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        store.readingList.remove(item)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
                .contextMenu {
                    Button {
                        store.readingList.markRead(item)
                        store.newTab(url: item.url)
                        dismissLibrary?()
                    } label: {
                        Label("Open in New Tab", systemImage: "plus.square.on.square")
                    }
                    Button {
                        store.readingList.toggleRead(item)
                    } label: {
                        Label(item.isRead ? "Mark Unread" : "Mark Read", systemImage: item.isRead ? "circle" : "checkmark.circle")
                    }
                    ShareLink(item: item.url)
                    Button {
                        UIPasteboard.general.url = item.url
                    } label: {
                        Label("Copy Link", systemImage: "doc.on.doc")
                    }
                    Button(role: .destructive) {
                        store.readingList.remove(item)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "Search Reading List")
        .overlay {
            if filtered.isEmpty && !canAddCurrentPage {
                if isSearching {
                    ContentUnavailableView.search(text: search)
                } else {
                    ContentUnavailableView(
                        showUnreadOnly ? "No Unread Items" : "No Reading List Items",
                        systemImage: "eyeglasses",
                        description: Text(showUnreadOnly ? "Everything in your Reading List has been read." : "Save articles from the Page Menu or by long-pressing any link.")
                    )
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .bottomBar) {
                Button(showUnreadOnly ? "Show All" : "Show Unread") {
                    showUnreadOnly.toggle()
                }
            }
            if store.readingList.items.contains(where: \.isRead) {
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button("Clear Read", role: .destructive) {
                        confirmClearRead = true
                    }
                }
            }
        }
        .confirmationDialog("Clear all read articles from Reading List?", isPresented: $confirmClearRead, titleVisibility: .visible) {
            Button("Clear Read", role: .destructive) { store.readingList.clearRead() }
        }
    }
}
