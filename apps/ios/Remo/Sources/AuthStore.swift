import Combine
import Foundation
import Security

struct RemoUser: Decodable, Equatable {
    let id: String
    let email: String
    let name: String
}

/// `GET /api/v1/me`
private struct Account: Decodable {
    let id: String
    let email: String
    let name: String
    /// Missing from an API that predates the settings.
    let settings: DisplaySettings?

    var user: RemoUser { RemoUser(id: id, email: email, name: name) }
}

enum AuthPhase: Equatable {
    case loading
    case signedOut
    case signedIn
}

@MainActor
final class AuthStore: ObservableObject {
    private nonisolated static let accountIDKey = "remo.auth.account-id"
    private nonisolated static let accountEmailKey = "remo.auth.account-email"
    private nonisolated static let accountNameKey = "remo.auth.account-name"

    @Published private(set) var phase: AuthPhase = .loading
    @Published private(set) var user: RemoUser?
    @Published private(set) var isSubmitting = false
    @Published var errorMessage: String?

    private var token: String?

    init() {
        token = KeychainToken.load()
        Task { await restoreSession() }
    }

    func authenticate(email: String, password: String, signUp: Bool) async {
        guard !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, password.count >= 8 else {
            errorMessage = tr("メールアドレスと8文字以上のパスワードが必要です")
            return
        }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            let endpoint = signUp ? "sign-up" : "sign-in"
            var request = URLRequest(url: endpointURL("api/auth/\(endpoint)/email"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "email": email.trimmingCharacters(in: .whitespacesAndNewlines),
                "password": password,
                "name": email.split(separator: "@").first.map(String.init) ?? "Remo user",
            ])

            let (data, response) = try await AppConfig.data(for: request)
            let http = try httpResponse(response)
            guard (200..<300).contains(http.statusCode) else {
                // The server may require a confirmed address before the first sign-in.
                if topLevelCode(from: data) == "EMAIL_NOT_VERIFIED" {
                    throw AuthError.server(tr("メールアドレスの確認が必要です。届いた確認メールのリンクを開いてから、もう一度ログインしてください"))
                }
                if http.statusCode == 429 { throw AuthError.server(tr("試行回数が多すぎます。しばらくしてから再度お試しください")) }
                throw AuthError.server(message(from: data) ?? topLevelMessage(from: data) ?? tr("認証に失敗しました"))
            }
            guard let value = http.value(forHTTPHeaderField: "set-auth-token"), !value.isEmpty else {
                throw AuthError.server(signUp
                    ? tr("確認メールを送信しました。メール内のリンクを開いてからログインしてください")
                    : tr("認証トークンを取得できませんでした"))
            }
            guard KeychainToken.save(value) else {
                throw AuthError.server(tr("ログイン情報を端末に安全に保存できませんでした。もう一度お試しください"))
            }
            token = value
            let revision = Preferences.shared.revision
            let account = try await fetchAccount(token: value)
            user = account.user
            Self.storeUser(account.user)
            phase = .signedIn
            await settle(account, since: revision)
        } catch {
            token = nil
            KeychainToken.remove()
            Self.clearStoredUserID()
            phase = .signedOut
            errorMessage = (error as? AuthError)?.localizedDescription ?? tr("APIに接続できませんでした")
        }
    }

    func signOut() async {
        VideoClipBackup.shared.cancel()
        if let token {
            var request = URLRequest(url: endpointURL("api/auth/sign-out"))
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            _ = try? await AppConfig.data(for: request)
        }
        token = nil
        user = nil
        KeychainToken.remove()
        PhotoBackup.clearRemoteCache()
        Self.clearStoredUserID()
        phase = .signedOut
    }

    /// Deletes the account and its cloud backup; the server always requires
    /// the current password. Returns an error message, or nil once the account
    /// is gone and this device is signed out. Local records are kept.
    func deleteAccount(password: String) async -> String? {
        guard let token else { return tr("ログインしていません") }
        do {
            var request = URLRequest(url: endpointURL("api/v1/account/delete"))
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["password": password])
            let (data, response) = try await AppConfig.data(for: request)
            let http = try httpResponse(response)
            guard (200..<300).contains(http.statusCode) else {
                if errorCode(from: data) == "invalid_password" { return tr("パスワードが正しくありません") }
                if http.statusCode == 429 { return tr("試行回数が多すぎます。しばらくしてから再度お試しください") }
                return tr("アカウントを削除できませんでした")
            }
        } catch {
            return tr("APIに接続できませんでした")
        }
        VideoClipBackup.shared.cancel()
        LifeEventSync.forgetAccount()
        self.token = nil
        user = nil
        KeychainToken.remove()
        PhotoBackup.clearRemoteCache()
        Self.clearStoredUserID()
        phase = .signedOut
        return nil
    }

    /// A request to the API with the signed-in session. A rejected session
    /// (401) throws `APIRequestError.unauthorized`; the caller ends it.
    func sessionRequest(_ path: String, method: String = "GET", json: [String: Any]? = nil) async throws -> (Data, HTTPURLResponse) {
        guard let token else { throw APIRequestError.unauthorized }
        var request = URLRequest(url: endpointURL(path))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // The language of the mails this may send.
        request.setValue(Preferences.shared.language.rawValue, forHTTPHeaderField: "Accept-Language")
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        let (data, response) = try await AppConfig.data(for: request)
        let http = try httpResponse(response)
        if http.statusCode == 401 { throw APIRequestError.unauthorized }
        return (data, http)
    }

    private func restoreSession() async {
        guard let token else {
            Self.clearStoredUserID()
            phase = .signedOut
            return
        }
        do {
            let revision = Preferences.shared.revision
            let account = try await fetchAccount(token: token)
            user = account.user
            Self.storeUser(account.user)
            phase = .signedIn
            await settle(account, since: revision)
        } catch AuthError.unauthorized {
            expireSession()
        } catch {
            // Only the server rejecting the session signs the user out.
            // Starting offline (or during an outage) keeps the session and
            // its backup. A cached account is shown as before; without one the
            // token is kept and the account details are asked for again on the
            // next launch or when the app comes back to the foreground.
            if let cached = Self.storedUser() { user = cached }
            phase = .signedIn
        }
    }

    /// Reads the account details again: a launch may not have reached the API
    /// (offline, 429, 5xx), and the address and the settings can change on
    /// another device or in a mail. The stored token is only dropped when the
    /// server rejects it.
    func refreshAccount() async {
        guard phase == .signedIn, let token else { return }
        do {
            let revision = Preferences.shared.revision
            let account = try await fetchAccount(token: token)
            guard self.token == token else { return }
            if user != account.user { user = account.user }
            Self.storeUser(account.user)
            await settle(account, since: revision)
        } catch AuthError.unauthorized {
            expireSession()
        } catch {}
    }

    /// Applies at once. Without a connection the account gets the choice the
    /// next time its details are read.
    func chooseDisplaySettings(_ choice: DisplaySettings) async {
        Preferences.shared.choose(choice, accountID: signedInID)
        if signedInID != nil { await saveDisplaySettings(choice) }
    }

    private var signedInID: String? { phase == .signedIn ? user?.id : nil }

    private func settle(_ account: Account, since revision: Int) async {
        guard let settings = account.settings, Preferences.shared.revision == revision else { return }
        let missing = Preferences.shared.settle(with: settings, accountID: account.id)
        if !missing.isEmpty { await saveDisplaySettings(missing) }
    }

    private func saveDisplaySettings(_ settings: DisplaySettings) async {
        let revision = Preferences.shared.revision
        var body: [String: Any] = [:]
        body["theme"] = settings.theme?.rawValue
        body["language"] = settings.language?.rawValue
        guard let (_, http) = try? await sessionRequest("api/v1/account/settings", method: "PUT", json: body),
              (200..<300).contains(http.statusCode), Preferences.shared.revision == revision else { return }
        Preferences.shared.markSaved(settings)
    }

    /// The server no longer accepts the stored session: sign out locally so
    /// the settings screen offers to log in again.
    func expireSession() {
        VideoClipBackup.shared.cancel()
        token = nil
        user = nil
        KeychainToken.remove()
        Self.clearStoredUserID()
        phase = .signedOut
    }

    nonisolated static func storedUserID() -> String? {
        UserDefaults.standard.string(forKey: accountIDKey)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }

    private nonisolated static func storeUser(_ user: RemoUser) {
        UserDefaults.standard.set(user.id, forKey: accountIDKey)
        UserDefaults.standard.set(user.email, forKey: accountEmailKey)
        UserDefaults.standard.set(user.name, forKey: accountNameKey)
    }

    /// The signed-in user as last confirmed by the API.
    private nonisolated static func storedUser() -> RemoUser? {
        guard let id = storedUserID() else { return nil }
        return RemoUser(
            id: id,
            email: UserDefaults.standard.string(forKey: accountEmailKey) ?? "",
            name: UserDefaults.standard.string(forKey: accountNameKey) ?? ""
        )
    }

    private nonisolated static func clearStoredUserID() {
        UserDefaults.standard.removeObject(forKey: accountIDKey)
        UserDefaults.standard.removeObject(forKey: accountEmailKey)
        UserDefaults.standard.removeObject(forKey: accountNameKey)
    }

    private func fetchAccount(token: String) async throws -> Account {
        var request = URLRequest(url: endpointURL("api/v1/me"))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await AppConfig.data(for: request)
        let http = try httpResponse(response)
        if http.statusCode == 401 { throw AuthError.unauthorized }
        guard (200..<300).contains(http.statusCode) else {
            throw AuthError.server(message(from: data) ?? tr("セッションが無効です"))
        }
        return try JSONDecoder().decode(APIResponse<Account>.self, from: data).data
    }

    private func endpointURL(_ path: String) -> URL {
        AppConfig.apiBaseURL.appendingPathComponent(path)
    }

    private func httpResponse(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw AuthError.server(tr("不正なレスポンスです")) }
        return http
    }

    private func errorCode(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = object["error"] as? [String: Any] else { return nil }
        return error["code"] as? String
    }

    /// Better Auth reports its own errors as `{ code, message }` at the top level.
    private func topLevelCode(from data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? String
    }

    private func topLevelMessage(from data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
    }

    private func message(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = object["error"] as? [String: Any] else { return nil }
        return error["message"] as? String
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

private struct APIResponse<T: Decodable>: Decodable {
    let data: T
}

enum APIRequestError: Error {
    case unauthorized
}

private enum AuthError: LocalizedError {
    case server(String)
    case unauthorized

    var errorDescription: String? {
        switch self {
        case let .server(message): return message
        case .unauthorized: return tr("セッションが無効です")
        }
    }
}

enum KeychainToken {
    private static let service = "com.remo.timeline.auth"

    static func load() -> String? {
        var result: CFTypeRef?
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
        ]
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ value: String) -> Bool {
        remove()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func remove() {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ] as CFDictionary)
    }
}
