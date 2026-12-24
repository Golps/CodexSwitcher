import Foundation

// The test executable excludes CodexApp.swift. Outside `prompts`, which turns
// the mock on, any attempt to look at or control a desktop app is a failure.
@MainActor
enum CodexApp {
    static var mocked = false
    static var running = false, sessions = false
    static var quits = 0, launches = 0
    static let name = "ChatGPT"
    static var isRunning: Bool { precondition(mocked, "Unexpected process lookup"); return running }
    static var sessionsRunning: Bool { precondition(mocked, "Unexpected session lookup"); return sessions }
    static func quit() async throws {
        precondition(mocked, "Unexpected quit")
        quits += 1
        running = false
    }
    static func relaunch() async {
        precondition(mocked, "Unexpected relaunch")
        launches += 1
        running = true
    }
}

@main
@MainActor
struct AccountRegression {
    enum FixtureError: Error { case denied }

    static func expectFailure(_ action: () throws -> Void) {
        do { try action(); fatalError("Expected failure") } catch {}
    }

    static func login(_ name: String, _ revision: Int) throws -> Data {
        let payload = try JSONSerialization.data(withJSONObject: ["sub": name]).base64URL
        return try JSONSerialization.data(withJSONObject: [
            "tokens": ["account_id": "demo", "id_token": "demo.\(payload).demo",
                       "access_token": "fixture-\(revision)", "refresh_token": "fixture-\(revision)"]
        ], options: .sortedKeys)
    }

