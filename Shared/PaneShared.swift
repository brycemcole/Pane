import Foundation
import Security

nonisolated struct SharedLink: Codable, Identifiable, Sendable {
    enum Action: String, Codable, Sendable { case tab, favorite, bookmark, readingList, download }
    var id = UUID()
    var url: URL
    var title: String
    var action: Action
    var date = Date.now
}

nonisolated struct WidgetFavorite: Codable, Hashable, Identifiable, Sendable {
    var title: String
    var url: URL
    var icon: Data?
    var id: URL { url }
}

nonisolated struct WidgetContent: Codable, Equatable, Sendable {
    var favorites: [WidgetFavorite] = []
    var isHidden = false
}

/// Passes data between Pane and its extensions through a shared keychain group,
/// which signs with the wildcard profile where an app group would not.
nonisolated enum PaneShared {
    static let newTabURL = URL(string: "pane://new-tab")!
    static let inboxURL = URL(string: "pane://inbox")!
    private static let group = "A792L5W262.com.bryce.pane.shared"
    private static let inbox = "com.bryce.pane.shared-links"
    private static let widget = "com.bryce.pane.widget"

    static func openURL(for url: URL) -> URL {
        var parts = URLComponents()
        parts.scheme = "pane"
        parts.host = "open"
        // Encode everything reserved so a link's own query can't be read as Pane's.
        parts.percentEncodedQuery = "url=" + (url.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
        return parts.url ?? newTabURL
    }

    static func add(_ link: SharedLink) -> Bool {
        guard let data = try? JSONEncoder().encode(link) else { return false }
        return write(data, service: inbox, account: link.id.uuidString)
    }

    static func takeLinks() -> [SharedLink] {
        var search = query(service: inbox)
        search[kSecMatchLimit as String] = kSecMatchLimitAll
        search[kSecReturnAttributes as String] = true
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess,
              let rows = result as? [[String: Any]] else { return [] }
        var links: [SharedLink] = []
        for row in rows {
            guard let account = row[kSecAttrAccount as String] as? String else { continue }
            if let data = row[kSecValueData as String] as? Data, let link = try? JSONDecoder().decode(SharedLink.self, from: data) {
                links.append(link)
            }
            SecItemDelete(query(service: inbox, account: account) as CFDictionary)
        }
        return links.sorted { $0.date < $1.date }
    }

    static var widgetContent: WidgetContent {
        var search = query(service: widget, account: "content")
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return WidgetContent() }
        return (try? JSONDecoder().decode(WidgetContent.self, from: data)) ?? WidgetContent()
    }

    static func setWidgetContent(_ content: WidgetContent) -> Bool {
        guard let data = try? JSONEncoder().encode(content) else { return false }
        return write(data, service: widget, account: "content")
    }

    private static func query(service: String, account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: group,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    private static func write(_ data: Data, service: String, account: String) -> Bool {
        let base = query(service: service, account: account)
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(base as CFDictionary, values as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        return SecItemAdd(base.merging(values) { _, new in new } as CFDictionary, nil) == errSecSuccess
    }
}
