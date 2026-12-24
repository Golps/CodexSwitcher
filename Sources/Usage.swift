import Foundation

/// How much of its Codex limits an account has used, as Codex's own /status
/// shows it: a short window (usually 5 hours) and a weekly one.
struct Usage: Equatable {
    struct Window: Equatable {
        let percent: Double          // 0–100
        let seconds: Int             // length of the window
        let resetsAt: Date
        /// An unused window's clock only starts with the first Codex message.
        var started = true

        var name: String {
            switch seconds {
            case 0: return "Limit"
            case 604_800: return "Weekly"
            case let s where s % 86_400 == 0: return "\(s / 86_400)-day"
            default: return "\(Int((Double(seconds) / 3600).rounded()))-hour"
            }
        }
    }

    let windows: [Window]
    let limitReached: Bool
}

enum UsageState: Equatable {
    case loading
    case expired
    case unavailable(String)
    case loaded(Usage, checkedAt: Date = Date(), stale: Bool = false)

    func failed(_ error: Error) -> UsageState {
        let reason = error as? UsageError ?? .unavailable
        if case .unavailable = reason, case let .loaded(value, date, _) = self {
            return .loaded(value, checkedAt: date, stale: true)
        }
        if case .signedOut = reason { return .expired }
        return .unavailable(reason.localizedDescription)
    }
}

/// Reads usage from the same ChatGPT endpoint Codex uses.
enum UsageClient {
    private static let url = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    /// No cache at all, so the menu never shows a stored copy of old numbers.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: config)
    }()

    /// Commit any rotated login before the independent usage retry.
    static func fetch(auth: Data, mayRefresh: Bool,
                      send: ([String: Any]) async throws -> (Int, Data) = request,
                      rotate: (Data) async throws -> Data = refresh,
                      persist: @MainActor (Data) throws -> Void) async throws -> Usage {
        let (status, body) = try await send(tokensOf(auth))
        guard status == 401 else { return try parse(status, body) }
        guard mayRefresh else { throw UsageError.needsCodex }
        let fresh = try await rotate(auth)
        try await persist(fresh)
        let (retryStatus, retryBody) = try await send(tokensOf(fresh))
        return try parse(retryStatus, retryBody)
    }

    private static func tokensOf(_ auth: Data) throws -> [String: Any] {
        guard let root = try JSONSerialization.jsonObject(with: auth) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              tokens["access_token"] is String else { throw UsageError.signedOut }
        return tokens
    }

    private static func request(_ tokens: [String: Any]) async throws -> (Int, Data) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(tokens["access_token"] as? String ?? "")", forHTTPHeaderField: "Authorization")
        if let account = tokens["account_id"] as? String { request.setValue(account, forHTTPHeaderField: "ChatGPT-Account-Id") }
        request.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private static func parse(_ status: Int, _ body: Data) throws -> Usage {
        // Only 401 means the login is bad. A 403 can be a network block or a
        // workspace rule, which signing in again wouldn't fix.
        if status == 401 { throw UsageError.signedOut }
        guard status == 200, let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { throw UsageError.unavailable }
        guard root.keys.contains("rate_limit") else { throw UsageError.unavailable }
        let limits = root["rate_limit"] as? [String: Any]
        let windows = try ["primary_window", "secondary_window"].compactMap { key -> Usage.Window? in
            guard let w = limits?[key] as? [String: Any] else { return nil }
            guard let percent = (w["used_percent"] as? NSNumber)?.doubleValue else { throw UsageError.unavailable }
            let seconds = (w["limit_window_seconds"] as? NSNumber)?.intValue ?? 0
            let untilReset = (w["reset_after_seconds"] as? NSNumber)?.doubleValue
            let resetsAt: Date
            if let at = (w["reset_at"] as? NSNumber)?.doubleValue, at > 0 {
                resetsAt = Date(timeIntervalSince1970: at)
            } else if let untilReset, untilReset >= 0 {
                resetsAt = Date().addingTimeInterval(untilReset)
            } else { throw UsageError.unavailable }
            // Usage arrives as a whole percent, so 0 can still be a running window.
            // An unused one always has its full length left.
            let remaining = untilReset ?? resetsAt.timeIntervalSinceNow
            let started = percent > 0 || (remaining > 0 && remaining < Double(seconds) - 60)
            return Usage.Window(percent: min(max(percent, 0), 100), seconds: seconds, resetsAt: resetsAt, started: started)
        }
        return Usage(windows: windows, limitReached: limits?["limit_reached"] as? Bool ?? false)
    }

    /// Whether OpenAI refused the login itself, by the same rules Codex uses.
    /// Anything else (a block, an outage) is worth trying again later.
    static func refreshRejected(_ status: Int, _ body: Data) -> Bool {
        if status == 401 { return true }
        let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let code = ((root?["error"] as? [String: Any])?["code"] ?? root?["error"] ?? root?["code"]) as? String
        switch code?.lowercased() {
        case "refresh_token_expired", "refresh_token_reused", "refresh_token_invalidated": return true
        case "invalid_grant": return status == 400
        default: return false
        }
    }

    /// Same refresh Codex does: trade the refresh token for new tokens.
    private static func refresh(_ auth: Data) async throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: auth) as? [String: Any],
              var tokens = root["tokens"] as? [String: Any],
              let refreshToken = tokens["refresh_token"] as? String else { throw UsageError.signedOut }
        var request = URLRequest(url: URL(string: "\(WebSignIn.issuer)/oauth/token")!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_id": WebSignIn.clientID,
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "scope": "openid profile email",
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        if let status, refreshRejected(status, data) { throw UsageError.signedOut }
        guard status == 200,
              let fresh = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = fresh["access_token"] as? String
        else { throw UsageError.unavailable }
        tokens["access_token"] = access
        if let id = fresh["id_token"] as? String { tokens["id_token"] = id }
        if let refresh = fresh["refresh_token"] as? String { tokens["refresh_token"] = refresh }
        root["tokens"] = tokens
        root["last_refresh"] = ISO8601DateFormatter().string(from: Date())
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }
}

enum UsageError: LocalizedError {
    case signedOut
    case needsCodex
    case unavailable

    var errorDescription: String? {
        switch self {
        case .signedOut: return "Sign-in expired."
        case .needsCodex: return "Use this account in Codex to refresh its usage."
        case .unavailable: return "Usage unavailable right now."
        }
    }
}
