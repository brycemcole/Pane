import AuthenticationServices
import CryptoKit
import Foundation
import Network
import Security
import SwiftUI

// MARK: - Models

struct ChatGPTCredentials: Codable, Sendable, Equatable {
    var clientID: String
    var accessToken: String
    var refreshToken: String
    var idToken: String?
    var expiresAt: Date
    var scopes: [String]
    var email: String?
}

struct ChatGPTModel: Identifiable, Hashable, Sendable {
    let slug: String
    let displayName: String
    var id: String { slug }
}

enum ChatGPTAccountError: LocalizedError {
    case registrationIncomplete
    case stateMismatch
    case denied
    case missingScope
    case notSignedIn
    case http(Int, String)
    case malformed(String)

    var errorDescription: String? {
        switch self {
        case .registrationIncomplete: "OpenAI did not return a client ID for this app."
        case .stateMismatch: "The sign-in response did not match the request. Try again."
        case .denied: "Sign-in was cancelled or denied."
        case .missingScope: "Your ChatGPT account was not granted permission to use plan credits from this app."
        case .notSignedIn: "Sign in with ChatGPT first."
        case .http(let code, _): "OpenAI returned \(code). Try signing in again."
        case .malformed(let what): "Unexpected response from OpenAI (\(what))."
        }
    }
}

// MARK: - Account

@MainActor
final class ChatGPTAccount: ObservableObject {
    static let shared = ChatGPTAccount()

    nonisolated static let enabledDefaultsKey = "feeds.chatgpt.enabled"
    nonisolated static let modelDefaultsKey = "feeds.chatgpt.model"
    private static let hostIDKey = "feeds.chatgpt.hostURN"
    private static let clientIDKey = "feeds.chatgpt.clientID"
    private static let keychainService = "com.bryce.pane.chatgpt"
    private static let keychainAccount = "credentials"
    private static let callbackScheme = "pane-chatgpt"
    private static let authorizeURL = "https://auth.openai.com/api/accounts/authorize"
    nonisolated static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    nonisolated static let apiBase = "https://api.openai.com/v1"
    private static let requiredScope = "chatgpt.tokens.use.direct"

    @Published private(set) var credentials: ChatGPTCredentials?
    @Published private(set) var models: [ChatGPTModel] = []
    @Published private(set) var isWorking = false
    @Published var errorMessage: String?

    private var webSession: ASWebAuthenticationSession?
    private let anchor = ChatGPTPresentationAnchor()

    var isSignedIn: Bool { credentials != nil }

    init() {
        credentials = Self.readCredentials()
    }

    // MARK: Sign in

    func signIn() async {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            try await performSignIn()
            await refreshModels()
        } catch ASWebAuthenticationSessionError.canceledLogin {
            // User closed the sheet; nothing to report.
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private(set) var sessionID = UUID()

    func signOut() {
        sessionID = UUID()
        refreshing?.cancel()
        refreshing = nil
        credentials = nil
        models = []
        PaneDefaults.store.set(false, forKey: Self.enabledDefaultsKey)
        Self.deleteCredentials()
        PaneDefaults.store.removeObject(forKey: Self.modelDefaultsKey)
    }

    private func performSignIn() async throws {
        let defaults = UserDefaults.standard
        let hostID: String = {
            if let existing = defaults.string(forKey: Self.hostIDKey) { return existing }
            let created = "urn:uuid:" + UUID().uuidString.lowercased()
            defaults.set(created, forKey: Self.hostIDKey)
            return created
        }()
        let savedClientID = defaults.string(forKey: Self.clientIDKey)

        let verifier = try Self.randomURLSafe(bytes: 48)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = try Self.randomURLSafe(bytes: 24)
        let nonce = try Self.randomURLSafe(bytes: 24)

        let redirector = ChatGPTLoopbackRedirector(callbackScheme: Self.callbackScheme)
        let port = try await redirector.start()
        defer { redirector.stop() }
        let redirectURI = "http://127.0.0.1:\(port)/auth/callback"

        var items: [URLQueryItem] = [
            .init(name: "client_id", value: savedClientID ?? "dynamic_agent_client"),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "scope", value: "openid profile email offline_access resource.invoke \(Self.requiredScope)"),
            .init(name: "resource", value: Self.apiBase),
            .init(name: "state", value: state),
            .init(name: "nonce", value: nonce),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "ext_agent_host_id", value: hostID),
        ]
        if savedClientID == nil { items.append(.init(name: "agent_name_hint", value: "Pane")) }
        var components = URLComponents(string: Self.authorizeURL)!
        components.queryItems = items

