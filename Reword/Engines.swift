import Foundation
import FoundationModels
import Security

enum EngineMode: String, CaseIterable, Identifiable, Sendable {
    case onDevice = "On-device"
    case cloud = "Cloud"
    case automatic = "Automatic"

    var id: String { rawValue }

    var summary: String {
        switch self {
        case .onDevice: "Use your Mac’s built-in language model."
        case .cloud: "Send selected text to Google using your API key."
        case .automatic: "Prefer on-device processing."
        }
    }
}

enum Preferences {
    static let engine = "writingEngine"
    static let fallback = "allowCloudFallback"
    static let preview = "previewBeforeReplacing"
    static let shortcuts = "enableShortcuts"
    static let started = "didRunFirstLaunch"

    static func register() {
        #if os(iOS)
        let defaultEngine = EngineMode.automatic.rawValue
        let defaultFallback = true
        #else
        let defaultEngine = EngineMode.onDevice.rawValue
        let defaultFallback = false
        #endif
        RewordStorage.defaults.register(defaults: [
            engine: defaultEngine, fallback: defaultFallback, preview: true, shortcuts: false
        ])
    }
}

enum APIKey {
    private static let sharedKeyName = "reword.gemini.apiKey"

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.reword.mac",
            kSecAttrAccount as String: "gemini-api-key"
        ]
    }

    static func read() throws -> String? {
        #if os(iOS)
        if let shared = RewordStorage.defaults.string(forKey: sharedKeyName), !shared.isEmpty {
            return shared
        }
        #endif
        var attributes = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        #if os(iOS)
        if status == errSecMissingEntitlement { return nil }
        #endif
        try check(status)
        guard let data = item as? Data, let key = String(data: data, encoding: .utf8) else {
            throw WritingIssue("The saved API key could not be read.")
        }
        return key
    }

    static func save(_ key: String) throws {
        #if os(iOS)
        RewordStorage.defaults.set(key, forKey: sharedKeyName)
        #endif
        let data = Data(key.utf8)
        let values = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            let addStatus = SecItemAdd(query.merging(values) { current, _ in current } as CFDictionary, nil)
            #if os(iOS)
            if addStatus == errSecMissingEntitlement { return }
            #endif
            try check(addStatus)
        } else {
            #if os(iOS)
            if status == errSecMissingEntitlement { return }
            #endif
            try check(status)
        }
    }

    static func remove() throws {
        #if os(iOS)
        RewordStorage.defaults.removeObject(forKey: sharedKeyName)
        #endif
        let status = SecItemDelete(query as CFDictionary)
        #if os(iOS)
        if status == errSecMissingEntitlement { return }
        #endif
        if status != errSecItemNotFound { try check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "Error \(status)"
            throw WritingIssue("Keychain: \(reason)")
        }
    }
}

struct EngineManager: Sendable {
    let mode: EngineMode
    let allowCloudFallback: Bool

    static func configured() -> Self {
        let defaults = RewordStorage.defaults
        let mode = defaults.string(forKey: Preferences.engine).flatMap(EngineMode.init(rawValue:)) ?? .onDevice
        return Self(mode: mode, allowCloudFallback: defaults.bool(forKey: Preferences.fallback))
    }

    func rewrite(_ input: WritingRequest) async throws -> String {
        let request = try input.validated()
        let baseTemperature = request.variation ? 0.85 : nil
        let first = try await generate(request, nudge: nil, temperature: baseTemperature)
        let reviewed = try request.review(first)
        if request.action.requiresChange,
           WritingRequest.isTooSimilar(reviewed, to: request.text, action: request.action) {
            let nudge = (request.action == .shorten || request.action == .summary)
                ? "Your previous output was still almost as long as the input. Cut at least 30% of the words."
                : "Your previous output was too similar to the input. Rewrite it with clearly different phrasing for \(request.action.title)."
            let retried = try await generate(request, nudge: nudge, temperature: 0.9)
            return try request.review(retried)
        }
        return reviewed
    }

    private func generate(_ request: WritingRequest, nudge: String?, temperature: Double?) async throws -> String {
        let candidate: String
        switch mode {
        case .cloud:
            candidate = try await Gemini.rewrite(request, nudge: nudge, temperature: temperature)
        case .onDevice:
            candidate = try await OnDevice.rewrite(request, nudge: nudge, temperature: temperature)
        case .automatic:
            do {
                candidate = try await OnDevice.rewrite(request, nudge: nudge, temperature: temperature)
            } catch let error as OnDevice.FallbackReason {
                try Task.checkCancellation()
                guard allowCloudFallback, let key = try APIKey.read(), !key.isEmpty else { throw error }
                candidate = try await Gemini.rewrite(request, key: key, nudge: nudge, temperature: temperature)
            }
        }
        try Task.checkCancellation()
        return candidate
    }
}

enum OnDevice {
    struct FallbackReason: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static var unavailableReason: String? {
        guard #available(macOS 26, iOS 26, *) else { return "On-device rewriting requires OS 26 or later." }
        switch SystemLanguageModel.default.availability {
        case .available: return nil
        case .unavailable(.deviceNotEligible): return "This device doesn’t support the built-in writing engine."
        case .unavailable(.appleIntelligenceNotEnabled): return "Turn on Apple Intelligence in Settings."
        case .unavailable(.modelNotReady): return "The built-in writing engine is still preparing."
        case .unavailable: return "The built-in writing engine is currently unavailable."
        }
    }

