import AppKit

enum ChromeIntegration {
    static let bundleIdentifier = "com.google.Chrome"
    static let shortcutUpdated = Notification.Name("app.reword.mac.chromeShortcutUpdated")
    static let name = "app.reword.chrome"
    static let origin = "chrome-extension://pgjapepigmoehkamnphnbpdgghepghfp/"

    enum SetupStatus: Equatable {
        case notConfigured
        case awaitingExtension
        case connected
    }

    private struct Manifest: Codable {
        let name: String
        let description: String
        let path: String
        let type: String
        let allowed_origins: [String]
    }

    private static let applicationSupport = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support", isDirectory: true)
    private static let manifestURL = applicationSupport
        .appendingPathComponent("Google/Chrome/NativeMessagingHosts", isDirectory: true)
        .appendingPathComponent(name + ".json")
    private static let connectionURL = applicationSupport
        .appendingPathComponent("Reword", isDirectory: true)
        .appendingPathComponent("ChromeConnection")

    private static var shortcutURL: URL {
        connectionURL.deletingLastPathComponent().appendingPathComponent("ChromeShortcut")
    }

    static var handlesShortcut: Bool {
        guard status == .connected, let path = Bundle.main.executableURL?.path else { return false }
        return (try? String(contentsOf: shortcutURL, encoding: .utf8)) == path
    }

    static var status: SetupStatus {
        status(executable: Bundle.main.executableURL, manifest: manifestURL, connection: connectionURL)
    }

    static func status(executable: URL?, manifest: URL, connection: URL) -> SetupStatus {
        guard let executable,
              let data = try? Data(contentsOf: manifest),
              let registration = try? JSONDecoder().decode(Manifest.self, from: data),
              registration.name == name, registration.type == "stdio",
              registration.path == executable.path, registration.allowed_origins == [origin] else {
            return .notConfigured
        }
        let verifiedPath = try? String(contentsOf: connection, encoding: .utf8)
        return verifiedPath == executable.path ? .connected : .awaitingExtension
    }

    static func install() throws -> URL {
        guard let executable = Bundle.main.executableURL,
              let resources = Bundle.main.resourceURL?.appendingPathComponent("ChromeExtension"),
              FileManager.default.fileExists(atPath: resources.appendingPathComponent("manifest.json").path) else {
            throw WritingIssue("Chrome setup files are missing. Reinstall Reword from its disk image.")
        }

        try FileManager.default.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let manifest = Manifest(name: name, description: "Reword writing tools for Chrome",
                                path: executable.path, type: "stdio", allowed_origins: [origin])
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: manifestURL, options: .atomic)
        return resources
    }

    static func recordConnection(handlesShortcut: Bool?) {
        guard let path = Bundle.main.executableURL?.path else { return }
        do {
            if (try? String(contentsOf: connectionURL, encoding: .utf8)) != path {
                try FileManager.default.createDirectory(at: connectionURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try path.write(to: connectionURL, atomically: true, encoding: .utf8)
            }
            if let handlesShortcut {
                let binding = handlesShortcut ? path : ""
                if (try? String(contentsOf: shortcutURL, encoding: .utf8)) != binding {
                    try binding.write(to: shortcutURL, atomically: true, encoding: .utf8)
                    DistributedNotificationCenter.default().postNotificationName(shortcutUpdated, object: nil)
                }
            }
        } catch {
            // Setup status is optional. A file error does not interrupt Chrome writing tools.
        }
    }
}

@MainActor
final class ChromeBridge {
    struct Message: Decodable, Sendable {
        let type: String
        let text: String?
        let editable: Bool?
        let id: UUID?
        let ok: Bool?
        let handlesShortcut: Bool?
    }

    struct Edit: Encodable {
        let command: String
        let id: UUID
        let text: String?
    }

    private var pending: (id: UUID, continuation: CheckedContinuation<Void, Error>)?
    private var timeout: Task<Void, Never>?

    func start(open: @escaping @MainActor (Message) -> Void) {
        Task.detached { [weak self] in
            let input = FileHandle.standardInput
            while let data = try? Self.readMessage(from: input),
                  let message = try? JSONDecoder().decode(Message.self, from: data) {
                await self?.receive(message, open: open)
            }
            await self?.finish(error: WritingIssue("Chrome closed this writing session."))
            await NSApplication.shared.terminate(nil)
        }
    }

    func edit(_ command: String, text: String? = nil) async throws {
        guard pending == nil else { throw WritingIssue("Chrome is still applying the previous edit.") }
        let packet = Edit(command: command, id: UUID(), text: text)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pending = (packet.id, continuation)
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
                self?.finish(error: WritingIssue("Chrome didn’t confirm the edit. Check your draft."))
            }
            do { try send(packet) }
            catch { finish(error: error) }
        }
    }

    private func receive(_ message: Message, open: @MainActor (Message) -> Void) {
        switch message.type {
        case "status", "open":
            ChromeIntegration.recordConnection(handlesShortcut: message.handlesShortcut)
            try? send(["command": "ready"])
            if message.type == "open" { open(message) }
        case "editResult" where message.id != nil && message.id == pending?.id:
            finish(error: message.ok == true ? nil : WritingIssue(
                "Reword couldn’t apply the edit to the original Chrome field. Check the draft or copy the rewrite."
            ))
        default: break
        }
    }

    private func send(_ packet: some Encodable) throws {
        let data = try JSONEncoder().encode(packet)
        guard data.count < 1_000_000 else { throw WritingIssue("This rewrite is too long to replace in Chrome.") }
        var length = UInt32(data.count).littleEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(data)
        do { try FileHandle.standardOutput.write(contentsOf: frame) }
        catch { throw WritingIssue("Reword lost its connection to Chrome.") }
    }

    private func finish(error: Error?) {
        guard let pending else { return }
        self.pending = nil
        timeout?.cancel()
        timeout = nil
        if let error { pending.continuation.resume(throwing: error) }
        else { pending.continuation.resume() }
    }

    nonisolated private static func readMessage(from file: FileHandle) throws -> Data? {
        func read(_ count: Int) throws -> Data? {
            var bytes = Data()
            while bytes.count < count {
                guard let part = try file.read(upToCount: count - bytes.count), !part.isEmpty else { return nil }
                bytes.append(part)
            }
            return bytes
        }

        guard let header = try read(4) else { return nil }
        let count = Int(UInt32(littleEndian: header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
        guard count > 0, count < 1_000_000 else { return nil }
        return try read(count)
    }
}
