import CommonCrypto
import Foundation
import Observation
import Security
import SwiftUI
import WebKit
import WidgetKit

nonisolated enum ProfileStorage {
    static let originalID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static var activeID: UUID? {
        guard let raw = UserDefaults.standard.string(forKey: "pane.activeProfile"),
              let id = UUID(uuidString: raw), id != originalID else { return nil }
        return id
    }
    static let anonymousNetwork: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()
    @MainActor static var websiteDataStore: WKWebsiteDataStore {
        guard let id = activeID else { return .default() }
        return WKWebsiteDataStore(forIdentifier: id)
    }
}

nonisolated struct BrowserProfile: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var locked: Bool
    var glyph: String? = nil
    var symbol: String { glyph ?? "person.crop.circle" }
}

enum ProfileGlyphs {
    static let options: [(name: String, symbol: String)] = [
        ("Person", "person.crop.circle"), ("Star", "star.fill"),
        ("Heart", "heart.fill"), ("Moon", "moon.fill"),
        ("Sun", "sun.max.fill"), ("Leaf", "leaf.fill"),
        ("Bolt", "bolt.fill"), ("Flame", "flame.fill"),
        ("Globe", "globe"), ("Game", "gamecontroller.fill"),
        ("Cat", "cat.fill"), ("Dog", "dog.fill")
    ]
}

