import AppKit
import Foundation

/// Quitting and reopening the Codex desktop app.
enum CodexApp {
    static let bundleID = "com.openai.codex"

    static var isRunning: Bool { !runningPIDs.isEmpty }

    /// Process ids of Codex that are actually alive. AppKit's own list can lag
    /// behind a force-quit, so each pid is checked directly.
    private static var runningPIDs: [pid_t] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .map(\.processIdentifier).filter(isAlive)
    }

    private static func isAlive(_ pid: pid_t) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    static var appURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    /// What the desktop app calls itself. It was renamed from Codex to ChatGPT,
    /// keeping the same bundle identifier.
    static var name: String {
        appURL?.deletingPathExtension().lastPathComponent ?? "ChatGPT"
    }

    /// True when a terminal or editor session is using the login.
    static var sessionsRunning: Bool { !processes(appPIDs: runningPIDs).sessions.isEmpty }

    /// Force-quits the desktop app and its `codex` helpers straight away, for the
    /// fastest switch. Codex writes refreshed tokens to auth.json when it
    /// refreshes them, not at quit, so nothing the switch needs is lost.
    static func quit() async throws {
        let app = runningPIDs
        guard !app.isEmpty else { return }
        // Helpers first, so they can't outlive the app and keep the old login.
        let pids = processes(appPIDs: app).helpers + app
        pids.forEach { kill($0, SIGKILL) }
        for _ in 0..<100 {   // 20 ms checks, up to 2 s
            if !pids.contains(where: isAlive) { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw SwitchError.codexWouldNotQuit
    }

    private static func processes(appPIDs: [pid_t]) -> CodexProcesses {
        let ps = Process(), output = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-xww", "-o", "pid=,ppid=,ucomm=,args="]
        ps.standardOutput = output
        ps.standardError = FileHandle.nullDevice
        var table = Data()
        if (try? ps.run()) != nil {
            table = output.fileHandleForReading.readDataToEndOfFile()
            ps.waitUntilExit()
        }
        return CodexProcesses(table: String(decoding: table, as: UTF8.self), appPIDs: Set(appPIDs))
    }

    static func launch() {
        guard let url = appURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    /// Opens Codex again right after `quit()`. macOS can take a moment to notice
    /// a force-quit app is gone, and an open request in that window is ignored,
    /// so this waits for macOS to catch up and retries until Codex is running.
    static func relaunch() async {
        for _ in 0..<50 where !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        for _ in 0..<5 {
            launch()
            for _ in 0..<15 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if isRunning { return }
            }
        }
    }
}

enum SwitchError: LocalizedError {
    case codexWouldNotQuit

    var errorDescription: String? {
        switch self {
        case .codexWouldNotQuit:
            return "\(CodexApp.name) didn't quit. Quit it from its menu, then try again. Nothing was changed."
        }
    }
}
