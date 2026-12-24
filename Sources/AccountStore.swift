import Foundation
import Security

struct Account: Codable, Identifiable, Equatable {
    let key: String
    var label: String
    var email: String
    var plan: String
    var id: String { key }
}

/// Saved logins live in one item in your login Keychain ("Codex Switcher" /
/// "accounts"), so they're encrypted at rest and locked with your Mac.
/// The only plain file involved is ~/.codex/auth.json, which Codex itself needs.
final class AccountStore {
    let codexHome: URL
    var activeAuthURL: URL { codexHome.appendingPathComponent("auth.json") }
    var accounts: [Account] { vault.accounts.map(\.account) }

    private struct Saved: Codable {
        var account: Account
        var auth: Data
    }
    private struct Vault: Codable {
        var accounts: [Saved] = []
    }
    private var vault = Vault()
    private let readVault: () throws -> Data?
    private let writeVault: (Data) throws -> Void

    convenience init() throws {
        let custom = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? ""
        let home = custom.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
                                  : URL(fileURLWithPath: custom)
        try self.init(home: home, read: { try Keychain.read() }, write: { try Keychain.write($0) })
    }

    init(home: URL, read: @escaping () throws -> Data?, write: @escaping (Data) throws -> Void) throws {
        codexHome = home
        readVault = read
        writeVault = write
        // Decoding ignores the obsolete previousAuth backup. The next write drops it.
        if let data = try read() { vault = try JSONDecoder().decode(Vault.self, from: data) }
    }

    // MARK: Current login

    struct Login {
        let identity: AuthIdentity
        /// The whole file, which can also hold other logins Codex saved.
        let data: Data
    }

