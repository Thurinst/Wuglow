import Foundation

/// 云同步客户端（阶段 E）：按 docs/cloud-sync/openapi.yaml。
/// 原则：默认关、服务器地址可配置（占位未配置时不发请求）、
/// access/refresh token 只存 Keychain（绝不落 UserDefaults 明文）、
/// 离线/失败只报状态，本地翻译、历史、记忆完全不受影响。
/// 本文件只依赖 Foundation + KeychainStore/LocalBackup/HistoryStore，
/// 数据层单测可直接编译（传输层可注入假实现）。

// MARK: - 配置

enum CloudSyncConfig {
    /// 占位默认地址（openapi servers 占位符）：未改成真实域名前视为未配置，
    /// 不向占位域名发任何请求。
    static let placeholderBaseURL = "https://dev.sync.example.com/v1"
    static let serverURLKey = "cloudSyncServerURL"
    static let enabledKey = "cloudSyncEnabled"
    static let emailKey = "cloudSyncEmail"
    static let verifiedKey = "cloudSyncEmailVerified"
    static let loggedInKey = "cloudSyncLoggedIn"   // 非机密标记，UI 显示用
    static let lastSyncKey = "cloudSyncLastSyncAt"
    static let cursorKey = "cloudSyncHistoryCursor"
    static let deviceIDKey = "cloudSyncDeviceID"
    static let syncedIDsKey = "cloudSyncSyncedHistoryIDs"

    static func baseURLString(defaults: UserDefaults) -> String {
        let raw = defaults.string(forKey: serverURLKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? placeholderBaseURL : raw
    }

    static func isPlaceholder(_ s: String) -> Bool {
        s.contains("example.com")
    }

    /// 校验并规范化服务器地址：必须 https（本机联调允许 http://localhost
    /// 与 127.0.0.1）；返回去尾斜杠后的字符串，非法返回 nil。
    static func normalizedBaseURL(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty else { return nil }
        if scheme == "https" { return s }
        if scheme == "http", host == "localhost" || host == "127.0.0.1" {
            return s
        }
        return nil
    }

    static func deviceID(defaults: UserDefaults) -> String {
        if let id = defaults.string(forKey: deviceIDKey), !id.isEmpty {
            return id
        }
        let id = "mac-" + UUID().uuidString.lowercased()
        defaults.set(id, forKey: deviceIDKey)
        return id
    }

    static func isValidEmail(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = t.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty,
              parts[1].contains("."), !t.contains(" ") else { return false }
        return true
    }

    /// openapi RegisterRequest/PasswordResetConfirm：8...128
    static func isValidPassword(_ s: String) -> Bool {
        s.count >= 8 && s.count <= 128
    }
}

// MARK: - 错误

enum CloudSyncError: Error, Equatable {
    case notConfigured            // 占位地址未改
    case invalidServerURL
    case invalidEmail
    case invalidPassword
    case notLoggedIn
    case offline(String)          // 网络层失败：本地不受影响
    case http(status: Int, code: String, message: String,
              retryable: Bool, retryAfter: Int?)
    case decoding(String)
    case keychain(String)

    var isEmailNotVerified: Bool {
        if case .http(_, let code, _, _, _) = self {
            return code == "email_not_verified"
        }
        return false
    }

