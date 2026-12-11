import Foundation

// The test executable excludes CodexApp.swift. Any attempt to control a real
// desktop app is a test failure, including checks for running processes.
enum CodexApp {
    static var isRunning: Bool { fatalError("Unexpected process lookup") }
    static var otherSessionsRunning: Bool { fatalError("Unexpected session lookup") }
    static func quit() async throws { fatalError("Unexpected quit") }
    static func relaunch() async { fatalError("Unexpected relaunch") }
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
        print("PASS: switching, storage, removal, cancellation, usage, callbacks and update recovery")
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
        let model = try AppModel(testStore: store, waitingFor: waiting)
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
            await model.addAccount { await withCheckedContinuation { finish = $0 } }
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
        precondition(record.failed(UsageError.signedOut) == .unavailable(UsageError.signedOut.localizedDescription))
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
