import Foundation
import SwiftUI
import UniformTypeIdentifiers
import WebKit

enum SafariImportExport {
    struct ImportSummary {
        var bookmarks = 0
        var history = 0

        var message: String {
            var parts: [String] = []
            if bookmarks > 0 { parts.append("\(bookmarks) bookmark\(bookmarks == 1 ? "" : "s")") }
            if history > 0 { parts.append("\(history) history item\(history == 1 ? "" : "s")") }
            if parts.isEmpty { return "No new items found to import." }
            return "Imported " + parts.joined(separator: " and ") + "."
        }
    }

    struct ImportError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static let maxImportBytes = 64 * 1024 * 1024

    static func importFile(at url: URL, into store: BrowserStore) async throws -> ImportSummary {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let ext = url.pathExtension.lowercased()
        let stagingDir = Paths.staging
        let expectedProfileID = store.profileID
        enum ParsedItem {
            case bookmarks([(title: String, url: URL, favorite: Bool, folderName: String?)])
            case history(Data)
        }
        let parsedItems: [ParsedItem] = try await Task.detached(priority: .userInitiated) {
            if let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize), fileSize > maxImportBytes {
                throw ImportError(message: "That import file is larger than 64 MB.")
            }
            let data = try Data(contentsOf: url)
            guard data.count <= maxImportBytes else {
                throw ImportError(message: "That import file is larger than 64 MB.")
            }
            if ext == "zip" {
                let tempDir = stagingDir.appending(path: "SafariImport-\(UUID().uuidString)", directoryHint: .isDirectory)
                defer { try? FileManager.default.removeItem(at: tempDir) }
                try ZipArchive.extract(data, to: tempDir)
                var out: [ParsedItem] = []
                let enumerator = FileManager.default.enumerator(at: tempDir, includingPropertiesForKeys: nil)
                while let file = enumerator?.nextObject() as? URL {
                    let name = file.lastPathComponent.lowercased()
                    if name.hasSuffix(".html") || name.hasSuffix(".htm"),
                       let htmlData = try? Data(contentsOf: file),
                       let html = String(data: htmlData, encoding: .utf8) ?? String(data: htmlData, encoding: .isoLatin1) {
                        out.append(.bookmarks(parseNetscapeBookmarks(html)))
                    } else if name.contains("history"), name.hasSuffix(".json"),
                              let jsonData = try? Data(contentsOf: file) {
                        out.append(.history(jsonData))
                    }
                }
                return out
            } else if let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
                return [.bookmarks(parseNetscapeBookmarks(html))]
            }
            return []
        }.value

        guard store.profileID == expectedProfileID,
              store.profileID == ProfileStorage.activeID,
              !store.isResettingLibrary else {
            return ImportSummary()
        }

        var summary = ImportSummary()
        for item in parsedItems {
            switch item {
            case .bookmarks(let entries):
                summary.bookmarks += store.bookmarks.importEntries(entries)
            case .history(let jsonData):
                summary.history += importSafariHistoryJSON(jsonData, into: store)
            }
        }
        return summary
    }

    nonisolated static func parseNetscapeBookmarks(_ html: String) -> [(title: String, url: URL, favorite: Bool, folderName: String?)] {
        var results: [(title: String, url: URL, favorite: Bool, folderName: String?)] = []
        var folderStack: [String?] = []
        var pendingFolder: String?

        let tokenPattern = "(?is)<h3[^>]*>(.*?)</h3>|<a\\b[^>]*\\s+href\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')[^>]*>(.*?)</a>|<dl\\b[^>]*>|</dl>"
        guard let regex = try? NSRegularExpression(pattern: tokenPattern) else { return [] }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))

        for match in matches {
            let full = ns.substring(with: match.range).lowercased()
            if match.range(at: 1).location != NSNotFound {
                let raw = ns.substring(with: match.range(at: 1))
                pendingFolder = cleanText(raw)
            } else if full.hasPrefix("<dl") {
                if let folder = pendingFolder {
                    folderStack.append(folder)
                    pendingFolder = nil
                } else {
                    folderStack.append(nil)
                }
            } else if full.hasPrefix("</dl") {
                if !folderStack.isEmpty { folderStack.removeLast() }
            } else if match.range(at: 4).location != NSNotFound {
                let hrefRange = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 3)
                guard hrefRange.location != NSNotFound else { continue }
                let href = SiteInfoStore.decodeHTMLEntities(ns.substring(with: hrefRange))
                let title = cleanText(ns.substring(with: match.range(at: 4)))
                guard let url = URL(string: href), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
                let namedStack = folderStack.compactMap { $0 }
                let currentFolder = namedStack.last
                let isFavorite = namedStack.contains {
                    let lower = $0.lowercased()
                    return lower == "favorites" || lower == "favourites" || lower == "bookmarks bar"
                }
                results.append((title: title, url: url, favorite: isFavorite, folderName: currentFolder))
            }
        }
        return results
    }

    nonisolated private static func cleanText(_ html: String) -> String {
        let stripped = html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return SiteInfoStore.decodeHTMLEntities(stripped)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func importSafariHistoryJSON(_ data: Data, into store: BrowserStore) -> Int {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let records = root["history"] as? [[String: Any]] else { return 0 }
        var entries: [(url: URL, title: String, date: Date)] = []
        entries.reserveCapacity(min(records.count, 5_000))
        for item in records.prefix(5_000) {
            guard let rawURL = item["url"] as? String,
                  let url = URL(string: rawURL),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
            let title = item["title"] as? String ?? ""
            let date: Date
            if let usec = item["time_usec"] as? Double {
                date = Date(timeIntervalSince1970: usec / 1_000_000)
            } else if let usecInt = item["time_usec"] as? Int64 {
                date = Date(timeIntervalSince1970: Double(usecInt) / 1_000_000)
            } else if let usecInt = item["time_usec"] as? Int {
                date = Date(timeIntervalSince1970: Double(usecInt) / 1_000_000)
            } else {
                date = .now
            }
            entries.append((url: url, title: title, date: date))
        }
        return store.history.importEntries(entries)
    }

    static func exportBookmarksHTML(from bookmarks: BookmarkStore) -> URL? {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }

        var lines: [String] = [
            "<!DOCTYPE NETSCAPE-Bookmark-file-1>",
            "<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">",
            "<TITLE>Pane Bookmarks</TITLE>",
            "<H1>Bookmarks</H1>",
            "<DL><p>",
        ]

        if !bookmarks.favorites.isEmpty || !bookmarks.folders(favorite: true).isEmpty {
            lines.append("    <DT><H3>Favorites</H3>")
            lines.append("    <DL><p>")
            for item in bookmarks.favorites {
                lines.append("        <DT><A HREF=\"\(escape(item.url.absoluteString))\">\(escape(item.title))</A>")
            }
            for folder in bookmarks.folders(favorite: true) where !folder.isLocked {
                lines.append("        <DT><H3>\(escape(folder.name))</H3>")
                lines.append("        <DL><p>")
                for item in bookmarks.contents(of: folder) {
                    lines.append("            <DT><A HREF=\"\(escape(item.url.absoluteString))\">\(escape(item.title))</A>")
                }
                lines.append("        </DL><p>")
            }
            lines.append("    </DL><p>")
        }

        for item in bookmarks.bookmarks {
            lines.append("    <DT><A HREF=\"\(escape(item.url.absoluteString))\">\(escape(item.title))</A>")
        }
        for folder in bookmarks.folders(favorite: false) where !folder.isLocked {
            lines.append("    <DT><H3>\(escape(folder.name))</H3>")
            lines.append("    <DL><p>")
            for item in bookmarks.contents(of: folder) {
                lines.append("        <DT><A HREF=\"\(escape(item.url.absoluteString))\">\(escape(item.title))</A>")
            }
            lines.append("    </DL><p>")
        }
        lines.append("</DL><p>")

        let output = Paths.staging.appending(path: "Pane Bookmarks.html")
        guard let data = lines.joined(separator: "\n").data(using: .utf8) else { return nil }
        safeWrite(data, to: output)
        return FileManager.default.fileExists(atPath: output.path) ? output : nil
    }
}

