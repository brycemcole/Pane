import Observation
import UIKit
import WebKit

struct ExtensionRecord: Codable, Hashable {
    var id: String
    var enabled = true
    var granted: Bool?
    var allowInPrivateBrowsing: Bool?
}

@Observable
final class InstalledExtension: Identifiable {
    let id: String
    var enabled: Bool
    var granted: Bool?
    var allowInPrivateBrowsing: Bool
    var name: String
    var version = ""
    var summary = ""
    var icon: UIImage?
    var problems: [String] = []
    @ObservationIgnored var context: WKWebExtensionContext?

    init(record: ExtensionRecord) {
        id = record.id
        enabled = record.enabled
        granted = record.granted
        allowInPrivateBrowsing = record.allowInPrivateBrowsing ?? false
        name = record.id
    }
}

struct PermissionRequest: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let resolve: (Bool) -> Void
}

struct SuggestedExtension: Identifiable {
    let id: String
    let name: String
    let detail: String

    static let all = [
        SuggestedExtension(id: "eimadpbcbfnmbkopoojfekhnkhdbieeh", name: "Dark Reader", detail: "Dark mode for every website"),
        SuggestedExtension(id: "ddkjiahejlhfcafbddmgiahcphecmpfh", name: "uBlock Origin Lite", detail: "Content blocker"),
    ]
}

@Observable
final class ExtensionManager: NSObject {
    @ObservationIgnored let controller: WKWebExtensionController
    @ObservationIgnored weak var store: BrowserStore?
    private(set) var installed: [InstalledExtension] = []
    private(set) var installing: Set<String> = []
    var message: String?
    var permissionRequest: PermissionRequest?
    @ObservationIgnored private var permissionQueue: [PermissionRequest] = []
    @ObservationIgnored private let recordsURL = Paths.support.appending(path: "extensions.json")
    @ObservationIgnored private let extensionsDirectory = Paths.extensions
    @ObservationIgnored private static let maxPackageBytes = 64 * 1024 * 1024

    override init() {
        let configuration = WKWebExtensionController.Configuration(identifier: ProfileStorage.activeID ?? UUID(uuidString: "8E0B7F1C-3D2A-4C5B-9F61-2B7A4E0D9C11")!)
        configuration.defaultWebsiteDataStore = ProfileStorage.websiteDataStore
        controller = WKWebExtensionController(configuration: configuration)
        super.init()
        controller.delegate = self
    }

    static func isExtensionURL(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return scheme == "webkit-extension" || scheme == "safari-web-extension"
    }

    var hasEnabledRecords: Bool {
        let records = (try? JSONDecoder().decode([ExtensionRecord].self, from: Data(contentsOf: recordsURL))) ?? []
        return records.contains(where: \.enabled)
    }

    var enabled: [InstalledExtension] { installed.filter { $0.enabled && $0.context?.isLoaded == true } }

    func loadInstalled() async {
        let records = (try? JSONDecoder().decode([ExtensionRecord].self, from: Data(contentsOf: recordsURL))) ?? []
        for record in records { await load(record) }
    }

    func install(chromeStoreInput input: String) async {
        guard let id = CRX.chromeID(from: input) else {
            message = "Paste a Chrome Web Store link or a 32-letter extension ID."
            return
        }
        guard !installing.contains(id) else { return }
        installing.insert(id)
        defer { installing.remove(id) }
        do {
            let downloadURL = try CRX.downloadURL(for: id)
            let (data, response) = try await ProfileStorage.anonymousNetwork.data(from: downloadURL)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 || data.isEmpty || data.count > Self.maxPackageBytes {
                throw CRX.InvalidPackage()
            }
            try await installZip(CRX.zipData(from: data), id: id)
        } catch {
            message = "Couldn't install: \(error.localizedDescription)"
        }
    }

