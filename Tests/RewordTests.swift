import AppKit
import XCTest
@testable import Reword

final class RewordTests: XCTestCase {
    func testUTF16SelectionAndUndoRange() {
        let before = "Start 🪴 नमस्ते, end"
        let selected = (before as NSString).range(of: "🪴 नमस्ते")
        let edit = TextEdit(before: before, range: selected, replacement: "🌿 hello")
        XCTAssertEqual(edit.original, "🪴 नमस्ते")
        XCTAssertEqual(edit.after, "Start 🌿 hello, end")
        let undo = TextEdit(before: edit.after ?? "", range: edit.insertedRange, replacement: edit.original ?? "")
        XCTAssertEqual(undo.after, before)
        XCTAssertNil(TextEdit(before: "🪴", range: NSRange(location: 1, length: 1), replacement: "x").after)
    }

    func testEditRejectsChangedTextOrSelections() {
        let edit = TextEdit(before: "repeat repeat", range: NSRange(location: 0, length: 6), replacement: "first")
        XCTAssertTrue(edit.matchesSelection(value: "repeat repeat", primaryRange: edit.range, rangeCount: 1))
        XCTAssertTrue(edit.matchesSelection(value: "repeat repeat", primaryRange: edit.range, rangeCount: 0))
        XCTAssertFalse(edit.matchesSelection(value: "repeat repeat", primaryRange: edit.range, rangeCount: 2))
        XCTAssertFalse(edit.matchesSelection(value: "repeat repeat", primaryRange: NSRange(location: 7, length: 6), rangeCount: 1))
        XCTAssertFalse(edit.matchesSelection(value: "repeat changed", primaryRange: edit.range, rangeCount: 1))
    }

    func testReviewRetainsWhitespaceAndChecksLinksAndParagraphs() throws {
        let request = WritingRequest(action: .rephrase, text: "  See https://example.com.\n\nIt works.\n")
        XCTAssertEqual(try request.review("Visit https://example.com.\n\nIt works."), "  Visit https://example.com.\n\nIt works.\n")
        XCTAssertThrowsError(try request.review("See https://example.org.\n\nIt works."))
        XCTAssertEqual(try request.review("See https://example.com. It works."), "  See https://example.com. It works.\n")
        XCTAssertThrowsError(try request.review(" "))
        let windows = WritingRequest(action: .proofread, text: "helo\r\nworld")
        XCTAssertEqual(try windows.review("Hello\nworld"), "Hello\r\nworld")
        XCTAssertEqual(try windows.review("Hello world"), "Hello world")
        XCTAssertEqual(try windows.review("\"Hello\nworld\""), "Hello\r\nworld")
        XCTAssertEqual(try windows.review("```\nHello\nworld\n```"), "Hello\r\nworld")

        let pathRequest = WritingRequest(action: .shorten, text: "Open /Applications/Reword.app now.")
        let encoded = try pathRequest.encodedSource()
        XCTAssertTrue(encoded.contains("/Applications/Reword.app"))
        XCTAssertFalse(encoded.contains("\\/"))
        XCTAssertEqual(try pathRequest.review("<text>Open /Applications/Reword.app.</text>"), "Open /Applications/Reword.app.")
        XCTAssertEqual(try pathRequest.review("<text>\nOpen /Applications/Reword.app."), "Open /Applications/Reword.app.")
        let emDashRequest = WritingRequest(action: .rephrase, text: "Two people I know are not up for it.")
        XCTAssertEqual(try emDashRequest.review("Two people I know—though approached—aren’t up for it."),
                       "Two people I know, though approached, aren’t up for it.")
    }

    func testTranslationRequiresLanguage() throws {
        XCTAssertThrowsError(try WritingRequest(action: .translate, text: "Hello").validated())
        XCTAssertNoThrow(try WritingRequest(action: .translate, text: "Hello", detail: "Hindi").validated())
    }

    func testGeminiAcceptsCompletedTextAndRejectsPartialOutput() throws {
        let completed = #"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"internal","thought":true},{"text":"Hello."}]}}]}"#
        let truncated = #"{"candidates":[{"finishReason":"MAX_TOKENS","content":{"parts":[{"text":"Hel"}]}}]}"#
        XCTAssertEqual(try Gemini.output(from: Data(completed.utf8)), "Hello.")
        XCTAssertThrowsError(try Gemini.output(from: Data(truncated.utf8)))
    }

    @MainActor
    func testChangingToneUsesOriginalSelectionAndDiscardsOlderRewrite() async {
        let started = expectation(description: "First rewrite started")
        let toneGenerated = expectation(description: "New tone generated")
        let original = "Please send the draft today."
        var requestedText: [String] = []
        var replaced = false
        let selection = Selection(text: original) { _ in
            replaced = true
            return Selection.UndoEdit {}
        }
        let model = PreviewModel(selection: selection) { request in
            requestedText.append(request.text)
            if request.action == .rephrase {
                started.fulfill()
                try? await Task.sleep(for: .seconds(5))
                return "Please forward the draft today."
            }
            toneGenerated.fulfill()
            return "Could you send the draft today? Thanks!"
        }

        model.pick(.rephrase)
        await fulfillment(of: [started], timeout: 2)
        model.changeAction(to: .friendly)
        await fulfillment(of: [toneGenerated], timeout: 2)
        await Task.yield()

        XCTAssertEqual(requestedText, [original, original])
        XCTAssertEqual(model.action, .friendly)
        XCTAssertEqual(model.output, "Could you send the draft today? Thanks!")
        XCTAssertFalse(replaced)
    }

