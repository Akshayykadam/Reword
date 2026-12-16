import AppKit
import Foundation

struct SemanticVersion: Comparable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int

    init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
        let core = stripped.split(separator: "-", maxSplits: 1).first.map(String.init) ?? stripped
        let parts = core.split(separator: ".").compactMap { Int($0) }
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        major = parts[0]
        minor = parts.count > 1 ? parts[1] : 0
        patch = parts.count > 2 ? parts[2] : 0
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    var displayString: String { "\(major).\(minor).\(patch)" }
}

struct GitHubRelease: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let name: String
        let browserDownloadURL: URL

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }

    let tagName: String
    let htmlURL: URL
    let body: String?
    let draft: Bool?
    let prerelease: Bool?
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case body, draft, prerelease, assets
    }

    var preferredAsset: Asset? {
        assets.first { $0.name.lowercased().hasSuffix(".zip") }
            ?? assets.first { $0.name.lowercased().hasSuffix(".dmg") }
    }
}

struct AppUpdate: Equatable, Sendable {
    let version: String
    let releaseURL: URL
    let downloadURL: URL?
    let assetName: String?
    let notes: String?
}

@MainActor
final class UpdateManager: ObservableObject {
    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case available(AppUpdate)
        case installing
        case unconfigured
        case failed(String)
    }

    static let shared = UpdateManager()

    @Published private(set) var status: Status = .idle

    private static let lastCheckKey = "lastUpdateCheck"
    private static let checkInterval: TimeInterval = 24 * 60 * 60

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 120
        return URLSession(configuration: config)
    }()

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    var repository: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "RewordUpdateRepository") as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func checkInBackgroundIfNeeded() {
        guard repository != nil else { return }
        let last = UserDefaults.standard.double(forKey: Self.lastCheckKey)
        if last > 0, Date().timeIntervalSince1970 - last < Self.checkInterval { return }
        Task { await checkForUpdates(userInitiated: false) }
    }

    func checkForUpdates(userInitiated: Bool) async {
        guard let repo = repository,
              let endpoint = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
            status = .unconfigured
            if userInitiated {
                presentInfoAlert(title: "Updates Not Configured",
                                 message: "Set RewordUpdateRepository in Info.plist to your GitHub owner/repo to enable updates.")
            }
            return
        }

        status = .checking
        do {
            var request = URLRequest(url: endpoint)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Reword/\(currentVersion)", forHTTPHeaderField: "User-Agent")

            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw WritingIssue("Couldn’t check GitHub Releases right now.")
            }
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)

            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            if let update = Self.availableUpdate(from: release, currentVersion: currentVersion) {
                status = .available(update)
                promptForUpdate(update)
            } else {
                status = .upToDate
                if userInitiated {
                    presentInfoAlert(title: "You’re Up to Date",
                                     message: "Reword \(currentVersion) is the latest version.")
                }
            }
        } catch {
            status = .failed(error.localizedDescription)
            if userInitiated {
                presentInfoAlert(title: "Update Check Failed", message: error.localizedDescription)
            }
        }
    }

    nonisolated static func availableUpdate(from release: GitHubRelease, currentVersion: String) -> AppUpdate? {
        guard release.draft != true, release.prerelease != true,
              let remote = SemanticVersion(release.tagName),
              let current = SemanticVersion(currentVersion),
              remote > current else { return nil }
        let asset = release.preferredAsset
        return AppUpdate(
            version: remote.displayString,
            releaseURL: release.htmlURL,
            downloadURL: asset?.browserDownloadURL,
            assetName: asset?.name,
            notes: release.body?.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    func install(_ update: AppUpdate) {
        guard let downloadURL = update.downloadURL else {
            NSWorkspace.shared.open(update.releaseURL)
            return
        }
        status = .installing
        Task {
            do {
                let (downloaded, _) = try await session.download(from: downloadURL)
                try await applyDownloadedUpdate(at: downloaded, assetName: update.assetName ?? downloadURL.lastPathComponent)
            } catch {
                status = .failed(error.localizedDescription)
                presentInfoAlert(title: "Update Failed", message: error.localizedDescription)
            }
        }
    }

    private func applyDownloadedUpdate(at fileURL: URL, assetName: String) async throws {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("reword-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        let stagedApp: URL
        if assetName.lowercased().hasSuffix(".zip") {
            let extracted = staging.appendingPathComponent("extracted")
            try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
            try await runProcess("/usr/bin/ditto", arguments: ["-xk", fileURL.path, extracted.path])
            stagedApp = try findAppBundle(in: extracted)
        } else if assetName.lowercased().hasSuffix(".dmg") {
            let mountPoint = staging.appendingPathComponent("mount")
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
            try await runProcess("/usr/bin/hdiutil", arguments: ["attach", fileURL.path, "-nobrowse", "-quiet", "-mountpoint", mountPoint.path])
            defer {
                Task.detached {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                    process.arguments = ["detach", mountPoint.path, "-quiet"]
                    try? process.run()
                }
            }
            let mountedApp = try findAppBundle(in: mountPoint)
            let copiedApp = staging.appendingPathComponent("Reword.app")
            try await runProcess("/usr/bin/ditto", arguments: [mountedApp.path, copiedApp.path])
            stagedApp = copiedApp
        } else {
            throw WritingIssue("Unsupported update package format.")
        }

        let destination = Bundle.main.bundleURL
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
        rm -rf "$1"
        /usr/bin/ditto "$2" "$1"
        rm -rf "$3"
        /usr/bin/open "$1"
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "reword-updater", destination.path, stagedApp.path, staging.path]
        try process.run()
        NSApp.terminate(nil)
    }

    private func findAppBundle(in directory: URL) throws -> URL {
        let contents = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        if let direct = contents.first(where: { $0.pathExtension == "app" }) { return direct }
        for item in contents where item.hasDirectoryPath {
            let nested = try FileManager.default.contentsOfDirectory(at: item, includingPropertiesForKeys: nil)
            if let app = nested.first(where: { $0.pathExtension == "app" }) { return app }
        }
        throw WritingIssue("The update archive didn’t contain Reword.app.")
    }

    private func runProcess(_ path: String, arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.terminationHandler = { proc in
                if proc.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: WritingIssue("Update helper exited with status \(proc.terminationStatus)."))
                }
            }
            do { try process.run() }
            catch { continuation.resume(throwing: error) }
        }
    }

    private func promptForUpdate(_ update: AppUpdate) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Reword \(update.version) is available"
        var details = "You are currently using Reword \(currentVersion)."
        if let notes = update.notes, !notes.isEmpty {
            let preview = notes.count > 400 ? String(notes.prefix(400)) + "…" : notes
            details += "\n\n\(preview)"
        }
        alert.informativeText = details
        if update.downloadURL != nil {
            alert.addButton(withTitle: "Install & Relaunch")
            alert.addButton(withTitle: "View Release")
            alert.addButton(withTitle: "Later")
            switch alert.runModal() {
            case .alertFirstButtonReturn: install(update)
            case .alertSecondButtonReturn: NSWorkspace.shared.open(update.releaseURL)
            default: break
            }
        } else {
            alert.addButton(withTitle: "Download from GitHub")
            alert.addButton(withTitle: "Later")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(update.releaseURL)
            }
        }
    }

    private func presentInfoAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
