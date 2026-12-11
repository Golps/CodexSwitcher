import AppKit
import Foundation

// The driver runs outside both signed apps. The test copy of the previous
// updater uses these two locations instead of its own bundle and GitHub.
@main
struct UpdateProbe {
    private static let env = ProcessInfo.processInfo.environment
    static let installed = Bundle(path: env["TRIAL_APP"]!)!
    static let latest = URL(string: env["FEED"]!)!.appendingPathComponent("latest")

    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                precondition(Updater.currentVersion == env["PREVIOUS_VERSION"])
                guard let release = try await Updater.check(),
                      release.version == env["CANDIDATE_VERSION"],
                      release.assetURL == latest.deletingLastPathComponent().appendingPathComponent("CodexSwitcher.dmg")
                else { fatalError("Previous updater did not recognize the release candidate") }
                print("PASS previous updater discovered \(release.version) on the fixture feed")
                fflush(stdout)
                try await Updater.install(release)
            } catch {
                print("Update failed:", error.localizedDescription)
                exit(1)
            }
        }
        app.run()
    }
}