struct WebsiteDataView: View {
    @Environment(BrowserStore.self) private var store
    @State private var records: [WKWebsiteDataRecord] = []
    @State private var loading = true
    @State private var search = ""
    @State private var confirmClearAll = false

    private var filtered: [WKWebsiteDataRecord] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = records.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        guard !q.isEmpty else { return base }
        return base.filter { $0.displayName.lowercased().contains(q) }
    }

    var body: some View {
        List {
            if !filtered.isEmpty {
                Section("Stored Website Data") {
                    ForEach(filtered, id: \.displayName) { record in
                        HStack {
                            Text(record.displayName)
                            Spacer()
                            Text(dataTypesLabel(record))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                Task { await remove(record) }
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }

                Section {
                    Button("Remove All Website Data", role: .destructive) {
                        confirmClearAll = true
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "Search Websites")
        .overlay {
            if loading {
                ProgressView()
            } else if filtered.isEmpty {
                ContentUnavailableView(
                    records.isEmpty ? "No Website Data" : "No Matching Websites",
                    systemImage: "globe",
                    description: Text(records.isEmpty ? "Cookies and site storage will appear here as you browse." : "Try a different search.")
                )
            }
        }
        .navigationTitle("Website Data")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadRecords() }
        .confirmationDialog("Remove all website data?", isPresented: $confirmClearAll, titleVisibility: .visible) {
            Button("Remove All", role: .destructive) {
                Task {
                    await ProfileStorage.websiteDataStore.removeData(
                        ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                        modifiedSince: .distantPast
                    )
                    records = []
                    store.showToast("Website data removed")
                }
            }
        } message: {
            Text("This signs you out of websites and removes cached data.")
        }
    }

    private func loadRecords() async {
        loading = true
        records = await ProfileStorage.websiteDataStore.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        loading = false
    }

    private func remove(_ record: WKWebsiteDataRecord) async {
        await ProfileStorage.websiteDataStore.removeData(ofTypes: record.dataTypes, for: [record])
        records.removeAll { $0.displayName == record.displayName }
    }

    private func dataTypesLabel(_ record: WKWebsiteDataRecord) -> String {
        let count = record.dataTypes.count
        return count == 1 ? "1 store" : "\(count) stores"
    }
}