nonisolated enum ProfilePasscode {
    private static let service = "com.bryce.pane.profile-passcode"
    private static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString]
    }
    private static func derive(_ code: String, salt: Data) -> Data? {
        var output = Data(count: 32)
        let result = output.withUnsafeMutableBytes { bytes in
            salt.withUnsafeBytes { saltBytes in
                code.withCString { text in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), text, code.utf8.count,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 210_000,
                        bytes.bindMemory(to: UInt8.self).baseAddress, 32)
                }
            }
        }
        return result == kCCSuccess ? output : nil
    }
    static func set(_ code: String, for id: UUID) -> Bool {
        var salt = Data(count: 16)
        guard salt.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess,
              let hash = derive(code, salt: salt) else { return false }
        var attributes = query(id)
        attributes[kSecValueData as String] = salt + hash
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            return SecItemUpdate(query(id) as CFDictionary, [kSecValueData as String: salt + hash] as CFDictionary) == errSecSuccess
        }
        return status == errSecSuccess
    }
    static func verify(_ code: String, for id: UUID) -> Bool {
        guard let data = try? savedVerifier(for: id),
              let candidate = derive(code, salt: data.prefix(16)) else { return false }
        return zip(candidate, data.suffix(32)).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
    @concurrent static func setAsync(_ code: String, for id: UUID) async -> Bool { set(code, for: id) }
    @concurrent static func verifyAsync(_ code: String, for id: UUID) async -> Bool { verify(code, for: id) }

    static func savedVerifier(for id: UUID) throws -> Data? {
        var attributes = query(id)
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        guard let data = result as? Data, data.count == 48 else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    static func restoreVerifier(_ data: Data, for id: UUID) throws {
        guard data.count == 48 else { throw CocoaError(.fileReadCorruptFile) }
        var attributes = query(id)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query(id) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func delete(for id: UUID) {
        SecItemDelete(query(id) as CFDictionary)
    }
}

nonisolated struct SyncedProfile: Codable {
    let profile: BrowserProfile
    let verifier: Data?
}

@Observable
final class ProfileManager {
    private(set) var profiles: [BrowserProfile]
    private(set) var current: BrowserProfile
    private(set) var locked: Bool
    var browser: BrowserStore
    var error: String?
    var pendingIncomingURL: URL?
    let cloud = PaneCloudSync()
    private let registryKey = "pane.profiles"
    @ObservationIgnored private(set) var isSwitching = false
    @ObservationIgnored private var failedAttempts: [UUID: Int] = [:]
    @ObservationIgnored private var lockoutUntil: [UUID: Date] = [:]

    init() {
        let defaults = UserDefaults.standard
        let original = BrowserProfile(id: ProfileStorage.originalID, name: "Personal", locked: false)
        let saved = defaults.data(forKey: "pane.profiles").flatMap { try? JSONDecoder().decode([BrowserProfile].self, from: $0) } ?? [original]
        let loaded = saved.isEmpty ? [original] : saved
        let id = defaults.string(forKey: "pane.activeProfile").flatMap(UUID.init(uuidString:)) ?? original.id
        let selected = loaded.first(where: { $0.id == id }) ?? loaded[0]
        profiles = loaded
        current = selected
        defaults.set(selected.id.uuidString, forKey: "pane.activeProfile")
        locked = selected.locked
        browser = BrowserStore(deferActivation: selected.locked)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(data, forKey: registryKey) }
    }

    func cloudProfiles() throws -> [SyncedProfile] {
        try profiles.compactMap { try cloudProfile(id: $0.id) }
    }

    func cloudProfile(id: UUID) throws -> SyncedProfile? {
        guard let profile = profiles.first(where: { $0.id == id }) else { return nil }
        if id == ProfileStorage.originalID, !profile.locked, profile.name == "Personal", profile.glyph == nil { return nil }
        let verifier = profile.locked ? try ProfilePasscode.savedVerifier(for: id) : nil
        if profile.locked && verifier == nil { return nil }
        return SyncedProfile(profile: profile, verifier: verifier)
    }

    func restoreCloudProfile(_ restored: SyncedProfile) throws {
        let profile = restored.profile
        if profile.locked {
            guard let verifier = restored.verifier else { throw CocoaError(.fileReadCorruptFile) }
            try ProfilePasscode.restoreVerifier(verifier, for: profile.id)
        } else {
            ProfilePasscode.delete(for: profile.id)
        }
        let wasLocked = profiles.first(where: { $0.id == profile.id })?.locked ?? false
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        if profile.id == current.id {
            current = profile
            if !wasLocked && profile.locked { lock() }
        }
        save()
    }

    func removeCloudProfile(id: UUID) {
        guard id != ProfileStorage.originalID, id != current.id else { return }
        profiles.removeAll { $0.id == id }
        ProfilePasscode.delete(for: id)
        save()
    }

    func create(name: String, passcode: String?) async -> Bool {
        guard !isSwitching else { return false }
        guard !browser.downloads.hasOngoingWork, browser.extensions.installing.isEmpty else {
            error = "Finish or cancel downloads and extension installs before switching users."; return false
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { error = "Enter a name."; return false }
        if let passcode {
            guard passcode.count >= 6, passcode.allSatisfy(\.isNumber) else {
                error = "Use at least 6 digits."; return false
            }
        }
        let profile = BrowserProfile(id: UUID(), name: name, locked: passcode != nil)
        if let passcode, !(await ProfilePasscode.setAsync(passcode, for: profile.id)) {
            error = "Couldn't save the passcode securely."; return false
        }
        profiles.append(profile)
        save()
        let switched = await select(profile, passcode: passcode)
        if !switched {
            profiles.removeAll { $0.id == profile.id }
            ProfilePasscode.delete(for: profile.id)
            save()
        }
        return switched
    }

    @MainActor
    private func dismissPresentedModals() async {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                guard let root = window.rootViewController, root.presentedViewController != nil else { continue }
                let deadline = ContinuousClock.now + .milliseconds(350)
                if root.presentedViewController?.isBeingDismissed == true {
                    while root.presentedViewController != nil, ContinuousClock.now < deadline {
                        try? await Task.sleep(for: .milliseconds(25))
                    }
                    continue
                }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    var resumed = false
                    func finish() {
                        guard !resumed else { return }
                        resumed = true
                        continuation.resume()
                    }
                    root.dismiss(animated: false) { finish() }
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        finish()
                    }
                }
            }
        }
    }

    func select(_ requested: BrowserProfile, passcode: String? = nil) async -> Bool {
        guard !isSwitching else { return false }
        isSwitching = true
        defer { isSwitching = false }
        guard let profile = profiles.first(where: { $0.id == requested.id }) else { return false }
        if profile.locked {
            if let until = lockoutUntil[profile.id], until > .now {
                let remaining = max(1, Int(ceil(until.timeIntervalSinceNow)))
                error = "Too many attempts. Try again in \(remaining)s."
                return false
            }
            if !(await ProfilePasscode.verifyAsync(passcode ?? "", for: profile.id)) {
                let attempts = (failedAttempts[profile.id] ?? 0) + 1
                failedAttempts[profile.id] = attempts
                if attempts >= 5 {
                    let delay: TimeInterval = attempts == 5 ? 30 : (attempts == 6 ? 60 : 300)
                    lockoutUntil[profile.id] = Date.now.addingTimeInterval(delay)
                    error = "Incorrect passcode. Try again in \(Int(delay))s."
                } else {
                    error = "Incorrect passcode."
                }
                return false
            }
            failedAttempts[profile.id] = nil
            lockoutUntil[profile.id] = nil
        }
        if profile.id == current.id {
            locked = false
            browser.activateIfNeeded()
            error = nil
            return true
        }
        if !locked {
            guard !browser.downloads.hasOngoingWork,
                  browser.extensions.installing.isEmpty else {
                error = "Finish or cancel downloads and extension installs before switching users."; return false
            }
        }
        await dismissPresentedModals()
        browser.shutdownForProfileSwitch()
        UserDefaults.standard.set(profile.id.uuidString, forKey: "pane.activeProfile")
        current = profile
        browser = BrowserStore()
        locked = false
        error = nil
        return true
    }

    func setGlyph(_ glyph: String) {
        guard ProfileGlyphs.options.contains(where: { $0.symbol == glyph }),
              let index = profiles.firstIndex(where: { $0.id == current.id }) else { return }
        profiles[index].glyph = glyph
        current = profiles[index]
        save()
    }

    func setPasscode(_ code: String, currentPasscode: String? = nil) async -> Bool {
        if current.locked {
            guard let currentPasscode, await ProfilePasscode.verifyAsync(currentPasscode, for: current.id) else {
                error = "Current passcode is incorrect."; return false
            }
        }
        guard code.count >= 6, code.allSatisfy(\.isNumber) else {
            error = "Use at least 6 digits."; return false
        }
        guard await ProfilePasscode.setAsync(code, for: current.id) else {
            error = "Couldn't save the passcode securely."; return false
        }
        guard let index = profiles.firstIndex(where: { $0.id == current.id }) else { return false }
        profiles[index].locked = true
        current = profiles[index]
        save()
        return true
    }

    func lock() {
        if current.locked {
            browser.bookmarks.lockAll()
            browser.downloads.lockAll()
            browser.saveSession()
            locked = true
        }
    }

    func handleIncoming(_ url: URL) {
        if url == PaneShared.inboxURL {
            openSharedLinks()
        } else if locked || browser.isLocked {
            pendingIncomingURL = url
        } else {
            browser.handleIncoming(url)
        }
    }

    /// Links wait in the shared inbox until the browser they'll open in is unlocked.
    func openSharedLinks() {
        guard !locked, !browser.isLocked else { return }
        for link in PaneShared.takeLinks() { browser.openShared(link) }
    }

    var widgetFavorites: [WidgetFavorite]? {
        guard !current.locked, !locked, !browser.settings.appLock else { return nil }
        return browser.bookmarks.favorites.prefix(4).map { WidgetFavorite(title: $0.title, url: $0.url) }
    }

    func updateWidget(_ favorites: [WidgetFavorite]?) async {
        var content = WidgetContent(isHidden: favorites == nil)
        for var favorite in favorites ?? [] {
            if let icon = await FaviconCache.load(host: favorite.url.host()?.lowercased() ?? "") {
                let side = CGSize(width: 96, height: 96)
                favorite.icon = (icon.preparingThumbnail(of: side) ?? icon).pngData()
            }
            content.favorites.append(favorite)
        }
        guard !Task.isCancelled, content != PaneShared.widgetContent, PaneShared.setWidgetContent(content) else { return }
        WidgetCenter.shared.reloadAllTimelines()
    }

    func drainPendingURL() {
        openSharedLinks()
        guard !locked, !browser.isLocked, let url = pendingIncomingURL else { return }
        pendingIncomingURL = nil
        browser.handleIncoming(url)
    }
}