    /// 给用户看的一句话；离线/未配置都明示本地不受影响。
    var userMessage: String {
        switch self {
        case .notConfigured:
            return "云同步服务器尚未配置（当前为占位地址），未发送任何数据；"
                + "本地翻译、历史与记忆照常使用。"
        case .invalidServerURL:
            return "服务器地址无效：须为 https 地址（本机联调可用 http://localhost）。"
        case .invalidEmail:
            return "邮箱格式不正确。"
        case .invalidPassword:
            return "密码须为 8–128 位。"
        case .notLoggedIn:
            return "尚未登录云同步账户。"
        case .offline:
            return "网络不可用，云同步未完成；本地数据未改动，联网后可重试。"
        case .http(let status, let code, let message, _, let retryAfter):
            if code == "email_not_verified" {
                return "邮箱尚未验证：请点验证邮件中的链接后，再同步。"
                    + "本地功能不受影响。"
            }
            if status == 401 { return "登录已失效，请重新登录。" }
            if status == 429 {
                return "请求太频繁，请稍后再试"
                    + (retryAfter.map { "（约 \($0) 秒后）" } ?? "") + "。"
            }
            if status == 409 { return "该邮箱已注册，请直接登录。" }
            return "云同步失败（\(status) \(code)）：\(message)"
        case .decoding:
            return "服务器返回无法解析，云同步未完成；本地数据未改动。"
        case .keychain(let m):
            return "钥匙串保存失败：\(m)。未回退明文存储。"
        }
    }
}

// MARK: - 传输层（可注入，单测用假实现）

protocol CloudSyncTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

final class URLSessionCloudSyncTransport: CloudSyncTransport {
    private let session: URLSession
    init(timeout: TimeInterval = 15) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        session = URLSession(configuration: cfg)
    }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudSyncError.offline("非 HTTP 响应")
        }
        return (data, http)
    }
}

// MARK: - 模型（openapi schemas，snake_case）

enum CloudJSONValue: Codable, Equatable {
    case bool(Bool), number(Double), string(String), null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else { self = .null }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

struct CloudRegisterResponse: Codable, Equatable {
    var userID: String
    var email: String
    var emailVerified: Bool
    enum CodingKeys: String, CodingKey {
        case userID = "user_id", email, emailVerified = "email_verified"
    }
}

struct CloudTokenResponse: Codable, Equatable {
    var accessToken: String
    var refreshToken: String
    var tokenType: String
    var expiresIn: Int
    var userID: String
    var emailVerified: Bool
    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", refreshToken = "refresh_token"
        case tokenType = "token_type", expiresIn = "expires_in"
        case userID = "user_id", emailVerified = "email_verified"
    }
}

struct CloudMeResponse: Codable, Equatable {
    var userID: String
    var email: String
    var emailVerified: Bool
    var tokenValid: Bool
    enum CodingKeys: String, CodingKey {
        case userID = "user_id", email
        case emailVerified = "email_verified", tokenValid = "token_valid"
    }
}

struct CloudSyncState: Codable, Equatable {
    var deviceID: String
    var lastPullAt: String?
    var lastPushAt: String?
    var serverTime: String
    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id", lastPullAt = "last_pull_at"
        case lastPushAt = "last_push_at", serverTime = "server_time"
    }
}

struct CloudSettingItem: Codable, Equatable {
    var settingKey: String
    var settingValue: CloudJSONValue
    var updatedAt: String?
    var serverUpdatedAt: String?
    var clientUpdatedAt: String?
    enum CodingKeys: String, CodingKey {
        case settingKey = "setting_key", settingValue = "setting_value"
        case updatedAt = "updated_at"
        case serverUpdatedAt = "server_updated_at"
        case clientUpdatedAt = "client_updated_at"
    }
}

struct CloudHistoryItem: Codable, Equatable {
    var id: String
    var sourceText: String
    var translatedText: String
    var sourceLang: String
    var targetLang: String
    var appContext: String?
    var createdAt: String?
    var clientCreatedAt: String?
    var deviceID: String
    var deletedAt: String?
    enum CodingKeys: String, CodingKey {
        case id, sourceText = "source_text"
        case translatedText = "translated_text"
        case sourceLang = "source_lang", targetLang = "target_lang"
        case appContext = "app_context", createdAt = "created_at"
        case clientCreatedAt = "client_created_at"
        case deviceID = "device_id", deletedAt = "deleted_at"
    }
}

// MARK: - 客户端

final class CloudSyncClient {
    static let accessAccount = "cloudSyncAccessToken"
    static let refreshAccount = "cloudSyncRefreshToken"

    let defaults: UserDefaults
    private let transport: CloudSyncTransport
    private let secrets: SecretStore

    init(defaults: UserDefaults = .standard,
         transport: CloudSyncTransport = URLSessionCloudSyncTransport(),
         secrets: SecretStore = KeychainStore.shared) {
        self.defaults = defaults
        self.transport = transport
        self.secrets = secrets
    }