    static func rewrite(_ request: WritingRequest, nudge: String? = nil, temperature: Double? = nil) async throws -> String {
        if let reason = unavailableReason { throw FallbackReason(message: reason) }
        guard #available(macOS 26, iOS 26, *) else {
            throw FallbackReason(message: "On-device rewriting requires OS 26 or later.")
        }
        let prompt = try request.encodedSource()
        let session = LanguageModelSession(instructions: request.instructions(nudge: nudge))
        let resolvedTemperature = temperature ?? (request.action == .proofread ? 0.1 : 0.7)
        let options = GenerationOptions(temperature: resolvedTemperature)
        do {
            return try await session.respond(to: prompt, options: options).content
        } catch {
            try Task.checkCancellation()
            throw explain(error)
        }
    }

    private static func explain(_ error: Error) -> Error {
        let tooLong = FallbackReason(message: "This selection is too long for the built-in writing engine. Select a shorter passage.")
        let language = FallbackReason(message: "The built-in writing engine doesn’t support this language.")
        let unavailable = FallbackReason(message: "The built-in writing engine is currently unavailable.")
        let busy = FallbackReason(message: "The built-in writing engine is busy. Try again in a moment.")
        let incomplete = WritingIssue("The built-in writing engine couldn’t complete this rewrite.")

        if #available(macOS 27, iOS 27, *) {
            switch error {
            case LanguageModelError.contextSizeExceeded: return tooLong
            case LanguageModelError.unsupportedLanguageOrLocale: return language
            case SystemLanguageModel.Error.assetsUnavailable: return unavailable
            case LanguageModelError.rateLimited, LanguageModelError.timeout: return busy
            case is LanguageModelError: return incomplete
            default: return unavailable
            }
        }
        if #available(macOS 26, iOS 26, *) {
            switch error {
            case LanguageModelSession.GenerationError.exceededContextWindowSize: return tooLong
            case LanguageModelSession.GenerationError.unsupportedLanguageOrLocale: return language
            case LanguageModelSession.GenerationError.assetsUnavailable: return unavailable
            case LanguageModelSession.GenerationError.rateLimited: return busy
            case is LanguageModelSession.GenerationError: return incomplete
            default: return unavailable
            }
        }
        return unavailable
    }

}

enum Gemini {
    private static let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent")!

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 35
        configuration.timeoutIntervalForResource = 60
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private struct Part: Codable {
        let text: String?
        var thought: Bool? = nil
    }

    private struct Content: Codable {
        let parts: [Part]
    }

    private struct Payload: Encodable {
        struct GenerationConfig: Encodable {
            struct ThinkingConfig: Encodable { let thinkingLevel = "MINIMAL" }
            let temperature: Double
            let thinkingConfig = ThinkingConfig()
        }
        let systemInstruction: Content
        let contents: [Content]
        let generationConfig: GenerationConfig
    }

    private struct Result: Decodable {
        struct Candidate: Decodable {
            let content: Content?
            let finishReason: String?
        }
        let candidates: [Candidate]?
    }

    static func rewrite(_ input: WritingRequest, key suppliedKey: String? = nil, nudge: String? = nil, temperature: Double? = nil) async throws -> String {
        guard let key = try suppliedKey ?? APIKey.read(), !key.isEmpty else {
            throw WritingIssue("Add an API key in Reword Settings to use the cloud writing engine.")
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let resolvedTemperature = temperature ?? (input.action == .proofread ? 0.1 : 0.7)
        request.httpBody = try JSONEncoder().encode(Payload(
            systemInstruction: Content(parts: [Part(text: input.instructions(nudge: nudge))]),
            contents: [Content(parts: [Part(text: try input.encodedSource())])],
            generationConfig: .init(temperature: resolvedTemperature)
        ))

        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            throw WritingIssue("The cloud writing engine returned an invalid response.")
        }
        switch status {
        case 200..<300:
            return try output(from: data)
        case 401, 403:
            throw WritingIssue("The cloud writing engine refused the API key. Check the key and its permissions.")
        case 400:
            // Gemini also uses HTTP 400 for invalid API keys.
            let message = "The cloud writing engine rejected the request. Check the API key or try a shorter selection."
            throw WritingIssue(message)
        case 404:
            throw WritingIssue("Gemini 3.5 Flash-Lite is unavailable for this API key.")
        case 429:
            throw WritingIssue("The cloud writing engine reached a usage limit. Try again later or check your API quota.")
        case 500..<600:
            throw WritingIssue("The cloud writing engine is temporarily unavailable. Try again in a moment.")
        default:
            throw WritingIssue("The cloud writing engine returned HTTP \(status).")
        }
    }

    static func output(from data: Data) throws -> String {
        guard let response = try? JSONDecoder().decode(Result.self, from: data) else {
            throw WritingIssue("The cloud writing engine returned an unreadable response.")
        }
        guard let candidate = response.candidates?.first, candidate.finishReason == "STOP" else {
            throw WritingIssue("The cloud writing engine couldn’t finish this rewrite. Try a shorter selection or a different action.")
        }
        return candidate.content?.parts.filter { $0.thought != true }.compactMap(\.text).joined() ?? ""
    }
}