struct ProfilesView: View {
    var isModal = false
    @Environment(ProfileManager.self) private var manager
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var currentCode = ""
    @State private var code = ""
    @State private var confirmation = ""
    @State private var selected: BrowserProfile?
    @State private var creating = false
    @State private var settingLock = false
    @State private var verifying = false

    private var errorBinding: Binding<Bool> {
        Binding(get: { manager.error != nil }, set: { if !$0 { manager.error = nil } })
    }

    var body: some View {
        List {
            Section("Users") {
                ForEach(manager.profiles) { profile in
                    Button {
                        if profile.locked {
                            selected = profile
                            code = ""
                        } else {
                            let sameProfile = profile.id == manager.current.id
                            Task { if await manager.select(profile), sameProfile { dismiss() } }
                        }
                    } label: {
                        HStack {
                            Label(profile.name, systemImage: profile.symbol)
                            Spacer()
                            if profile.locked {
                                Image(systemName: "lock.fill").font(.caption)
                                    .accessibilityLabel("Locked")
                            }
                            if profile.id == manager.current.id { Image(systemName: "checkmark") }
                        }
                    }
                }
                if !manager.locked {
                    Button { creating = true; name = ""; code = ""; confirmation = "" } label: {
                        Label("Add User", systemImage: "person.badge.plus")
                    }
                }
            }
            if !manager.locked { Section {
                Menu {
                    ForEach(ProfileGlyphs.options, id: \.symbol) { option in
                        Button { manager.setGlyph(option.symbol) } label: {
                            if manager.current.symbol == option.symbol {
                                Label(option.name, systemImage: "checkmark")
                            } else {
                                Label(option.name, systemImage: option.symbol)
                            }
                        }
                    }
                } label: { Label("Choose User Icon", systemImage: manager.current.symbol) }
                Button(manager.current.locked ? "Change User Passcode" : "Lock This User") {
                    settingLock = true; currentCode = ""; code = ""; confirmation = ""
                }
                if manager.current.locked { Button("Lock Now") { manager.lock(); dismiss() } }
            } footer: {
                Text("Users have separate website data, tabs, history, bookmarks, settings and downloads. Passcodes lock Pane, but do not encrypt files or protect downloads exposed in Files.")
            } }
        }
        .navigationTitle("Users")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isModal {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .sheet(isPresented: $creating) {
            NavigationStack {
                Form {
                    TextField("Name", text: $name)
                    Section("Optional passcode") {
                        SecureField("Passcode", text: $code).keyboardType(.numberPad)
                        SecureField("Confirm passcode", text: $confirmation).keyboardType(.numberPad)
                    }
                    Text("Use at least 6 digits. If you forget it, this user cannot be unlocked.").font(.footnote).foregroundStyle(.secondary)
                }
                .navigationTitle("New User")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { creating = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add") {
                            verifying = true
                            Task {
                                let ok = await manager.create(name: name, passcode: code.isEmpty ? nil : code)
                                verifying = false
                                if ok { creating = false; code = ""; confirmation = "" }
                            }
                        }.disabled(verifying || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (!code.isEmpty && (code.count < 6 || code != confirmation || !code.allSatisfy(\.isNumber))))
                    }
                }
                .alert("Users", isPresented: errorBinding) {
                    Button("OK", role: .cancel) { manager.error = nil }
                } message: { Text(manager.error ?? "") }
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
        }
        .alert("Unlock \(selected?.name ?? "User")", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil; code = "" } })) {
            SecureField("Passcode", text: $code).keyboardType(.numberPad)
            Button("Cancel", role: .cancel) { selected = nil; code = "" }
            Button("Unlock") {
                guard let profile = selected else { return }
                let entered = code
                let sameProfile = profile.id == manager.current.id
                selected = nil
                code = ""
                Task {
                    if await manager.select(profile, passcode: entered), sameProfile { dismiss() }
                }
            }
        }
        .sheet(isPresented: $settingLock) {
            NavigationStack {
                Form {
                    if manager.current.locked {
                        SecureField("Current passcode", text: $currentCode).keyboardType(.numberPad)
                    }
                    SecureField("New passcode", text: $code).keyboardType(.numberPad)
                    SecureField("Confirm passcode", text: $confirmation).keyboardType(.numberPad)
                    Text("Use at least 6 digits. If you forget it, this user cannot be unlocked.").font(.footnote).foregroundStyle(.secondary)
                }
                .navigationTitle("User Passcode")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { settingLock = false; currentCode = ""; code = ""; confirmation = "" } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            verifying = true
                            Task {
                                let ok = await manager.setPasscode(code, currentPasscode: manager.current.locked ? currentCode : nil)
                                verifying = false
                                if ok { settingLock = false; currentCode = ""; code = ""; confirmation = "" }
                            }
                        }
                        .disabled(verifying || (manager.current.locked && currentCode.isEmpty) || code.count < 6 || code != confirmation || !code.allSatisfy(\.isNumber))
                    }
                }
                .alert("Users", isPresented: errorBinding) {
                    Button("OK", role: .cancel) { manager.error = nil }
                } message: { Text(manager.error ?? "") }
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
        }
        .alert("Users", isPresented: Binding(get: { !creating && !settingLock && manager.error != nil }, set: { if !$0 { manager.error = nil } })) {
            Button("OK", role: .cancel) { manager.error = nil }
        } message: { Text(manager.error ?? "") }
    }
}

struct ProfileLockView: View {
    @Environment(ProfileManager.self) private var manager
    @State private var code = ""
    @State private var choosing = false
    @State private var verifying = false
    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "person.crop.circle.badge.lock").font(.system(size: 56)).foregroundStyle(.secondary)
            Text(manager.current.name).font(.title2.bold())
            SecureField("Passcode", text: $code).keyboardType(.numberPad).textContentType(.password)
                .textFieldStyle(.roundedBorder).frame(maxWidth: 240)
            if let error = manager.error { Text(error).foregroundStyle(.red).font(.footnote) }
            Button("Unlock") {
                let entered = code
                verifying = true
                Task {
                    let ok = await manager.select(manager.current, passcode: entered)
                    verifying = false
                    if ok { code = "" }
                }
            }
            .disabled(verifying || code.isEmpty)
            .buttonStyle(.glassProminent)
            Button("Switch User") { choosing = true }
                .buttonStyle(.glass)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .sheet(isPresented: $choosing) {
            NavigationStack { ProfilesView(isModal: true) }
                .scrollEdgeEffectStyle(.soft, for: .all)
        }
    }
}