    // 非机密状态（不读钥匙串即可显示）
    var isLoggedIn: Bool { defaults.bool(forKey: CloudSyncConfig.loggedInKey) }
    var email: String { defaults.string(forKey: CloudSyncConfig.emailKey) ?? "" }
    var emailVerified: Bool {
        defaults.bool(forKey: CloudSyncConfig.verifiedKey)
    }
    var syncEnabled: Bool { defaults.bool(forKey: CloudSyncConfig.enabledKey) }
    var lastSyncAt: Date? {
        defaults.object(forKey: CloudSyncConfig.lastSyncKey) as? Date
    }
    var baseURLString: String {
        CloudSyncConfig.baseURLString(defaults: defaults)
    }
    var isConfigured: Bool {
        !CloudSyncConfig.isPlaceholder(baseURLString)
            && CloudSyncConfig.normalizedBaseURL(baseURLString) != nil
    }

    func setSyncEnabled(_ on: Bool) {
        defaults.set(on, forKey: CloudSyncConfig.enabledKey)
    }

    /// 保存服务器地址；非法地址拒绝写入。占位地址允许存（等于未配置）。
    @discardableResult
    func saveServerURL(_ raw: String) -> Bool {
        guard let normalized = CloudSyncConfig.normalizedBaseURL(raw) else {
            return false
        }
        defaults.set(normalized, forKey: CloudSyncConfig.serverURLKey)
        return true
    }

    // MARK: 请求构造