    func installPackage(at url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let id = CRX.chromeID(from: url.deletingPathExtension().lastPathComponent) ?? "local-\(UUID().uuidString.prefix(8).lowercased())"
        guard !installing.contains(id) else { return }
        installing.insert(id)
        defer { installing.remove(id) }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            if let size = values.fileSize, size > Self.maxPackageBytes {
                throw CRX.InvalidPackage()
            }
            let data = try Data(contentsOf: url)
            guard data.count <= Self.maxPackageBytes else { throw CRX.InvalidPackage() }
            try await installZip(CRX.zipData(from: data), id: id)
        } catch {
            message = "Couldn't install: \(error.localizedDescription)"
        }
    }

    private func installZip(_ zip: Data, id: String) async throws {
        let staging = extensionsDirectory.appending(path: ".staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: staging) }
        try await Self.unpack(zip, to: staging)
        let webExtension = try await WKWebExtension(resourceBaseURL: staging)
        guard await confirmInstall(webExtension) else { return }

        let target = folderURL(id)
        if let existing = installed.first(where: { $0.id == id }) {
            if let existingContext = existing.context, existingContext.isLoaded {
                try? controller.unload(existingContext)
            }
            installed.removeAll { $0.id == id }
        }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: staging, to: target)

        let record = ExtensionRecord(id: id, enabled: true, granted: true, allowInPrivateBrowsing: false)
        await load(record, loadIntoController: true)
        guard let item = installed.first(where: { $0.id == id }) else { return }
        saveRecords()
        store?.showToast("Installed \(item.name)")
    }

    private func folderURL(_ id: String) -> URL {
        extensionsDirectory.appending(path: id, directoryHint: .isDirectory)
    }

    @concurrent
    private static func unpack(_ zip: Data, to folder: URL) async throws {
        try ZipArchive.extract(zip, to: folder)
        try adaptManifest(in: folder)
    }

    // WKWebView apps without the web-browser entitlement can't run service workers,
    // so MV3 service-worker backgrounds run as non-persistent background pages instead.
    nonisolated private static func adaptManifest(in folder: URL) throws {
        let file = folder.appending(path: "manifest.json")
        var data = try Data(contentsOf: file)
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { data.removeFirst(3) }
        guard var manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        guard var background = manifest["background"] as? [String: Any] else { return }

        let cleanScriptPath: (String) -> String = { raw in
            raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
        }

        let isModule = (background["type"] as? String)?.lowercased() == "module"
        if isModule {
            let scripts: [String]
            if let worker = background["service_worker"] as? String {
                scripts = [cleanScriptPath(worker)]
            } else if let existing = background["scripts"] as? [String], !existing.isEmpty {
                scripts = existing.map(cleanScriptPath)
            } else {
                scripts = []
            }
            guard !scripts.isEmpty else { return }
            let tags = scripts.map { path in
                let escaped = path
                    .replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "\"", with: "&quot;")
                return "<script type=\"module\" src=\"/\(escaped)\"></script>"
            }.joined(separator: "\n")
            let html = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head><body>\n\(tags)\n</body></html>\n"
            let bgFile = folder.appending(path: "_pane_background.html")
            try Data(html.utf8).write(to: bgFile, options: .atomic)
            manifest["background"] = ["page": "_pane_background.html", "persistent": false]
            try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted]).write(to: file, options: .atomic)
            return
        }

        guard let worker = background["service_worker"] as? String else { return }
        background["scripts"] = [cleanScriptPath(worker)]
        background["persistent"] = false
        background.removeValue(forKey: "service_worker")
        manifest["background"] = background
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted]).write(to: file, options: .atomic)
    }

    private func load(_ record: ExtensionRecord, loadIntoController: Bool = true) async {
        do {
            let folder = folderURL(record.id)
            let legacyArchive = extensionsDirectory.appending(path: "\(record.id).zip")
            if !FileManager.default.fileExists(atPath: folder.path), let zip = try? Data(contentsOf: legacyArchive) {
                try await Self.unpack(zip, to: folder)
                try? FileManager.default.removeItem(at: legacyArchive)
            } else {
                try? Self.adaptManifest(in: folder)
            }
            let webExtension = try await WKWebExtension(resourceBaseURL: folder)
            let context = WKWebExtensionContext(for: webExtension)
            context.uniqueIdentifier = record.id
            context.hasAccessToPrivateData = record.allowInPrivateBrowsing ?? false
            #if DEBUG
            context.isInspectable = true
            #endif
            if record.granted != false { grantRequested(webExtension, in: context) }
            let item = installed.first(where: { $0.id == record.id }) ?? {
                let item = InstalledExtension(record: record)
                installed.append(item)
                return item
            }()
            item.context = context
            item.allowInPrivateBrowsing = record.allowInPrivateBrowsing ?? false
            item.name = webExtension.displayName ?? record.id
            item.version = webExtension.displayVersion ?? webExtension.version ?? ""
            item.summary = webExtension.displayDescription ?? ""
            item.icon = webExtension.icon(for: CGSize(width: 64, height: 64))
            if loadIntoController && record.enabled {
                try controller.load(context)
                if webExtension.hasBackgroundContent {
                    Task { [weak item] in
                        try? await context.loadBackgroundContent()
                        item?.problems = (context.webExtension.errors + context.errors).map(\.localizedDescription)
                    }
                }
            }
            item.problems = (webExtension.errors + context.errors).map(\.localizedDescription)
        } catch {
            message = "\(record.id): \(error.localizedDescription)"
        }
    }

    private func grantRequested(_ webExtension: WKWebExtension, in context: WKWebExtensionContext) {
        for permission in webExtension.requestedPermissions {
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        for pattern in webExtension.requestedPermissionMatchPatterns {
            context.setPermissionStatus(.grantedExplicitly, for: pattern)
        }
        for pattern in webExtension.allRequestedMatchPatterns {
            context.setPermissionStatus(.grantedExplicitly, for: pattern)
        }
    }

    private func confirmInstall(_ webExtension: WKWebExtension) async -> Bool {
        let name = webExtension.displayName ?? "This extension"
        let permissions = webExtension.requestedPermissions.map(\.rawValue).sorted()
        let patterns = webExtension.allRequestedMatchPatterns
        let everywhere = patterns.contains { $0.matchesAllHosts || $0.matchesAllURLs }
        var lines: [String] = []
        if everywhere { lines.append("Access to all websites") } else if !patterns.isEmpty { lines.append("Access to: " + patterns.map(\.string).sorted().joined(separator: ", ")) }
        if !permissions.isEmpty { lines.append("Permissions: " + permissions.joined(separator: ", ")) }
        lines.append("Off in Private Browsing by default.")
        return await withCheckedContinuation { continuation in
            ask("Add \(name)?", lines.joined(separator: "\n")) { continuation.resume(returning: $0) }
        }
    }

    func setEnabled(_ item: InstalledExtension, _ enabled: Bool) {
        guard let context = item.context else { return }
        do {
            if enabled {
                try controller.load(context)
                if context.webExtension.hasBackgroundContent {
                    Task {
                        try? await context.loadBackgroundContent()
                        item.problems = (context.webExtension.errors + context.errors).map(\.localizedDescription)
                    }
                }
            } else {
                try controller.unload(context)
            }
            item.enabled = enabled
            item.problems = (context.webExtension.errors + context.errors).map(\.localizedDescription)
            saveRecords()
        } catch {
            message = error.localizedDescription
        }
    }

    func setAllowInPrivateBrowsing(_ item: InstalledExtension, _ allow: Bool) {
        item.allowInPrivateBrowsing = allow
        item.context?.hasAccessToPrivateData = allow
        saveRecords()
    }

    func shutdown() {
        for item in installed {
            if let context = item.context, context.isLoaded {
                try? controller.unload(context)
            }
            item.context = nil
        }
        controller.delegate = nil
        installed = []
        while !permissionQueue.isEmpty {
            permissionQueue.removeFirst().resolve(false)
        }
        if let pending = permissionRequest {
            permissionRequest = nil
            pending.resolve(false)
        }
        store = nil
    }

    func remove(_ item: InstalledExtension) {
        if let context = item.context, context.isLoaded { try? controller.unload(context) }
        installed.removeAll { $0.id == item.id }
        try? FileManager.default.removeItem(at: folderURL(item.id))
        saveRecords()
    }

    func performAction(_ item: InstalledExtension) {
        guard item.enabled, let context = item.context, context.isLoaded else { return }
        let action = context.action(for: store?.activeTab)
        if action?.presentsPopup != true, let url = context.optionsPageURL {
            store?.newTab(url: url)
            return
        }
        context.performAction(for: store?.activeTab)
    }

    func removeAll() {
        for item in installed { remove(item) }
    }

    func openOptions(_ item: InstalledExtension) {
        guard let url = item.context?.optionsPageURL else { return }
        store?.newTab(url: url)
    }

    func action(for item: InstalledExtension) -> WKWebExtension.Action? {
        item.context?.action(for: store?.activeTab)
    }

    private func saveRecords() {
        let records = installed.map {
            ExtensionRecord(id: $0.id, enabled: $0.enabled, granted: $0.granted, allowInPrivateBrowsing: $0.allowInPrivateBrowsing)
        }
        if let data = try? JSONEncoder().encode(records) {
            safeWrite(data, to: recordsURL)
        }
    }

    private func name(of context: WKWebExtensionContext) -> String {
        context.webExtension.displayName ?? "An extension"
    }

    private func ask(_ title: String, _ message: String, resolve: @escaping (Bool) -> Void) {
        let request = PermissionRequest(title: title, message: message, resolve: resolve)
        if permissionRequest == nil {
            permissionRequest = request
        } else {
            permissionQueue.append(request)
        }
    }

    func resolvePermission(_ allowed: Bool) {
        guard let current = permissionRequest else { return }
        permissionRequest = nil
        current.resolve(allowed)
        if !permissionQueue.isEmpty {
            let next = permissionQueue.removeFirst()
            Task { @MainActor in
                if self.permissionRequest == nil {
                    self.permissionRequest = next
                } else {
                    self.permissionQueue.insert(next, at: 0)
                }
            }
        }
    }
}

