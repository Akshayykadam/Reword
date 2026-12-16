import AppIntents

extension WritingAction: AppEnum {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Writing Action"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .proofread: "Proofread", .rephrase: "Rephrase", .simplify: "Simplify",
        .shorten: "Shorten", .elaborate: "Elaborate", .improveFlow: "Improve Flow",
        .activeVoice: "Active Voice", .deJargon: "De-jargon",
        .professional: "Professional", .friendly: "Friendly", .casual: "Casual",
        .confident: "Confident", .executive: "Executive (BLUF)", .diplomatic: "Diplomatic",
        .persuasive: "Persuasive", .formal: "Formal", .supportive: "Supportive",
        .humanized: "Humanized", .genZ: "Gen Z", .emojify: "Emojify",
        .bulletPoints: "Bullet Points", .actionItems: "Action Items",
        .emailDraft: "Email Draft", .summary: "Summary",
        .translate: "Translate", .custom: "Custom Rewrite"
    ]
}

struct RewriteTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Rewrite Text"
    static let description = IntentDescription("Rewrite text using the writing engine configured in Reword Settings.")
    static let openAppWhenRun = false

    @Parameter(title: "Text")
    var text: String

    @Parameter(title: "Action", default: .proofread)
    var action: WritingAction

    @Parameter(title: "Target Language or Custom Instructions")
    var detail: String?

    static var parameterSummary: some ParameterSummary {
        Summary("\(\.$action) \(\.$text)") { \.$detail }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard UserDefaults.standard.bool(forKey: Preferences.shortcuts) else {
            throw WritingIssue("Enable Siri and Shortcuts actions in Reword Settings.")
        }
        let result = try await EngineManager.configured().rewrite(
            WritingRequest(action: action, text: text, detail: detail ?? "")
        )
        return .result(value: result)
    }
}
