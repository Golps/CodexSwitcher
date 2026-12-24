import AppKit
import Foundation
import ServiceManagement

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var accounts: [Account] = []
    @Published private(set) var currentKey: String?
    @Published private(set) var busy: String?          // what's happening right now, if anything
    @Published var errorMessage: String?
    @Published private(set) var signingIn = false
    @Published private(set) var usesFileStore = true
    @Published private(set) var opensAtLogin = SMAppService.mainApp.status == .enabled

    @Published private(set) var usage: [String: UsageState] = [:]

    /// Whether to confirm before a switch that interrupts something.
    @Published private(set) var asksBeforeSwitching: Bool
    /// A newer version found by the daily check, shown as one line in the menu.
    @Published private(set) var availableUpdate: String?

    private let defaults: UserDefaults
    private static let asksKey = "asksBeforeSwitching"
    private var nextUpdateCheck = Date.distantPast

    private var store: AccountStore?
    private var signIn: Task<Data, Error>?
    private var usageTask: Task<Void, Never>?
    private var usageCheckedAt = Date.distantPast

    // Keep a rotated login available for retry if the Keychain temporarily refuses a write.
    private var pending: [String: (original: Data, fresh: Data)] = [:]

    init() {
        defaults = .standard
        asksBeforeSwitching = Self.asks(defaults)
        refresh()
    }

    private static func asks(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: asksKey) as? Bool ?? true
    }

    func setAsksBeforeSwitching(_ on: Bool) {
        defaults.set(on, forKey: Self.asksKey)
        asksBeforeSwitching = on
    }

    #if ACCOUNT_TESTS
    init(testStore: AccountStore, waitingFor task: Task<Void, Never>, defaults: UserDefaults) throws {
        self.defaults = defaults
        asksBeforeSwitching = Self.asks(defaults)
        store = testStore
        usageTask = task
        _ = try snapshot(testStore)
    }
    #endif

    private func flushPending(_ store: AccountStore) throws {
        for (key, pair) in pending {
            do { try store.saveRefreshed(pair.fresh, for: key, replacing: pair.original) }
            catch AccountStore.StoreError.changed { pending[key] = nil; continue }
            pending[key] = nil
        }
    }

    private func snapshot(_ store: AccountStore) throws -> AccountStore.Login? {
        accounts = store.accounts
        do { try CodexConfig.requireFileStore(codexHome: store.codexHome) }
        catch CodexConfig.ConfigError.fileRequired {
            usesFileStore = false
            currentKey = nil
            usage = [:]
            return nil
        } catch {
            usesFileStore = false
            throw error
        }
        usesFileStore = true
        try flushPending(store)
        let login = try store.syncCurrent()
        currentKey = login?.identity.key
        accounts = store.accounts
        return login
    }

    /// Picks up the account Codex is signed in to now (saving it if it's new)
    /// and re-reads everything shown in the menu.
    func refresh() {
        opensAtLogin = SMAppService.mainApp.status == .enabled
        do {
            if self.store == nil { explainKeychainPromptAfterUpdate() }
            let store = try self.store ?? AccountStore()
            self.store = store
            _ = try snapshot(store)
        } catch {
            currentKey = nil
            usage = [:]
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Usage

    func refreshUsage(force: Bool = false) {
        guard let store, busy == nil, usageTask == nil,
              force || Date().timeIntervalSince(usageCheckedAt) > 5 else { return }
        let current: AccountStore.Login?
        do { current = try snapshot(store) }
        catch {
            currentKey = nil
            usage = [:]
            errorMessage = error.localizedDescription
            return
        }
        guard usesFileStore else { return }
        usageCheckedAt = Date()
        let jobs = accounts.compactMap { account -> (String, Data, Bool)? in
            guard let auth = store.authForUsage(account.key, current: current) else { return nil }
            // Codex refreshes the logins it holds; doing it here would sign it out.
            let mayRefresh = account.key != current?.identity.key && !store.codexHolds(account.key, current: current)
            return (account.key, auth, mayRefresh)
        }
        for (key, _, _) in jobs where usage[key] == nil { usage[key] = .loading }
        usageTask = Task {
            defer { usageTask = nil }
            await withTaskGroup(of: (String, Result<Usage, Error>).self) { group in
                for (key, auth, mayRefresh) in jobs {
                    group.addTask {
                        do {
                            let value = try await UsageClient.fetch(auth: auth, mayRefresh: mayRefresh) { fresh in
                                do { try store.saveRefreshed(fresh, for: key, replacing: auth) }
                                catch AccountStore.StoreError.changed { throw AccountStore.StoreError.changed }
                                catch {
                                    self.pending[key] = (auth, fresh)
                                    self.errorMessage = "Couldn't save the refreshed login. Reopen the menu to retry before quitting. " + error.localizedDescription
                                    throw error
                                }
                            }
                            return (key, .success(value))
                        } catch { return (key, .failure(error)) }
                    }
                }
                for await (key, result) in group {
                    guard accounts.contains(where: { $0.key == key }) else { continue }
                    do {
                        guard try store.currentLogin()?.data == current?.data else {
                            usage = [:]
                            usageCheckedAt = .distantPast
                            refresh()
                            continue
                        }
                    } catch {
                        usage = [:]
                        currentKey = nil
                        errorMessage = error.localizedDescription
                        continue
                    }
                    switch result {
                    case .success(let value): usage[key] = .loaded(value)
                    case .failure(let error): usage[key] = (usage[key] ?? .loading).failed(error)
                    }
                }
            }
        }
    }

    // MARK: Switching

    func switchTo(_ account: Account) async {
        guard let store, busy == nil, !signingIn, !checkingForUpdates, usesFileStore,
              account.key != currentKey else { return }
        busy = "Preparing switch…"
        defer {
            busy = nil
            refresh()
            refreshUsage(force: true)
        }
        errorMessage = nil
        // A usage check may be refreshing this account's saved login; let it finish
        // so the switch uses the newest tokens.
        await usageTask?.value
        do {
            _ = try snapshot(store)
            guard usesFileStore, currentKey != account.key,
                  accounts.contains(where: { $0.key == account.key }) else { return }
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let codexWasOpen = CodexApp.isRunning
        // Ask while everything is still running, so Cancel really changes nothing.
        if asksBeforeSwitching,
           let prompt = SwitchPrompt(account: account.label, app: codexWasOpen ? CodexApp.name : nil,
                                     sessions: CodexApp.sessionsRunning) {
            let answer = askToSwitch(prompt)
            guard answer.proceed else { return }
            if answer.stopAsking { setAsksBeforeSwitching(false) }
        }
        do {
            if codexWasOpen {
                busy = "Closing \(CodexApp.name)…"
                try await CodexApp.quit()
            }

            busy = "Switching…"
            try store.activate(account.key)
        } catch {
            errorMessage = error.localizedDescription
        }
        if codexWasOpen && !CodexApp.isRunning { await CodexApp.relaunch() }
    }

    lazy var askToSwitch: @MainActor (SwitchPrompt) -> (proceed: Bool, stopAsking: Bool) = { [unowned self] prompt in
        let alert = self.alert("Switch to \(prompt.account)?", prompt.detail, buttons: ["Switch", "Cancel"])
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        return (alert.runModal() == .alertFirstButtonReturn, alert.suppressionButton?.state == .on)
    }

    // MARK: Adding

    func addAccount() async {
        await completeSignIn { try await WebSignIn().run() }
    }

    /// Replaces an expired login, keeping the account's name and place in the list.
    func signInAgain(_ account: Account) async {
        await completeSignIn(for: account) { try await WebSignIn().run() }
    }

    func completeSignIn(for expected: Account? = nil, using authenticate: @escaping @MainActor () async throws -> Data) async {
        guard let store, !signingIn, busy == nil, !checkingForUpdates else { return }
        errorMessage = nil
        signingIn = true
        let task = Task { try await authenticate() }
        signIn = task
        defer { signingIn = false; signIn = nil }
        do {
            let data = try await task.value
            guard !task.isCancelled, signIn != nil else { return }
            if let expected {
                let identity = try AuthFile.identity(of: data)
                guard identity.key == expected.key else {
                    let other = identity.email.isEmpty || identity.email == expected.email
                        ? "a different account or workspace" : identity.email
                    errorMessage = "You signed in to \(other), so nothing was changed. Try again with \(expected.label)."
                    return
                }
            }
            let account = try store.add(authData: data)
            pending[account.key] = nil
            usage[account.key] = nil
            refresh()
            refreshUsage(force: true)
            if account.key == currentKey {
                errorMessage = "That's the account Codex is already using. Add Account again and sign in with a different one."
            }
        } catch is CancellationError {
        } catch let error as NSError where error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled {
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func cancelSignIn() { signIn?.cancel(); signIn = nil }

    // MARK: Editing

    func rename(_ account: Account, to label: String) {
        do { try store?.rename(account.key, to: label) } catch { errorMessage = error.localizedDescription }
        accounts = store?.accounts ?? []
    }

    func remove(_ account: Account) {
        guard busy == nil, !checkingForUpdates, account.key != currentKey else { return }
        guard confirm("Remove \(account.label)?",
                      "Its saved login is deleted from your Keychain. You can add it again later by signing in.",
                      ok: "Remove") else { return }
        do {
            try store?.remove(account.key)
            pending[account.key] = nil
            usage[account.key] = nil
        } catch { errorMessage = error.localizedDescription }
        refresh()
    }

    func fixCredentialStore() {
        guard let store else { return }
        do {
            try CodexConfig.useFileStore(codexHome: store.codexHome)
        } catch {
            errorMessage = "Couldn't update Codex's config.toml: \(error.localizedDescription)"
        }
        refresh()
    }

    func setOpensAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            errorMessage = "Couldn't change Open at Login: \(error.localizedDescription)"
        }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Updates

    @Published private(set) var checkingForUpdates = false

    func checkForUpdates() async {
        guard !checkingForUpdates, busy == nil, !signingIn else { return }
        checkingForUpdates = true
        defer { checkingForUpdates = false }
        do {
            let release = try await Updater.check()
            availableUpdate = release?.version
            guard let release else {
                inform("You're up to date", "Codex Switcher \(Updater.currentVersion) is the latest version.")
                return
            }
            guard confirm("Codex Switcher \(release.version) is available",
                          "You have \(Updater.currentVersion). Install it now? The old version goes to the Trash and "
                          + "Codex Switcher reopens and explains the one Keychain prompt that follows.",
                          ok: "Install and Relaunch") else { return }
            busy = "Updating…"
            await usageTask?.value
            if let store { try flushPending(store) }
            try await Updater.install(release)
        } catch {
            busy = nil
            errorMessage = error.localizedDescription
        }
    }

    /// Looks for an update at most once a day, when the menu opens. Says nothing
    /// unless there is one, and tries again in an hour if GitHub can't be reached.
    func checkForUpdatesQuietly() {
        guard Date() >= nextUpdateCheck, !checkingForUpdates else { return }
        nextUpdateCheck = Date().addingTimeInterval(3_600)
        Task {
            do { availableUpdate = try await Updater.check()?.version } catch { return }
            nextUpdateCheck = Date().addingTimeInterval(86_400)
        }
    }

    /// macOS asks for your login password the first time a new version opens its
    /// Keychain item, which can look alarming. Says beforehand what the request is.
    private func explainKeychainPromptAfterUpdate() {
        let defaults = UserDefaults.standard
        let current = Updater.currentVersion
        let last = defaults.string(forKey: "lastLaunchedVersion")
        defaults.set(current, forKey: "lastLaunchedVersion")
        guard last != current, Keychain.exists() else { return }
        inform("Codex Switcher was updated",
               "macOS will now ask for your login password so this app can open its own saved accounts, "
               + "kept in the \"Codex Switcher saved accounts\" item in your Keychain. That item only ever holds "
               + "logins you added here, and nothing in it leaves your Mac except to sign in to ChatGPT. "
               + "Click Always Allow so it doesn't ask again until the next update.")
    }

    private func inform(_ title: String, _ detail: String) {
        alert(title, detail).runModal()
    }

    private func confirm(_ title: String, _ detail: String, ok: String) -> Bool {
        alert(title, detail, buttons: [ok, "Cancel"]).runModal() == .alertFirstButtonReturn
    }

    private func alert(_ title: String, _ detail: String, buttons: [String] = []) -> NSAlert {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        buttons.forEach { alert.addButton(withTitle: $0) }
        return alert
    }
}

/// What a switch would interrupt. Nil when it wouldn't interrupt anything.
struct SwitchPrompt {
    let account: String
    let detail: String

    init?(account: String, app: String?, sessions: Bool) {
        var parts: [String] = []
        if let app { parts.append("\(app) will force-quit and reopen. Any task it's running will stop.") }
        if sessions {
            parts.append("Codex is also open in a terminal or editor, which keeps using the old account until you restart it.")
        }
        guard !parts.isEmpty else { return nil }
        self.account = account
        detail = parts.joined(separator: "\n\n")
    }
}