        let callback = try await runWebSession(url: components.url!)
        let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }

        if value("error") != nil { throw ChatGPTAccountError.denied }
        guard value("state") == state else { throw ChatGPTAccountError.stateMismatch }
        guard let code = value("code") else { throw ChatGPTAccountError.malformed("no code") }
        guard let clientID = savedClientID ?? value("client_id"), clientID != "dynamic_agent_client" else {
            throw ChatGPTAccountError.registrationIncomplete
        }

        let token = try await Self.tokenRequest([
            "grant_type": "authorization_code",
            "client_id": clientID,
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": redirectURI,
            "resource": Self.apiBase,
        ])
        guard token.scopes.contains(Self.requiredScope) else { throw ChatGPTAccountError.missingScope }
        defaults.set(clientID, forKey: Self.clientIDKey)
        let claims = Self.claims(fromJWT: token.idToken)
        if token.idToken != nil {
            guard (claims["nonce"] as? String) == nonce else { throw ChatGPTAccountError.stateMismatch }
        }
        let creds = ChatGPTCredentials(
            clientID: clientID,
            accessToken: token.accessToken,
            refreshToken: token.refreshToken ?? "",
            idToken: token.idToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(token.expiresIn)),
            scopes: token.scopes,
            email: claims["email"] as? String
        )
        try Self.saveCredentials(creds)
        credentials = creds
    }

    private func runWebSession(url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let done = LockedFlag()
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: Self.callbackScheme) { [weak self] callbackURL, error in
                Task { @MainActor in self?.webSession = nil }
                guard done.setOnce() else { return }
                if let callbackURL {
                    continuation.resume(returning: callbackURL)
                } else {
                    continuation.resume(throwing: error ?? ChatGPTAccountError.denied)
                }
            }
            session.presentationContextProvider = anchor
            session.prefersEphemeralWebBrowserSession = true
            webSession = session
            let started = session.start()
            if !started, done.setOnce() {
                webSession = nil
                continuation.resume(throwing: ChatGPTAccountError.denied)
            }
        }
    }

    // MARK: Tokens

    /// A currently valid access token, refreshing it first when it is about to expire.
    private var refreshing: Task<String, Error>?

    func validAccessToken() async throws -> String {
        try Task.checkCancellation()
        let task: Task<String, Error>
        if let existing = refreshing {
            task = existing
        } else {
            // Do not tie the refresh network call to a single caller's cancellation:
            // OpenAI rotates refresh tokens, so cancelling mid-flight can drop the replacement token.
            let created = Task { [weak self] () throws -> String in
                guard let self else { throw ChatGPTAccountError.notSignedIn }
                defer { self.refreshing = nil }
                return try await self.refreshIfNeeded()
            }
            refreshing = created
            task = created
        }
        let token = try await task.value
        try Task.checkCancellation()
        return token
    }

    private func refreshIfNeeded() async throws -> String {
        guard var creds = credentials else { throw ChatGPTAccountError.notSignedIn }
        if creds.expiresAt.timeIntervalSinceNow > 90 { return creds.accessToken }
        guard !creds.refreshToken.isEmpty else { throw ChatGPTAccountError.notSignedIn }
        do {
            let token = try await Self.tokenRequest([
                "grant_type": "refresh_token",
                "client_id": creds.clientID,
                "refresh_token": creds.refreshToken,
                "resource": Self.apiBase,
            ])
            guard credentials == creds else { throw ChatGPTAccountError.notSignedIn }
            creds.accessToken = token.accessToken
            if let newRefresh = token.refreshToken { creds.refreshToken = newRefresh }
            creds.expiresAt = Date().addingTimeInterval(TimeInterval(token.expiresIn))
            if !token.scopes.isEmpty { creds.scopes = token.scopes }
            try Self.saveCredentials(creds)
            credentials = creds
            return creds.accessToken
        } catch ChatGPTAccountError.http(let status, let detail) where status == 400 || status == 401 {
            // The refresh token is spent or revoked; ask the user to sign in again.
            if credentials == creds, detail.contains("invalid_grant") || detail.contains("refresh_token") || status == 401 { signOut() }
            throw ChatGPTAccountError.notSignedIn
        }
    }

    private struct TokenResponse {
        var accessToken: String
        var refreshToken: String?
        var idToken: String?
        var expiresIn: Int
        var scopes: [String]
    }

    private nonisolated static func tokenRequest(_ form: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        request.httpBody = form
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
            .data(using: .utf8)
        let (data, response) = try await ProfileStorage.anonymousNetwork.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ChatGPTAccountError.http(status, String(decoding: data.prefix(300), as: UTF8.self))
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String else {
            throw ChatGPTAccountError.malformed("token")
        }
        var scopes: [String] = []
        if let list = json["scopes"] as? [String] { scopes = list }
        else if let text = (json["scope"] as? String) ?? (json["scopes"] as? String) {
            scopes = text.split(separator: " ").map(String.init)
        }
        return TokenResponse(
            accessToken: access,
            refreshToken: json["refresh_token"] as? String,
            idToken: json["id_token"] as? String,
            expiresIn: (json["expires_in"] as? Int) ?? 3600,
            scopes: scopes
        )
    }

    // MARK: Models

    func refreshModels() async {
        errorMessage = nil
        do {
            let token = try await validAccessToken()
            var request = URLRequest(url: URL(string: "\(Self.apiBase)/models")!)
            request.timeoutInterval = 20
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await ProfileStorage.anonymousNetwork.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                throw ChatGPTAccountError.http(status, String(decoding: data.prefix(300), as: UTF8.self))
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = (json["models"] ?? json["data"]) as? [[String: Any]] else {
                throw ChatGPTAccountError.malformed("models")
            }
            let found: [ChatGPTModel] = list.compactMap { entry in
                guard let slug = (entry["slug"] ?? entry["id"]) as? String else { return nil }
                if let visibility = entry["visibility"] as? String, visibility != "list" { return nil }
                return ChatGPTModel(slug: slug, displayName: (entry["display_name"] as? String) ?? slug)
            }
            guard credentials != nil else { return }
            models = found
            let defaults = PaneDefaults.store
            if defaults.string(forKey: Self.modelDefaultsKey) == nil
                || !found.contains(where: { $0.slug == defaults.string(forKey: Self.modelDefaultsKey) }) {
                if let first = found.first { defaults.set(first.slug, forKey: Self.modelDefaultsKey) }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Keychain

    private static var keychainQuery: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: keychainService, kSecAttrAccount: keychainAccount]
    }

    private static func readCredentials() -> ChatGPTCredentials? {
        var query = keychainQuery
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(ChatGPTCredentials.self, from: data)
    }

    private static func saveCredentials(_ credentials: ChatGPTCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        let status = SecItemUpdate(keychainQuery as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = keychainQuery
            item[kSecValueData] = data
            item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(added)) }
        } else if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private static func deleteCredentials() {
        SecItemDelete(keychainQuery as CFDictionary)
    }

    // MARK: Helpers

    private nonisolated static func randomURLSafe(bytes: Int) throws -> String {
        var data = Data(count: bytes)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        guard status == errSecSuccess else { throw ChatGPTAccountError.malformed("random") }
        return base64URL(data)
    }

    private nonisolated static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private nonisolated static func claims(fromJWT jwt: String?) -> [String: Any] {
        guard let payload = jwt?.split(separator: ".").dropFirst().first else { return [:] }
        var text = String(payload).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        guard let data = Data(base64Encoded: text),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }
}

