import Foundation
import Security
@testable import Previous
@testable import Next

// Use the same fixture tool in separate processes so the test can access its
// own temporary Keychain item without granting it to any other application.
@main
struct VaultProbe {
    static func fixture(_ i: Int) throws -> Data {
        let user = i == 2 ? 0 : i
        let workspace = i == 1 ? 0 : i
        let claims: [String: Any] = [
            "email": "demo\(user)@example.com", "sub": "fixture-\(user)",
            "https://api.openai.com/auth": ["chatgpt_plan_type": i == 0 ? "plus" : "team"]
        ]
        let payload = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
            .base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt",
            "tokens": ["account_id": "workspace-\(workspace)", "id_token": "test.\(payload).test",
                       "access_token": "demo-access-\(i)", "refresh_token": "demo-refresh-\(i)"]
        ], options: [.sortedKeys])
    }

    static func main() throws {
        precondition(ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted")
        let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"]!)
        let before = home.appendingPathComponent("before.json")
        let data = try (0..<4).map { try fixture($0) }
        let identities = try data.map { try Previous.AuthFile.identity(of: $0) }
        let labels = ["Personal", "Shared", "Research • α", "Other"]
        _ = SecKeychainSetUserInteractionAllowed(false)
        if CommandLine.arguments.last == "seed" {
            let old = try Previous.AccountStore()
            precondition(old.accounts.isEmpty && old.codexHome.path == home.path)
            for (i, bytes) in data.enumerated() {
                let account = try old.add(authData: bytes)
                try old.rename(account.key, to: labels[i])
            }
            try old.activate(identities[0].key)
            try old.activate(identities[2].key)
            try old.saveChanges()
            let saved = try Previous.Keychain.read()!
            let vault = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
            precondition(vault["previousAuth"] as? String == data[0].base64EncodedString())
            precondition(old.accounts.count == 4)
            try saved.write(to: before, options: .atomic)
            print("PASS v1.0.2 saved four synthetic logins and a legacy previousAuth field")
            return
        }
        let store = try Next.AccountStore()
        let login = try store.syncCurrent()
        precondition(store.codexHome.path == home.path && login?.identity.key == identities[2].key)
        precondition(login?.data == data[2])
        let raw = try Next.Keychain.read()!
        let baseline = try Data(contentsOf: before)
        precondition(raw == baseline)
        print("PASS active login and entire vault byte-identical after update and new sync")
        func verify(_ view: Next.AccountStore) throws {
            precondition(view.accounts.count == data.count)
            for (i, account) in view.accounts.enumerated() {
                let expected = identities[i]
                precondition(account.key == expected.key && account.label == labels[i])
                precondition(account.email == expected.email && account.plan == expected.plan)
                precondition(view.authForUsage(account.key, current: nil) == data[i])
            }
        }
        try verify(store)
        for index in [1, 0, 3, 2] {
            try store.activate(identities[index].key)
            let active = try store.syncCurrent()
            precondition(active?.identity.key == identities[index].key && active?.data == data[index])
        }
        try store.rename(identities[1].key, to: "Temporary")
        try store.rename(identities[1].key, to: labels[1])
        let rebuilt = try Next.Keychain.read()!
        let decoded = try JSONSerialization.jsonObject(with: rebuilt) as! [String: Any]
        precondition(decoded["previousAuth"] == nil)
        try verify(Next.AccountStore())
        print("PASS all four saved logins, keys, labels, plans, emails and auth bytes after switches, rewrite and reopen")
    }
}
