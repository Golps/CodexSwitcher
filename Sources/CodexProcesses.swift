import Foundation

/// The `codex` processes running for this user, sorted by who started them, so
/// a switch can tell the desktop app's own helpers from a terminal or editor
/// session without quitting anything first.
struct CodexProcesses {
    /// Started by the desktop app. These quit with it.
    private(set) var helpers: [pid_t] = []
    /// Terminal and editor sessions.
    private(set) var sessions: [pid_t] = []

    /// `table` is the output of `ps -o pid=,ppid=,ucomm=,args=`.
    init(table: String, appPIDs: Set<pid_t>) {
        var parents: [pid_t: pid_t] = [:]
        var found: [(pid: pid_t, arguments: String)] = []
        for line in table.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard fields.count >= 3, let pid = pid_t(fields[0]), let parent = pid_t(fields[1]) else { continue }
            parents[pid] = parent
            if fields[2] == "codex" { found.append((pid, fields.count > 3 ? String(fields[3]) : "")) }
        }
        for process in found {
            if Self.descends(process.pid, from: appPIDs, parents: parents) {
                helpers.append(process.pid)
            } else if !Self.isBackgroundService(process.arguments) {
                sessions.append(process.pid)
            }
        }
    }

    private static func descends(_ pid: pid_t, from ancestors: Set<pid_t>, parents: [pid_t: pid_t]) -> Bool {
        var seen: Set<pid_t> = []
        var next = parents[pid]
        while let current = next, seen.insert(current).inserted {
            if ancestors.contains(current) { return true }
            next = parents[current]
        }
        return false
    }

    /// The Codex CLI can leave a shared service (and its updater) running with
    /// no terminal open, so it doesn't count as a session someone could close.
    private static func isBackgroundService(_ arguments: String) -> Bool {
        arguments.contains(" app-server")
            && [" --managed-daemon", " unix://", " daemon "].contains(where: (arguments + " ").contains)
    }
}