// MARK: - Loopback redirect

/// Receives OpenAI's `http://127.0.0.1` redirect and bounces it to the app's own URL scheme so
/// the in-app browser sheet can close itself.
final class ChatGPTLoopbackRedirector: @unchecked Sendable {
    private let callbackScheme: String
    private let queue = DispatchQueue(label: "chatgpt.loopback")
    private var listener: NWListener?

    init(callbackScheme: String) { self.callbackScheme = callbackScheme }

    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            let resumed = LockedFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue, resumed.setOnce() { continuation.resume(returning: port) }
                case .failed(let error):
                    if resumed.setOnce() { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private nonisolated func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [callbackScheme] data, _, _, _ in
            let request = String(decoding: data ?? Data(), as: UTF8.self)
            let firstLine = request.split(whereSeparator: { $0 == "\r" || $0 == "\n" }).first.map(String.init) ?? ""
            let parts = firstLine.split(separator: " ")
            let target = parts.count >= 2 ? String(parts[1]) : ""
            let validPath = target == "/auth/callback" || target.hasPrefix("/auth/callback?")
            guard validPath, !target.contains(where: { $0 == "\r" || $0 == "\n" }) else {
                let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: notFound.data(using: .utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            var query = ""
            if let q = target.firstIndex(of: "?") {
                query = String(target[target.index(after: q)...])
            }
            guard !query.contains(where: { $0.asciiValue.map { $0 < 0x20 || $0 == 0x7F } ?? false }) else {
                let bad = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: bad.data(using: .utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            let response = "HTTP/1.1 302 Found\r\nLocation: \(callbackScheme)://callback?\(query)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}

private nonisolated final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func setOnce() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if value { return false }
        value = true
        return true
    }
}

final class ChatGPTPresentationAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.flatMap(\.windows).first {
            return window
        }
        if let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first {
            return ASPresentationAnchor(windowScene: scene)
        }
        return ASPresentationAnchor()
    }
}

// MARK: - Settings UI

struct ChatGPTAccountView: View {
    var isModal = false
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var account = ChatGPTAccount.shared
    @AppStorage(ChatGPTAccount.enabledDefaultsKey) private var useChatGPT = false
    @AppStorage(ChatGPTAccount.modelDefaultsKey) private var selectedModel = ""

    var body: some View {
        Form {
            if let creds = account.credentials {
                Section {
                    LabeledContent("Signed in", value: creds.email ?? "ChatGPT account")
                    Toggle("Choose feed items with ChatGPT", isOn: $useChatGPT)
                } footer: {
                    Text("When Favorites loads a pinned feed, Pane sends the site name, page and link titles, destination hosts and paths, nearby text, and image descriptions to OpenAI. This uses your ChatGPT plan credits and applies to all Pane users on this device.")
                }

                Section {
                    if account.models.isEmpty {
                        Text(selectedModel.isEmpty ? "No models loaded yet" : selectedModel)
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Model", selection: $selectedModel) {
                            ForEach(account.models) { model in
                                Text(model.displayName).tag(model.slug)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                    Button {
                        Task { await account.refreshModels() }
                    } label: {
                        Label("Refresh Models", systemImage: "arrow.clockwise")
                    }
                } header: {
                    Text("Model")
                } footer: {
                    Text("These are the models your ChatGPT account can use right now.")
                }

                Section {
                    Button("Sign Out", role: .destructive) {
                        useChatGPT = false
                        account.signOut()
                    }
                }
            } else {
                Section {
                    Button {
                        Task { await account.signIn() }
                    } label: {
                        HStack {
                            Label("Sign in with ChatGPT", systemImage: "person.badge.key")
                            if account.isWorking { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(account.isWorking)
                } footer: {
                    Text("Sign in on OpenAI’s own page. You can then turn on item selection for pinned feeds. Tokens stay in this device’s Keychain.")
                }
            }

            if let message = account.errorMessage {
                Section { Text(message).foregroundStyle(.red).font(.footnote) }
            }
        }
        .navigationTitle("ChatGPT")
        .toolbar {
            if isModal {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task {
            if account.isSignedIn && account.models.isEmpty { await account.refreshModels() }
        }
    }
}

extension ChatGPTAccount {
    func respond(model: String, session: URLSession, instructions: String, input: [[String: String]]) async throws -> String {
        guard !model.isEmpty else { throw ChatGPTAccountError.notSignedIn }
        let token = try await validAccessToken()
        try Task.checkCancellation()
        var request = URLRequest(url: URL(string: "\(ChatGPTAccount.apiBase)/responses")!, timeoutInterval: 40)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "store": false, "stream": true,
            "instructions": instructions, "input": input
        ])
        let (bytes, response) = try await session.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        var output = ""
        for try await line in bytes.lines where line.hasPrefix("data:") {
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { return output }
            guard let event = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { continue }
            switch event["type"] as? String {
            case "response.output_text.delta":
                output += event["delta"] as? String ?? ""
            case "response.completed", "response.incomplete":
                return output
            case "response.failed", "error":
                throw URLError(.cannotParseResponse)
            default:
                break
            }
        }
        if !output.isEmpty { return output }
        throw URLError(.cannotParseResponse)
    }
}