    func makeRequest(path: String, method: String,
                     body: [String: Any]? = nil,
                     authorized: Bool = false,
                     query: [URLQueryItem] = []) throws -> URLRequest {
        let base = baseURLString
        if CloudSyncConfig.isPlaceholder(base) {
            throw CloudSyncError.notConfigured
        }
        guard let normalized = CloudSyncConfig.normalizedBaseURL(base),
              var comps = URLComponents(string: normalized + path) else {
            throw CloudSyncError.invalidServerURL
        }
        if !query.isEmpty { comps.queryItems = query }
        guard let url = comps.url else {
            throw CloudSyncError.invalidServerURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(CloudSyncConfig.deviceID(defaults: defaults),
                     forHTTPHeaderField: "X-Device-Id")
        if method != "GET" {
            // openapi：写接口 Idempotency-Key 必填（24h 同键同结果）
            req.setValue(UUID().uuidString.lowercased(),
                         forHTTPHeaderField: "Idempotency-Key")
        }
        if authorized, let token = secrets.read(account: Self.accessAccount),
           !token.isEmpty {
            req.setValue("Bearer \(token)",
                         forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.setValue("application/json",
                         forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    private func perform(_ req: URLRequest) async throws -> Data {
        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await transport.send(req)
        } catch let e as CloudSyncError {
            throw e
        } catch {
            throw CloudSyncError.offline("\(error)")
        }
        if (200..<300).contains(http.statusCode) { return data }
        throw Self.parseError(data: data, status: http.statusCode,
                              headers: http.allHeaderFields)
    }

    static func parseError(data: Data, status: Int,
                           headers: [AnyHashable: Any]) -> CloudSyncError {
        var code = "internal"
        var message = "HTTP \(status)"
        var retryable = status >= 500 || status == 429
        if let obj = try? JSONSerialization.jsonObject(with: data)
            as? [String: Any],
           let err = obj["error"] as? [String: Any] {
            code = err["code"] as? String ?? code
            message = err["message"] as? String ?? message
            retryable = err["retryable"] as? Bool ?? retryable
        }
        let retryAfter = (headers["Retry-After"] as? String)
            .flatMap { Int($0) }
        return .http(status: status, code: code, message: message,
                     retryable: retryable, retryAfter: retryAfter)
    }

    private func decode<T: Decodable>(_ type: T.Type,
                                      from data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw CloudSyncError.decoding("\(error)") }
    }

    /// 已登录请求：401 时用 refresh 轮换一次后重试一次（openapi refresh）。
    private func authorized(path: String, method: String,
                            body: [String: Any]? = nil,
                            query: [URLQueryItem] = []) async throws -> Data {
        guard isLoggedIn else { throw CloudSyncError.notLoggedIn }
        do {
            return try await perform(try makeRequest(
                path: path, method: method, body: body,
                authorized: true, query: query))
        } catch CloudSyncError.http(let status, _, _, _, _)
            where status == 401 {
            try await refreshTokens()
            return try await perform(try makeRequest(
                path: path, method: method, body: body,
                authorized: true, query: query))
        }
    }

    // MARK: Token（只进 Keychain）

    private func storeTokens(_ t: CloudTokenResponse,
                             email: String) throws {
        let a = SecretMigration.save(account: Self.accessAccount,
                                     value: t.accessToken, store: secrets)
        let r = SecretMigration.save(account: Self.refreshAccount,
                                     value: t.refreshToken, store: secrets)
        guard a == .success, r == .success else {
            throw CloudSyncError.keychain("token 写入未成功")
        }
        defaults.set(true, forKey: CloudSyncConfig.loggedInKey)
        defaults.set(email, forKey: CloudSyncConfig.emailKey)
        defaults.set(t.emailVerified, forKey: CloudSyncConfig.verifiedKey)
    }

    func clearLocalSession() {
        _ = secrets.delete(account: Self.accessAccount)
        _ = secrets.delete(account: Self.refreshAccount)
        defaults.set(false, forKey: CloudSyncConfig.loggedInKey)
        defaults.set(false, forKey: CloudSyncConfig.verifiedKey)
        defaults.removeObject(forKey: CloudSyncConfig.cursorKey)
        defaults.removeObject(forKey: CloudSyncConfig.syncedIDsKey)
    }

    // MARK: 账户接口

    func register(email: String, password: String) async throws
        -> CloudRegisterResponse {
        let mail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CloudSyncConfig.isValidEmail(mail) else {
            throw CloudSyncError.invalidEmail
        }
        guard CloudSyncConfig.isValidPassword(password) else {
            throw CloudSyncError.invalidPassword
        }
        let data = try await perform(try makeRequest(
            path: "/auth/register", method: "POST",
            body: ["email": mail, "password": password]))
        return try decode(CloudRegisterResponse.self, from: data)
    }

    func login(email: String, password: String) async throws
        -> CloudTokenResponse {
        let mail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CloudSyncConfig.isValidEmail(mail) else {
            throw CloudSyncError.invalidEmail
        }
        guard !password.isEmpty else { throw CloudSyncError.invalidPassword }
        let data = try await perform(try makeRequest(
            path: "/auth/login", method: "POST",
            body: ["email": mail, "password": password]))
        let tokens = try decode(CloudTokenResponse.self, from: data)
        try storeTokens(tokens, email: mail)
        return tokens
    }

    func refreshTokens() async throws {
        guard let refresh = secrets.read(account: Self.refreshAccount),
              !refresh.isEmpty else {
            clearLocalSession()
            throw CloudSyncError.notLoggedIn
        }
        do {
            let data = try await perform(try makeRequest(
                path: "/auth/refresh", method: "POST",
                body: ["refresh_token": refresh]))
            let tokens = try decode(CloudTokenResponse.self, from: data)
            try storeTokens(tokens, email: email)
        } catch CloudSyncError.http(let status, _, _, _, _)
            where status == 401 {
            clearLocalSession()
            throw CloudSyncError.notLoggedIn
        }
    }

    /// 登出：通知服务端吊销 refresh；离线也清本地会话（本地数据保留）。
    func logout() async {
        if isLoggedIn, isConfigured {
            let refresh = secrets.read(account: Self.refreshAccount) ?? ""
            _ = try? await perform(try makeRequest(
                path: "/auth/logout", method: "POST",
                body: ["refresh_token": refresh], authorized: true))
        }
        clearLocalSession()
    }

    func me() async throws -> CloudMeResponse {
        let data = try await authorized(path: "/auth/me", method: "GET")
        let me = try decode(CloudMeResponse.self, from: data)
        defaults.set(me.email, forKey: CloudSyncConfig.emailKey)
        defaults.set(me.emailVerified, forKey: CloudSyncConfig.verifiedKey)
        return me
    }

    func resendVerification() async throws {
        _ = try await authorized(path: "/auth/email/verify/resend",
                                 method: "POST")
    }

    func requestPasswordReset(email: String) async throws {
        let mail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CloudSyncConfig.isValidEmail(mail) else {
            throw CloudSyncError.invalidEmail
        }
        _ = try await perform(try makeRequest(
            path: "/auth/password/reset/request", method: "POST",
            body: ["email": mail]))
    }

    func confirmPasswordReset(token: String,
                              newPassword: String) async throws {
        guard CloudSyncConfig.isValidPassword(newPassword) else {
            throw CloudSyncError.invalidPassword
        }
        _ = try await perform(try makeRequest(
            path: "/auth/password/reset/confirm", method: "POST",
            body: ["token": token, "new_password": newPassword]))
        // 服务端吊销全部 refresh：本地会话一并清，要求重新登录
        clearLocalSession()
    }

    /// 删除账户（立即级联删服务端数据）；本机历史/记忆/设置保留。
    func deleteAccount() async throws {
        _ = try await authorized(path: "/account", method: "DELETE",
                                 body: ["confirm": true])
        clearLocalSession()
        defaults.removeObject(forKey: CloudSyncConfig.emailKey)
        defaults.set(false, forKey: CloudSyncConfig.enabledKey)
    }

    func syncState() async throws -> CloudSyncState {
        let data = try await authorized(path: "/sync/state", method: "GET")
        return try decode(CloudSyncState.self, from: data)
    }

    // MARK: 设置 / 历史接口

    func pullSettings() async throws -> [CloudSettingItem] {
        let data = try await authorized(path: "/settings", method: "GET")
        struct Resp: Decodable { var items: [CloudSettingItem] }
        return try decode(Resp.self, from: data).items
    }

    func pushSettings(_ items: [CloudSettingItem]) async throws {
        guard !items.isEmpty else { return }
        let now = ISO8601DateFormatter().string(from: Date())
        let payload: [[String: Any]] = items.map { item in
            ["setting_key": item.settingKey,
             "setting_value": Self.jsonObject(item.settingValue),
             "client_updated_at": now]
        }
        _ = try await authorized(path: "/settings", method: "PUT",
                                 body: ["items": payload])
    }

    static func jsonObject(_ v: CloudJSONValue) -> Any {
        switch v {
        case .bool(let b): return b
        case .number(let n): return n
        case .string(let s): return s
        case .null: return NSNull()
        }
    }

    func pushHistory(_ items: [CloudHistoryItem]) async throws {
        // openapi 单批上限 100
        for chunk in stride(from: 0, to: items.count, by: 100) {
            let slice = Array(items[chunk..<min(chunk + 100, items.count)])
            let payload: [[String: Any]] = slice.map { item in
                var d: [String: Any] = [
                    "id": item.id,
                    "source_text": item.sourceText,
                    "translated_text": item.translatedText,
                    "source_lang": item.sourceLang,
                    "target_lang": item.targetLang,
                    "client_created_at": item.clientCreatedAt
                        ?? ISO8601DateFormatter().string(from: Date()),
                    "device_id": item.deviceID,
                ]
                if let ctx = item.appContext { d["app_context"] = ctx }
                return d
            }
            _ = try await authorized(path: "/history/batch", method: "POST",
                                     body: ["items": payload])
        }
    }

    func pullHistory(cursor: String?) async throws
        -> (items: [CloudHistoryItem], nextCursor: String?, hasMore: Bool) {
        var query = [URLQueryItem(name: "limit", value: "100")]
        if let cursor, !cursor.isEmpty {
            query.append(URLQueryItem(name: "cursor", value: cursor))
        }
        let data = try await authorized(path: "/history", method: "GET",
                                        query: query)
        struct Resp: Decodable {
            var items: [CloudHistoryItem]
            var nextCursor: String?
            var hasMore: Bool
            enum CodingKeys: String, CodingKey {
                case items, nextCursor = "next_cursor", hasMore = "has_more"
            }
        }
        let resp = try decode(Resp.self, from: data)
        return (resp.items, resp.nextCursor, resp.hasMore)
    }

    func deleteHistory(id: String) async throws {
        _ = try await authorized(path: "/history/\(id)", method: "DELETE")
    }

    // MARK: 手动同步（设置 + 历史；失败不改本地）

    struct SyncReport: Equatable {
        var settingsPulled: Int
        var settingsPushed: Int
        var historyPulled: Int
        var historyPushed: Int
        var historyDeleted: Int
        var text: String {
            "同步完成：设置拉取 \(settingsPulled) 项、推送 \(settingsPushed) 项；"
                + "历史拉取 \(historyPulled) 条、推送 \(historyPushed) 条"
                + (historyDeleted > 0 ? "、同步删除 \(historyDeleted) 条" : "")
                + "。"
        }
    }

    /// 同步一轮。顺序：先拉设置（服务端 LWW 为准，允许清单外/机密键一律
    /// 忽略，clipboardWatch 不自动开启）→ 推合并后设置 → 本地已删的
    /// 已同步历史发 tombstone → 推本地历史 → 增量拉历史合并。
    /// 任一步失败即抛错；历史合并结果只在全部拉取成功后经 applyHistory
    /// 一次性落本地，离线时本地零改动。
    func syncNow(localHistory: [HistoryRecord],
                 applyHistory: ([HistoryRecord]) -> Void) async throws
        -> SyncReport {
        guard syncEnabled else {
            throw CloudSyncError.http(
                status: 0, code: "sync_disabled",
                message: "云同步开关未开启", retryable: false,
                retryAfter: nil)
        }
        guard isLoggedIn else { throw CloudSyncError.notLoggedIn }
        guard isConfigured else { throw CloudSyncError.notConfigured }

        // 设置：拉取应用（fail-closed 允许清单，与本地备份同一清单）
        let remoteSettings = try await pullSettings()
        let applied = Self.applyRemoteSettings(remoteSettings,
                                               to: defaults)
        let localSettings = Self.localSettingsItems(from: defaults)
        try await pushSettings(localSettings)

        // 历史：本地删除传播（此前已同步、现在本地没有的 id）
        let syncedIDs = Set(defaults.stringArray(
            forKey: CloudSyncConfig.syncedIDsKey) ?? [])
        let localIDs = Set(localHistory.map { $0.id.uuidString.lowercased() })
        var deleted = 0
        for id in syncedIDs.subtracting(localIDs) {
            try await deleteHistory(id: id)
            deleted += 1
        }

        // 历史：推送本地（context_text 不存在于本地模型，天然不上传）
        let device = CloudSyncConfig.deviceID(defaults: defaults)
        let fmt = ISO8601DateFormatter()
        let pushItems = localHistory.map { rec in
            CloudHistoryItem(
                id: rec.id.uuidString.lowercased(),
                sourceText: rec.source, translatedText: rec.translation,
                sourceLang: rec.sourceLang, targetLang: rec.targetLang,
                appContext: nil, createdAt: nil,
                clientCreatedAt: fmt.string(from: rec.date),
                deviceID: device, deletedAt: nil)
        }
        try await pushHistory(pushItems)

        // 历史：增量拉取全部分页后一次性合并
        var cursor = defaults.string(forKey: CloudSyncConfig.cursorKey)
        var remote: [CloudHistoryItem] = []
        while true {
            let page = try await pullHistory(cursor: cursor)
            remote.append(contentsOf: page.items)
            cursor = page.nextCursor
            if !page.hasMore { break }
        }
        let merged = Self.mergeHistory(local: localHistory, remote: remote)
        applyHistory(merged)
        if let cursor {
            defaults.set(cursor, forKey: CloudSyncConfig.cursorKey)
        }
        defaults.set(Array(Set(merged.map {
            $0.id.uuidString.lowercased() })).sorted(),
                     forKey: CloudSyncConfig.syncedIDsKey)
        defaults.set(Date(), forKey: CloudSyncConfig.lastSyncKey)
        return SyncReport(settingsPulled: applied,
                          settingsPushed: localSettings.count,
                          historyPulled: remote.count,
                          historyPushed: pushItems.count,
                          historyDeleted: deleted)
    }

    // MARK: 设置转换（与 BackupSettings 允许清单共用，机密永不上传）

    static func localSettingsItems(from defaults: UserDefaults)
        -> [CloudSettingItem] {
        let (values, _) = BackupSettings.collect(from: defaults)
        return values.keys.sorted().compactMap { name in
            guard let entry = values[name], let v = entry["value"] else {
                return nil
            }
            let value: CloudJSONValue
            if let b = v as? Bool { value = .bool(b) }
            else if let s = v as? String { value = .string(s) }
            else if let n = v as? NSNumber { value = .number(n.doubleValue) }
            else { return nil }
            return CloudSettingItem(settingKey: name, settingValue: value,
                                    updatedAt: nil, serverUpdatedAt: nil,
                                    clientUpdatedAt: nil)
        }
    }

    /// 应用远端设置：转回备份格式走同一 validate（机密键/清单外/非法枚举
    /// 全部挡下）；clipboardWatch=true 不自动开启监听（与合并导入同口径）。
    @discardableResult
    static func applyRemoteSettings(_ items: [CloudSettingItem],
                                    to defaults: UserDefaults) -> Int {
        var dict: [String: Any] = [:]
        let byName = Dictionary(
            uniqueKeysWithValues: BackupSettings.allowlist.map {
                ($0.name, $0) })
        for item in items {
            guard let spec = byName[item.settingKey] else { continue }
            let raw: Any
            switch item.settingValue {
            case .bool(let b): raw = b
            case .string(let s): raw = s
            case .number(let n): raw = n
            case .null: continue
            }
            dict[item.settingKey] = ["type": spec.type, "value": raw]
        }
        guard let (validated, _) = try? BackupSettings.validate(dict) else {
            return 0
        }
        var applied = 0
        for (name, entry) in validated {
            guard let value = entry["value"] else { continue }
            if name == "clipboardWatch", (value as? Bool) == true,
               defaults.object(forKey: name) == nil {
                continue // 不因同步自动开启剪贴板监听
            }
            defaults.set(value, forKey: name)
            applied += 1
        }
        return applied
    }

    // MARK: 历史合并（纯函数，单测覆盖）

    /// 按 id 并集；tombstone（deleted_at 非空）删除本地同 id；
    /// 同 id 以远端文本为准、收藏取或、次数取大；同原文不同 id 保留较新；
    /// 上限与 HistoryStore 一致，收藏全保留。
    static func mergeHistory(local: [HistoryRecord],
                             remote: [CloudHistoryItem]) -> [HistoryRecord] {
        var byID: [String: HistoryRecord] = [:]
        for rec in local { byID[rec.id.uuidString.lowercased()] = rec }
        let fmt = ISO8601DateFormatter()
        for item in remote {
            let key = item.id.lowercased()
            if item.deletedAt != nil {
                byID.removeValue(forKey: key)
                continue
            }
            let date = item.createdAt.flatMap { fmt.date(from: $0) }
                ?? item.clientCreatedAt.flatMap { fmt.date(from: $0) }
                ?? Date()
            if var existing = byID[key] {
                existing.source = item.sourceText
                existing.translation = item.translatedText
                existing.sourceLang = item.sourceLang
                existing.targetLang = item.targetLang
                if date > existing.date { existing.date = date }
                byID[key] = existing
            } else if let uuid = UUID(uuidString: item.id) {
                var rec = HistoryRecord(
                    source: item.sourceText,
                    translation: item.translatedText, engine: "cloud",
                    sourceLang: item.sourceLang,
                    targetLang: item.targetLang)
                rec.id = uuid
                rec.date = date
                byID[key] = rec
            }
        }
        // 同原文去重保留较新（与 HistoryStore.add 同口径），收藏取或
        var bySource: [String: HistoryRecord] = [:]
        for rec in byID.values {
            if var kept = bySource[rec.source] {
                let fav = kept.favorite || rec.favorite
                let count = max(kept.count, rec.count)
                if rec.date > kept.date { kept = rec }
                kept.favorite = fav
                kept.count = count
                bySource[rec.source] = kept
            } else {
                bySource[rec.source] = rec
            }
        }
        var merged = bySource.values.sorted { $0.date > $1.date }
        if merged.count > HistoryStore.maxRecords {
            let favorites = merged.filter(\.favorite)
            let rest = merged.filter { !$0.favorite }
            let keep = max(0, HistoryStore.maxRecords - favorites.count)
            merged = (favorites + Array(rest.prefix(keep)))
                .sorted { $0.date > $1.date }
        }
        return merged
    }
}