extension ExtensionManager: WKWebExtensionControllerDelegate {
    func webExtensionController(_ controller: WKWebExtensionController, openWindowsFor extensionContext: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        store.map { [$0] } ?? []
    }

    func webExtensionController(_ controller: WKWebExtensionController, focusedWindowFor extensionContext: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        store
    }

    func webExtensionController(_ controller: WKWebExtensionController, openNewTabUsing configuration: WKWebExtension.TabConfiguration, for extensionContext: WKWebExtensionContext, completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void) {
        let tab = store?.newTab(url: configuration.url, activate: configuration.shouldBeActive)
        completionHandler(tab, nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, openNewWindowUsing configuration: WKWebExtension.WindowConfiguration, for extensionContext: WKWebExtensionContext, completionHandler: @escaping ((any WKWebExtensionWindow)?, (any Error)?) -> Void) {
        for url in configuration.tabURLs { store?.newTab(url: url) }
        completionHandler(store, nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, openOptionsPageFor extensionContext: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let url = extensionContext.optionsPageURL { store?.newTab(url: url) }
        completionHandler(nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, presentActionPopup action: WKWebExtension.Action, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        guard let popup = action.popupViewController,
              popup.presentingViewController == nil,
              let top = UIApplication.shared.topViewController else {
            if let url = context.optionsPageURL { store?.newTab(url: url) }
            return completionHandler(nil)
        }
        popup.modalPresentationStyle = .pageSheet
        if let sheet = popup.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        if let dismissing = top.presentedViewController, dismissing.isBeingDismissed {
            DispatchQueue.main.async {
                guard let host = UIApplication.shared.topViewController, popup.presentingViewController == nil else {
                    completionHandler(nil)
                    return
                }
                host.present(popup, animated: true)
                completionHandler(nil)
            }
            return
        }
        top.present(popup, animated: true)
        completionHandler(nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissions permissions: Set<WKWebExtension.Permission>, in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext, completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void) {
        let list = permissions.map(\.rawValue).sorted().joined(separator: ", ")
        ask("Allow \(name(of: extensionContext))?", "It's requesting: \(list)") { completionHandler($0 ? permissions : [], nil) }
    }

    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionToAccess urls: Set<URL>, in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext, completionHandler: @escaping (Set<URL>, Date?) -> Void) {
        let hosts = Set(urls.compactMap { $0.host() }).sorted().joined(separator: ", ")
        ask("Allow \(name(of: extensionContext)) on this site?", hosts) { completionHandler($0 ? urls : [], nil) }
    }

    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>, in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext, completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void) {
        let all = matchPatterns.contains { $0.matchesAllHosts || $0.matchesAllURLs }
        let detail = all ? "It wants access to all websites." : matchPatterns.map(\.string).sorted().joined(separator: ", ")
        ask("Allow \(name(of: extensionContext)) website access?", detail) { completionHandler($0 ? matchPatterns : [], nil) }
    }
}