    static func main() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: home) }

        var vault: Data?
        var denied = false
        func openStore() throws -> AccountStore {
            try AccountStore(home: home, read: { vault }, write: {
                if denied { throw FixtureError.denied }
                vault = $0
            })
        }

        let store = try openStore()
        let a1 = try login("A", 1), a2 = try login("A", 2), b = try login("B", 1)
        let first = try store.add(authData: a1)
        let second = try store.add(authData: b)
        let auth = store.activeAuthURL
        let config = CodexConfig.url(codexHome: home)
        try a2.write(to: auth)
        denied = true
        expectFailure { try store.activate(second.key) }
        let unchanged = try Data(contentsOf: auth)
        precondition(unchanged == a2 && store.authForUsage(first.key, current: nil) == a1)
        denied = false
        try store.activate(second.key)
        let reopened = try openStore()
        let current = try reopened.syncCurrent()
        precondition(current?.identity.key == second.key && current?.data == b)
        precondition(reopened.authForUsage(first.key, current: current) == a2)
        let mode = try fm.attributesOfItem(atPath: auth.path)[.posixPermissions] as? NSNumber
        precondition(mode?.intValue == 0o600)
        expectFailure { try reopened.remove(second.key) }
        expectFailure { try reopened.saveRefreshed(a1, for: first.key, replacing: a1) }
        expectFailure { try reopened.saveRefreshed(b, for: first.key, replacing: a2) }
        var legacy = try JSONSerialization.jsonObject(with: vault!) as! [String: Any]
        legacy["previousAuth"] = a2.base64EncodedString()
        vault = try JSONSerialization.data(withJSONObject: legacy)
        let migrated = try openStore()
        denied = true
        expectFailure { try migrated.remove(first.key) }
        precondition(migrated.accounts.count == 2)
        denied = false
        try migrated.remove(first.key)
        let saved = try JSONSerialization.jsonObject(with: vault!) as! [String: Any]
        precondition(saved["previousAuth"] == nil && migrated.accounts == [second])
        precondition(!String(decoding: vault!, as: UTF8.self).contains(a2.base64EncodedString()))

        try Data("incomplete".utf8).write(to: auth)
        expectFailure { try store.activate(second.key) }
        let damaged = try Data(contentsOf: auth)
        precondition(damaged == Data("incomplete".utf8))
        try a2.write(to: auth)
        try controls(store, second, config)
        let third = try login("C", 1)
        try await interactions(store, second, config, third)
        try await usage(a1, a2)
        callbacks()
        try update(home)
        processes()
        try linkedSessions(home.appendingPathComponent("linked"))
        try await prompts(home.appendingPathComponent("prompts"))
        print("PASS: switching, storage, removal, cancellation, usage, callbacks and update recovery, prompts, linked sessions")
    }

    static func controls(_ store: AccountStore, _ account: Account, _ config: URL) throws {
        let text = "\"cli_auth_credentials_store\" = \"keyring\"\n[profile]\nname = 'test'\n"
        try text.write(to: config, atomically: true, encoding: .utf8)
        expectFailure { try store.activate(account.key) }
        try CodexConfig.useFileStore(codexHome: store.codexHome)
        try CodexConfig.requireFileStore(codexHome: store.codexHome)
        let modified = try String(contentsOf: config, encoding: .utf8)
        precondition(modified.contains("[profile]\nname = 'test'"))
    }

    static func interactions(_ store: AccountStore, _ target: Account, _ config: URL, _ data: Data) async throws {
        var resumeUsage: CheckedContinuation<Void, Never>?
        let waiting = Task<Void, Never> { await withCheckedContinuation { resumeUsage = $0 } }
        let model = try AppModel(testStore: store, waitingFor: waiting, defaults: scratchDefaults())
        let first = Task { await model.switchTo(target) }
        while model.busy == nil || resumeUsage == nil { await Task.yield() }
        let duplicate = Task { await model.switchTo(target) }
        await duplicate.value
        precondition(model.busy != nil)
        try "cli_auth_credentials_store = 'keyring'".write(to: config, atomically: true, encoding: .utf8)
        resumeUsage?.resume()
        await first.value
        precondition(!model.usesFileStore && model.busy == nil)
        await model.switchTo(target)

        var finish: CheckedContinuation<Data, Never>?
        let attempt = Task {
            await model.completeSignIn { await withCheckedContinuation { finish = $0 } }
        }
        while finish == nil { await Task.yield() }
        let before = store.accounts
        model.cancelSignIn()
        finish?.resume(returning: data)
        await attempt.value
        precondition(!model.signingIn && before == store.accounts && model.errorMessage == nil)
    }

    static func usage(_ original: Data, _ fresh: Data) async throws {
        for status in [503, 200, 0] {
            var committed: Data?
            do {
                _ = try await UsageClient.fetch(auth: original, mayRefresh: true, send: { tokens in
                    if tokens["access_token"] as? String == "fixture-1" { return (401, Data()) }
                    if status == 0 { throw URLError(.timedOut) }
                    return (status, Data("invalid".utf8))
                }, rotate: { _ in fresh }, persist: { committed = $0 })
                fatalError("Expected retry failure")
            } catch { precondition(committed == fresh) }
        }
        do {
            _ = try await UsageClient.fetch(auth: original, mayRefresh: true, send: { _ in (401, Data()) },
                                             rotate: { _ in fresh }, persist: { _ in throw FixtureError.denied })
            fatalError("Expected write failure")
        } catch FixtureError.denied {}
        let reading = Usage(windows: [], limitReached: false)
        let record = UsageState.loaded(reading, checkedAt: .distantPast)
        precondition(record.failed(URLError(.timedOut)) == .loaded(reading, checkedAt: .distantPast, stale: true))
        precondition(record.failed(UsageError.signedOut) == .expired)

        // A block isn't an expired login, and must never trigger a refresh.
        do {
            _ = try await UsageClient.fetch(auth: original, mayRefresh: true, send: { _ in (403, Data()) },
                                             rotate: { _ in fatalError("Unexpected refresh") }, persist: { _ in })
            fatalError("Expected a failure")
        } catch UsageError.unavailable {}
        let reused = Data(#"{"error":{"code":"refresh_token_reused"}}"#.utf8)
        let invalid = Data(#"{"error":"invalid_grant"}"#.utf8)
        precondition(UsageClient.refreshRejected(401, Data()) && UsageClient.refreshRejected(400, reused))
        precondition(UsageClient.refreshRejected(400, invalid) && !UsageClient.refreshRejected(403, Data("<html>".utf8)))
        precondition(!UsageClient.refreshRejected(400, Data()) && !UsageClient.refreshRejected(503, invalid))

        // 0% used is only "not started" while the whole window is still ahead.
        for (used, left, started) in [(0, 18_000, false), (0, 9_000, true), (0, 0, false), (40, 9_000, true)] {
            let body = try JSONSerialization.data(withJSONObject: ["rate_limit": ["primary_window": [
                "used_percent": used, "limit_window_seconds": 18_000, "reset_after_seconds": left,
                "reset_at": Date().timeIntervalSince1970 + Double(left),
            ]]])
            let value = try await UsageClient.fetch(auth: original, mayRefresh: false, send: { _ in (200, body) },
                                                    persist: { _ in })
            precondition(value.windows.first?.started == started)
        }
    }

    static func scratchDefaults() -> UserDefaults {
        let name = "codex-switcher-tests"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    static func processes() {
        let table = """
            1     0 launchd          /sbin/launchd
          100     1 ChatGPT          /Applications/ChatGPT.app/Contents/MacOS/ChatGPT
          101   100 codex            /Applications/ChatGPT.app/Contents/Resources/codex app-server
          102   100 ChatGPT Helper   /Applications/ChatGPT.app/Contents/Helper --type=utility
          103   102 codex            codex app-server
          200     1 zsh              -zsh
          201   200 codex            codex resume
          300     1 codex            /opt/codex/bin/codex app-server --listen unix:// --managed-daemon
          301     1 codex            /opt/codex/bin/codex app-server daemon pid-update-loop
        """
        let open = CodexProcesses(table: table, appPIDs: [100])
        precondition(open.helpers == [101, 103] && open.sessions == [201])
        precondition(CodexProcesses(table: "", appPIDs: []).sessions.isEmpty)
    }

    /// Codex's own second login: `other_sessions` in auth.json.
    static func linkedSessions(_ home: URL) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        func stamped(_ name: String, _ revision: Int, others: [Data] = []) throws -> Data {
            var root = try JSONSerialization.jsonObject(with: login(name, revision)) as! [String: Any]
            root["last_refresh"] = "2026-12-0\(revision)T00:00:00.123456Z"
            root["kept"] = name
            if !others.isEmpty { root["other_sessions"] = try others.map { try JSONSerialization.jsonObject(with: $0) } }
            return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        }
        var vault: Data?
        let store = try AccountStore(home: home, read: { vault }, write: { vault = $0 })
        let a = try store.add(authData: stamped("A", 1)), b = try store.add(authData: stamped("B", 1))
        let c = try store.add(authData: stamped("C", 1))
        func expect(_ actual: Data?, _ wanted: Data) throws { precondition(actual == wanted) }
        func write(_ data: Data) throws { try data.write(to: store.activeAuthURL) }
        func file() throws -> (active: String, others: [String]) {
            let data = try Data(contentsOf: store.activeAuthURL)
            return (AuthFile.refreshToken(data)!, AuthFile.otherSessions(in: data).map { AuthFile.refreshToken($0)! })
        }
        // Codex holds a newer B: take it, keep it out of A, and leave refreshing it to Codex.
        try write(stamped("A", 2, others: [stamped("B", 3)]))
        let current = try store.syncCurrent()
        try expect(store.authForUsage(a.key, current: nil), stamped("A", 2))
        try expect(store.authForUsage(b.key, current: nil), stamped("B", 3))
        precondition(store.codexHolds(b.key, current: current) && !store.codexHolds(c.key, current: current))
        // Switching to the login Codex already holds swaps the two.
        try store.activate(b.key)
        var now = try file()
        precondition(now.active == "fixture-3" && now.others == ["fixture-2"])
        // Any other account replaces the active one and leaves the second alone.
        try store.activate(c.key)
        now = try file()
        precondition(now.active == "fixture-1" && now.others == ["fixture-2"])
        // An older copy held by Codex never replaces a newer saved login.
        try write(stamped("C", 1, others: [stamped("A", 1)]))
        try store.syncCurrent()
        try expect(store.authForUsage(a.key, current: nil), stamped("A", 2))
        // Without a second login the saved bytes are written untouched.
        try write(stamped("C", 1))
        try store.activate(b.key)
        try expect(Data(contentsOf: store.activeAuthURL), stamped("B", 3))
        precondition(store.accounts.count == 3)
    }

    static func prompts(_ home: URL) async throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        var vault: Data?
        let store = try AccountStore(home: home, read: { vault }, write: { vault = $0 })
        let first = try store.add(authData: login("A", 1)), second = try store.add(authData: login("B", 1))
        try store.activate(first.key)
        let defaults = scratchDefaults()
        // A finished task, so every usage refresh the model tries is skipped: no network.
        let model = try AppModel(testStore: store, waitingFor: Task {}, defaults: defaults)
        CodexApp.mocked = true
        defer { CodexApp.mocked = false }

        // Cancel comes before anything is touched.
        CodexApp.running = true
        var asked = 0
        model.askToSwitch = { prompt in
            asked += 1
            precondition(CodexApp.quits == 0 && prompt.detail.contains("force-quit"))
            return (false, true)
        }
        await model.switchTo(second)
        precondition(asked == 1 && CodexApp.quits == 0 && CodexApp.running && model.asksBeforeSwitching)
        precondition(model.currentKey == first.key && model.busy == nil)

        // "Don't ask again" sticks, and the next switch goes straight through.
        model.askToSwitch = { _ in asked += 1; return (true, true) }
        await model.switchTo(second)
        precondition(asked == 2 && CodexApp.quits == 1 && CodexApp.launches == 1 && model.currentKey == second.key)
        precondition(!model.asksBeforeSwitching)
        let reopened = try AppModel(testStore: store, waitingFor: Task {}, defaults: defaults)
        precondition(!reopened.asksBeforeSwitching)
        CodexApp.sessions = true
        await model.switchTo(first)
        precondition(asked == 2 && CodexApp.quits == 2 && model.currentKey == first.key)

        // With nothing to interrupt there is nothing to ask.
        model.setAsksBeforeSwitching(true)
        CodexApp.running = false
        CodexApp.sessions = false
        await model.switchTo(second)
        precondition(asked == 2 && CodexApp.quits == 2 && CodexApp.launches == 2)

        // Signing in again updates that account in place, and only that account.
        try store.rename(first.key, to: "Personal")
        let renewed = try login("A", 2)
        await model.completeSignIn(for: first) { renewed }
        precondition(model.errorMessage == nil && store.authForUsage(first.key, current: nil) == renewed)
        precondition(store.accounts.map(\.label) == ["Personal", second.label])
        let stranger = try login("C", 1)
        await model.completeSignIn(for: first) { stranger }
        precondition(model.errorMessage != nil && store.accounts.count == 2)
    }

    static func callbacks() {
        let request = "GET /auth/callback?state=demo&code=fixture HTTP/1.1"
        precondition(WebSignIn.requestLine(Data(request.utf8)) == nil)
        precondition(WebSignIn.requestLine(Data((request + "\r\n").utf8)) == request)
        precondition(WebSignIn.callback(request, expected: "demo") == .accepted("fixture"))
        precondition(WebSignIn.callback(request, expected: "dem") == .invalid)
        let declined = "GET /auth/callback?state=demo&error=cancel HTTP/1.1"
        precondition(WebSignIn.callback(declined, expected: "different") == .invalid)
        precondition(WebSignIn.callback(declined, expected: "demo") == .rejected)
    }

    static func update(_ home: URL) throws {
        precondition(Updater.validVersion("1.0.10") && !Updater.validVersion("1..0"))
        let current = home.appendingPathComponent("current.app")
        let staged = home.appendingPathComponent("staged.app")
        let backup = home.appendingPathComponent("backup.app")
        let old = Data("previous".utf8)
        try old.write(to: current)
        func trash(_ url: URL) throws -> URL {
            try FileManager.default.moveItem(at: url, to: backup)
            return backup
        }
        expectFailure { try Updater.replace(current: current, staged: staged, trash: trash, launch: {}) }
        let restored = try Data(contentsOf: current)
        precondition(restored == old)
        try Data("next".utf8).write(to: staged)
        expectFailure { try Updater.validate(staged, current: current, version: "1.1") }
        expectFailure {
            try Updater.replace(current: current, staged: staged, trash: trash, launch: { throw FixtureError.denied })
        }
        let recovered = try Data(contentsOf: current)
        precondition(recovered == old)
        try Updater.replace(current: current, staged: staged, trash: trash, launch: {})
        let installed = try Data(contentsOf: current)
        precondition(installed == Data("next".utf8))
    }
}