    func currentLogin() throws -> Login? {
        let data: Data
        do { data = try Data(contentsOf: activeAuthURL) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        return Login(identity: try AuthFile.identity(of: data), data: data)
    }

    @discardableResult
    func syncCurrent() throws -> Login? {
        guard let login = try currentLogin() else { return nil }
        try save(authData: AuthFile.withoutOtherSessions(login.data), identity: login.identity)
        // Codex may have refreshed a saved account while it held it.
        for other in AuthFile.otherSessions(in: login.data) {
            guard let identity = try? AuthFile.identity(of: other), identity.key != login.identity.key,
                  let saved = vault.accounts.first(where: { $0.account.key == identity.key }),
                  AuthFile.isNewer(other, than: saved.auth) else { continue }
            try save(authData: other, identity: identity)
        }
        return login
    }

    /// Never overwrite an unreadable or unsupported login. Persist any rotation
    /// that happened while Codex was closing before replacing the file.
    func activate(_ key: String) throws {
        try CodexConfig.requireFileStore(codexHome: codexHome)
        let outgoing = try syncCurrent()
        guard let saved = vault.accounts.first(where: { $0.account.key == key }),
              try AuthFile.identity(of: saved.auth).key == key else { throw StoreError.changed }
        if let outgoing {
            if outgoing.identity.key == key { return }
            let expected = try AuthFile.withoutOtherSessions(outgoing.data)
            guard let data = try readVault(),
                  try JSONDecoder().decode(Vault.self, from: data).accounts.contains(where: {
                      $0.account.key == outgoing.identity.key && $0.auth == expected
                  }) else { throw StoreError.notSaved }
        }
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let next = try AuthFile.activating(saved.auth, replacing: outgoing?.data)
        guard try currentLogin()?.data == outgoing?.data else { throw StoreError.changed }
        try Self.writePrivate(next, to: activeAuthURL)
    }

    /// Refresh tokens work once. When Codex holds the same login as one of its
    /// other sessions, only Codex may refresh it, or its copy stops working.
    func codexHolds(_ key: String, current: Login?) -> Bool {
        guard let current, let saved = vault.accounts.first(where: { $0.account.key == key }),
              let token = AuthFile.refreshToken(saved.auth) else { return false }
        return AuthFile.otherSessions(in: current.data).contains { AuthFile.refreshToken($0) == token }
    }

    func authForUsage(_ key: String, current: Login?) -> Data? {
        if current?.identity.key == key { return current?.data }
        return vault.accounts.first(where: { $0.account.key == key })?.auth
    }

    func saveRefreshed(_ auth: Data, for key: String, replacing original: Data) throws {
        guard try AuthFile.identity(of: auth).key == key,
              let index = vault.accounts.firstIndex(where: { $0.account.key == key }),
              vault.accounts[index].auth == original,
              try currentLogin()?.identity.key != key else { throw StoreError.changed }
        var updated = vault
        updated.accounts[index].auth = auth
        try persist(updated)
    }

    // MARK: Editing

    @discardableResult
    func add(authData: Data) throws -> Account {
        try save(authData: authData, identity: try AuthFile.identity(of: authData))
    }

    func rename(_ key: String, to label: String) throws {
        guard let index = vault.accounts.firstIndex(where: { $0.account.key == key }) else { return }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        var updated = vault
        updated.accounts[index].account.label = trimmed.isEmpty ? vault.accounts[index].account.email : trimmed
        try persist(updated)
    }

    func remove(_ key: String) throws {
        guard try currentLogin()?.identity.key != key else { throw StoreError.changed }
        var updated = vault
        updated.accounts.removeAll { $0.account.key == key }
        try persist(updated)
    }

    // MARK: Private

    @discardableResult
    private func save(authData: Data, identity: AuthIdentity) throws -> Account {
        if let index = vault.accounts.firstIndex(where: { $0.account.key == identity.key }) {
            var saved = vault.accounts[index]
            saved.auth = authData
            if !identity.email.isEmpty { saved.account.email = identity.email }
            if !identity.plan.isEmpty { saved.account.plan = identity.plan }
            if saved.auth != vault.accounts[index].auth || saved.account != vault.accounts[index].account {
                var updated = vault
                updated.accounts[index] = saved
                try persist(updated)
            }
            return saved.account
        }
        let label = identity.email.isEmpty ? "Account \(vault.accounts.count + 1)" : identity.email
        let account = Account(key: identity.key, label: label, email: identity.email, plan: identity.plan)
        var updated = vault
        updated.accounts.append(Saved(account: account, auth: authData))
        try persist(updated)
        return account
    }

    private func persist(_ updated: Vault) throws {
        try writeVault(JSONEncoder().encode(updated))
        vault = updated
    }

    enum StoreError: LocalizedError {
        case changed, notSaved
        var errorDescription: String? {
            switch self {
            case .changed: return "The login changed. Reopen the menu and try again."
            case .notSaved: return "Couldn't verify the saved login. Codex's login file was left unchanged."
            }
        }
    }

    /// Writes a 0600 temp file next to the target, then renames it into place
    /// so Codex never sees a half-written file.
    static func writePrivate(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        if Darwin.rename(temp.path, url.path) != 0 {
            let code = errno
            try? FileManager.default.removeItem(at: temp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                          userInfo: [NSFilePathErrorKey: url.path])
        }
    }
}

/// Generic-password items in the login Keychain, under the service "Codex Switcher".
enum Keychain {
    private static let service = "Codex Switcher"
    /// The name macOS shows in its Keychain prompt and in Keychain Access.
    private static let label = "Codex Switcher saved accounts"

    private static func baseQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func read(_ account: String = "accounts") throws -> Data? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return result as? Data
    }

    /// Whether the item exists. Doesn't read its contents, so macOS doesn't prompt.
    static func exists(_ account: String = "accounts") -> Bool {
        var query = baseQuery(account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    static func write(_ data: Data, _ account: String = "accounts") throws {
        let status = SecItemUpdate(baseQuery(account) as CFDictionary,
                                   [kSecValueData as String: data, kSecAttrLabel as String: label] as CFDictionary)
        if status == errSecItemNotFound {
            var item = baseQuery(account)
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = label
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError(status: added) }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    static func delete(_ account: String) {
        SecItemDelete(baseQuery(account) as CFDictionary)
    }
}

struct KeychainError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        return "Couldn't use the Keychain: \(reason)"
    }
}
