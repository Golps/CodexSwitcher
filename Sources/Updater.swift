import AppKit
import Foundation
import Security

/// Checks GitHub Releases for a newer Codex Switcher and installs it in place:
/// download the disk image, copy the new app out of it, move the running copy
/// to the Trash, put the new one where it was, and relaunch.
enum Updater {
    private static let repo = "Golps/CodexSwitcher"
    private static let assetName = "CodexSwitcher.dmg"

    struct Release {
        let version: String
        let assetURL: URL
    }

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }


    /// The newest release if it's newer than this copy, otherwise nil.
    static func check() async throws -> Release? {
        let request = authorized(URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!,
                                 accept: "application/vnd.github+json")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 || status == 401 { throw UpdateError.noAccess }
        guard status == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let assets = json["assets"] as? [[String: Any]],
              let asset = assets.first(where: { $0["name"] as? String == assetName }),
              let api = (asset["url"] as? String).flatMap(URL.init(string:))
        else { throw UpdateError.badResponse }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard validVersion(version) else { throw UpdateError.badResponse }
        guard isNewer(version, than: currentVersion) else { return nil }
        return Release(version: version, assetURL: api)
    }

    /// Downloads and installs `release`, then relaunches. Only returns on failure.
    static func install(_ release: Release) async throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("CodexSwitcherUpdate-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        // 1. Download the disk image.
        let (download, response) = try await URLSession.shared.download(
            for: authorized(release.assetURL, accept: "application/octet-stream"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.badResponse }
        let dmg = work.appendingPathComponent(assetName)
        try fm.moveItem(at: download, to: dmg)

        // 2. Mount it privately and copy the new app next to the running one.
        let mount = work.appendingPathComponent("mount")
        try run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path])
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }

        let current = Bundle.main.bundleURL
        let fresh = mount.appendingPathComponent("Codex Switcher.app")
        guard fm.fileExists(atPath: fresh.path) else { throw UpdateError.badResponse }
        let staged = current.deletingLastPathComponent()
            .appendingPathComponent(".CodexSwitcher-\(UUID().uuidString).app")
        defer { try? fm.removeItem(at: staged) }
        do { try fm.copyItem(at: fresh, to: staged) }
        catch { throw UpdateError.cantWrite(current.deletingLastPathComponent().path) }

        try validate(staged, current: current, version: release.version)
        try replace(current: current, staged: staged, trash: { url in
            var trashed: NSURL?
            try fm.trashItem(at: url, resultingItemURL: &trashed)
            guard let previous = trashed as URL? else { throw UpdateError.recovery("the Trash") }
            return previous
        }, launch: {
            let relaunch = Process()
            relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
            relaunch.arguments = ["-c", """
                while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
                /usr/bin/open "$2" || /usr/bin/osascript -e 'display alert "Codex Switcher could not reopen" message "Try opening it from Applications. To restore the previous version, quit the app and put the previous copy back from the Trash."'
                """, "relaunch", String(ProcessInfo.processInfo.processIdentifier), current.path]
            try relaunch.run()
        })
        await MainActor.run { NSApp.terminate(nil) }
    }

    static func validVersion(_ version: String) -> Bool {
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        return !components.isEmpty && components.allSatisfy {
            !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } && Int($0) != nil
        }
    }

    // The installed release's leaf certificate is the trust anchor, including
    // for self-signed releases. Ad-hoc builds must be updated manually.
    private static func signer(_ url: URL) throws -> Data {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any],
              let chain = fields[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = chain.first else { throw UpdateError.untrusted }
        return SecCertificateCopyData(leaf) as Data
    }

    static func validate(_ staged: URL, current: URL, version: String) throws {
        do {
            guard try staged.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
                  let bundle = Bundle(url: staged), bundle.bundleIdentifier == "com.golps.codex-switcher",
                  bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version,
                  bundle.executableArchitectures?.contains(NSNumber(value: CPU_TYPE_ARM64)) == true,
                  let executable = bundle.executableURL, executable.lastPathComponent == "CodexSwitcher",
                  executable.resolvingSymlinksInPath().path == staged.resolvingSymlinksInPath()
                    .appendingPathComponent("Contents/MacOS/CodexSwitcher").path else { throw UpdateError.untrusted }
            for app in [current, staged] {
                try run("/usr/bin/codesign", ["--verify", "--strict", "--deep", "--all-architectures", app.path])
            }
            guard try signer(current) == signer(staged) else { throw UpdateError.untrusted }
        } catch { throw UpdateError.untrusted }
    }

    static func replace(current: URL, staged: URL, trash: (URL) throws -> URL,
                        launch: () throws -> Void) throws {
        let fm = FileManager.default
        let previous = try trash(current)
        var installed = false
        do {
            try fm.moveItem(at: staged, to: current)
            installed = true
            try launch()
        } catch {
            do {
                if installed { try fm.moveItem(at: current, to: staged) }
                try fm.moveItem(at: previous, to: current)
            } catch { throw UpdateError.recovery(previous.path) }
            throw UpdateError.restored
        }
    }

    private static func authorized(_ url: URL, accept: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("CodexSwitcher/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Compares dotted version numbers, so 1.0.10 is newer than 1.0.9.
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    @discardableResult
    private static func run(_ tool: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateError.badResponse }
        return process.terminationStatus
    }
}

enum UpdateError: LocalizedError {
    case noAccess
    case badResponse
    case cantWrite(String)
    case untrusted, restored, recovery(String)

    var errorDescription: String? {
        switch self {
        case .untrusted:
            return "Couldn't verify this update against the installed app. Nothing was replaced. Check the release and install manually if you trust it."
        case .restored:
            return "Couldn't install or restart the update. The previous version was restored."
        case .recovery(let location):
            return "Couldn't restore Codex Switcher automatically. Quit the app and restore the previous copy from \(location)."
        case .noAccess:
            return "Couldn't reach Codex Switcher's releases on GitHub. Try again later."
        case .badResponse:
            return "Couldn't download the update. Try again later, or download it from the releases page."
        case .cantWrite(let folder):
            return "Couldn't replace the app in \(folder). Download the update from the releases page and drag it into Applications."
        }
    }
}
