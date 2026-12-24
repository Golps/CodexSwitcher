import CryptoKit
import Foundation

/// Who a Codex `auth.json` belongs to, read from its ChatGPT ID token.
struct AuthIdentity {
    /// Stable id for the login: a hash of the workspace id and the user id.
    let key: String
    let email: String
    let plan: String
}

enum AuthFileError: LocalizedError {
    case notChatGPT
    case missingTokens
    case badIDToken

    var errorDescription: String? {
        switch self {
        case .notChatGPT: return "This Codex login isn't a ChatGPT sign-in (it may be an API key)."
        case .missingTokens: return "This Codex login is missing its ChatGPT tokens. Sign in again."
        case .badIDToken: return "This Codex login has an unreadable ID token. Sign in again."
        }
    }
}

enum AuthFile {
    static func identity(of data: Data) throws -> AuthIdentity {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AuthFileError.missingTokens
        }
        if let mode = root["auth_mode"] as? String, mode.lowercased() != "chatgpt" {
            throw AuthFileError.notChatGPT
        }
        guard let tokens = root["tokens"] as? [String: Any],
              let accountID = tokens["account_id"] as? String, !accountID.isEmpty,
              let idToken = tokens["id_token"] as? String,
              let refresh = tokens["refresh_token"] as? String, !refresh.isEmpty
        else { throw AuthFileError.missingTokens }

        let claims = try decodeJWTPayload(idToken)
        guard let subject = claims["sub"] as? String, !subject.isEmpty else { throw AuthFileError.badIDToken }
        let auth = claims["https://api.openai.com/auth"] as? [String: Any]

        let digest = SHA256.hash(data: Data((accountID + "\n" + subject).utf8))
        return AuthIdentity(
            key: digest.map { String(format: "%02x", $0) }.joined(),
            email: claims["email"] as? String ?? "",
            plan: auth?["chatgpt_plan_type"] as? String ?? ""
        )
    }

    // MARK: Codex's own saved accounts

    // Codex can keep a second signed-in account in the same file, under
    // "other_sessions". Those logins belong to Codex: a switch carries them
    // along, and never stores them as part of the account being saved.
    private static let othersKey = "other_sessions"

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AuthFileError.missingTokens
        }
        return root
    }

    private static func encode(_ root: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    static func otherSessions(in data: Data) -> [Data] {
        let others = (try? object(data))?[othersKey] as? [[String: Any]] ?? []
        return others.compactMap { try? encode($0) }
    }

    /// Just the active login. A file without other sessions is returned unchanged.
    static func withoutOtherSessions(_ data: Data) throws -> Data {
        var root = try object(data)
        guard root.removeValue(forKey: othersKey) != nil else { return data }
        return try encode(root)
    }

    /// The file to write so `login` becomes active in place of `current`. Codex
    /// keeps one login per user, so switching to an account it already holds
    /// swaps the two instead of listing that account twice.
    static func activating(_ login: Data, replacing current: Data?) throws -> Data {
        let login = try withoutOtherSessions(login)
        guard let current, var outgoing = try? object(current),
              let others = outgoing.removeValue(forKey: othersKey) as? [[String: Any]], !others.isEmpty
        else { return login }
        var next = try object(login)
        let user = userID(next)
        var kept = others.filter { userID($0) != user }
        if kept.count < others.count, userID(outgoing) != user { kept.append(outgoing) }
        guard !kept.isEmpty else { return login }
        next[othersKey] = kept
        return try encode(next)
    }

    static func refreshToken(_ data: Data) -> String? {
        ((try? object(data))?["tokens"] as? [String: Any])?["refresh_token"] as? String
    }

    /// Whether `a` was refreshed after `b`. Both are UTC timestamps, so the
    /// part up to whole seconds sorts as text whatever fraction follows it.
    static func isNewer(_ a: Data, than b: Data) -> Bool {
        func stamp(_ data: Data) -> String {
            String(((try? object(data))?["last_refresh"] as? String ?? "").prefix(19))
        }
        return stamp(a) > stamp(b)
    }

    private static func userID(_ root: [String: Any]) -> String? {
        guard let token = (root["tokens"] as? [String: Any])?["id_token"] as? String,
              let claims = try? decodeJWTPayload(token) else { return nil }
        let auth = claims["https://api.openai.com/auth"] as? [String: Any]
        return auth?["chatgpt_user_id"] as? String ?? claims["sub"] as? String
    }

    /// The ChatGPT workspace (account) id inside an ID token.
    static func workspaceID(fromIDToken jwt: String) -> String? {
        let auth = (try? decodeJWTPayload(jwt))?["https://api.openai.com/auth"] as? [String: Any]
        return auth?["chatgpt_account_id"] as? String
    }

    private static func decodeJWTPayload(_ jwt: String) throws -> [String: Any] {
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { throw AuthFileError.badIDToken }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw AuthFileError.badIDToken }
        return object
    }
}