    func testChromeSetupRequiresRegistrationAndAVerifiedConnection() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let app = URL(fileURLWithPath: "/Applications/Reword.app/Contents/MacOS/Reword")
        let manifest = folder.appendingPathComponent("host.json")
        let connection = folder.appendingPathComponent("connection")
        func status() -> ChromeIntegration.SetupStatus {
            ChromeIntegration.status(executable: app, manifest: manifest, connection: connection)
        }

        XCTAssertEqual(status(), .notConfigured)
        let registration: [String: Any] = [
            "name": ChromeIntegration.name, "description": "Reword", "path": app.path,
            "type": "stdio", "allowed_origins": [ChromeIntegration.origin]
        ]
        try JSONSerialization.data(withJSONObject: registration).write(to: manifest)
        XCTAssertEqual(status(), .awaitingExtension)

        try "/tmp/another/Reword".write(to: connection, atomically: true, encoding: .utf8)
        XCTAssertEqual(status(), .awaitingExtension)
        try app.path.write(to: connection, atomically: true, encoding: .utf8)
        XCTAssertEqual(status(), .connected)

        try FileManager.default.removeItem(at: manifest)
        XCTAssertEqual(status(), .notConfigured)
    }

    @MainActor
    func testServiceReadsRichAndUTF16Selections() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let rich = NSAttributedString(string: "Open the guide", attributes: [
            .link: try XCTUnwrap(URL(string: "https://example.com"))
        ])
        let rtf = try rich.data(from: NSRange(location: 0, length: rich.length),
                                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        pasteboard.setData(rtf, forType: .rtf)
        let linkedSelection = try XCTUnwrap(ServiceSelection.read(from: pasteboard))
        XCTAssertEqual(linkedSelection.text, "Open the guide")
        XCTAssertFalse(linkedSelection.allowsReplacement)

        pasteboard.clearContents()
        let utf16 = NSPasteboard.PasteboardType("public.utf16-external-plain-text")
        pasteboard.setData(try XCTUnwrap("हैलो".data(using: .utf16)), forType: utf16)
        XCTAssertEqual(ServiceSelection.read(from: pasteboard)?.text, "हैलो")
        XCTAssertEqual(ServiceSelection.read(from: pasteboard)?.allowsReplacement, true)
    }

    func testServiceIsRegisteredAndEligibleByDefault() throws {
        let services = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "NSServices") as? [[String: Any]])
        XCTAssertEqual(services.count, 1)
        let service = try XCTUnwrap(services.first)
        XCTAssertEqual(service["NSMessage"] as? String, "rewriteSelection")
        XCTAssertNotNil(service["NSRequiredContext"] as? [String: Any])
        let sendTypes = try XCTUnwrap(service["NSSendTypes"] as? [String])
        XCTAssertTrue(sendTypes.contains("public.rtf"))
        XCTAssertTrue(sendTypes.contains("public.utf16-external-plain-text"))
    }

    func testSemanticVersionAndReleaseMatching() throws {
        XCTAssertLessThan(try XCTUnwrap(SemanticVersion("1.0.0")), try XCTUnwrap(SemanticVersion("v1.0.1")))
        XCTAssertEqual(SemanticVersion("v1.2"), SemanticVersion("1.2.0"))
        XCTAssertNil(SemanticVersion("invalid"))

        let json = """
        {
          "tag_name": "v1.1.0",
          "html_url": "https://github.com/example/Reword/releases/tag/v1.1.0",
          "body": "Bug fixes",
          "draft": false,
          "prerelease": false,
          "assets": [
            {"name": "Reword-1.1.0.dmg", "browser_download_url": "https://github.com/example/Reword/releases/download/v1.1.0/Reword-1.1.0.dmg"},
            {"name": "Reword-1.1.0.zip", "browser_download_url": "https://github.com/example/Reword/releases/download/v1.1.0/Reword-1.1.0.zip"}
          ]
        }
        """
        let release = try JSONDecoder().decode(GitHubRelease.self, from: Data(json.utf8))
        let update = try XCTUnwrap(UpdateManager.availableUpdate(from: release, currentVersion: "1.0.0"))
        XCTAssertEqual(update.version, "1.1.0")
        XCTAssertEqual(update.assetName, "Reword-1.1.0.zip")
        XCTAssertNil(UpdateManager.availableUpdate(from: release, currentVersion: "1.1.0"))
    }

    func testSimilarityDetection() {
        let source = "Please allow Accessibility access one final time for Reword."
        XCTAssertTrue(WritingRequest.isTooSimilar("Please enable Accessibility access one last time for Reword.", to: source, action: .shorten))
        XCTAssertFalse(WritingRequest.isTooSimilar("Allow Accessibility access once for Reword.", to: source, action: .shorten))
        XCTAssertTrue(WritingRequest.isTooSimilar("Please allow Accessibility access one final time for Reword.", to: source, action: .rephrase))
        XCTAssertFalse(WritingRequest.isTooSimilar("Grant Accessibility permission to Reword once.", to: source, action: .rephrase))
    }

    @MainActor
    func testRegenerateKeepsHistoryAndAllowsNavigation() async {
        var count = 0
        let selection = Selection(text: "Original text here.")
        let model = PreviewModel(selection: selection) { _ in
            count += 1
            return "Rewrite \(count)"
        }

        model.pick(.rephrase)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.history, ["Rewrite 1"])
        XCTAssertEqual(model.output, "Rewrite 1")

        model.generate(allowImmediateReplace: false)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.history, ["Rewrite 1", "Rewrite 2"])
        XCTAssertEqual(model.historyIndex, 1)
        XCTAssertEqual(model.output, "Rewrite 2")

        model.showPreviousResult()
        XCTAssertEqual(model.historyIndex, 0)
        XCTAssertEqual(model.output, "Rewrite 1")

        model.showNextResult()
        XCTAssertEqual(model.historyIndex, 1)
        XCTAssertEqual(model.output, "Rewrite 2")
    }
}
