import AppKit
import Foundation

// Only the presentation layer is replaced. Compile with v1.0.2's Updater.swift.
@main
struct UpdateProbe {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                precondition(Updater.currentVersion == "1.0.2")
                precondition(Bundle.main.bundleURL.resolvingSymlinksInPath().path == URL(fileURLWithPath: ProcessInfo.processInfo.environment["TRIAL_APP"]!).resolvingSymlinksInPath().path)
                guard let release = try await Updater.check(), release.version == "1.0.3",
                      release.assetURL.absoluteString == "https://api.github.com/repos/Golps/CodexSwitcher/releases/assets/867388603"
                else { fatalError("No matching public update") }
                print("PASS v1.0.2 updater discovered v1.0.3 and matched the release asset")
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
