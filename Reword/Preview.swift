import AppKit
import SwiftUI

@MainActor
final class PreviewModel: ObservableObject {
    enum Screen {
        case choose
        case configure
        case working
        case result
        case replaced
        case undone
        case problem(WritingIssue, offerAccessibility: Bool = false, offerClipboard: Bool = false)
    }

    @Published var screen: Screen = .choose
    @Published var action: WritingAction?
    @Published var detail = ""
    @Published var output = ""
    @Published private(set) var history: [String] = []
    @Published private(set) var historyIndex = 0
    @Published var notice: String?
    @Published var editing = false

    let selection: Selection?
    @Published private(set) var chainedSource: String?
    private let rewrite: (WritingRequest) async throws -> String

    var sourceText: String { chainedSource ?? selection?.text ?? "" }
    private var requiresPreview = false
    private var undoEdit: Selection.UndoEdit?
    private var generation: Task<Void, Never>?

    var canReplace: Bool {
        guard let selection else { return false }
        return selection.canReplace && selection.text != output
    }

    var displayName: String { action?.title ?? "Writing Tools" }
    var displayIcon: String { action?.icon ?? "pencil.line" }

    var canChangeAction: Bool {
        guard selection != nil, action != nil, !editing else { return false }
        switch screen {
        case .working, .configure, .result, .problem: return true
        case .choose, .replaced, .undone: return false
        }
    }

    init(selection: Selection?, rewrite: @escaping (WritingRequest) async throws -> String = {
        try await EngineManager.configured().rewrite($0)
    }) {
        self.selection = selection
        self.rewrite = rewrite
    }

    var canGoPrevious: Bool { historyIndex > 0 }
    var canGoNext: Bool { historyIndex + 1 < history.count }

    func showPreviousResult() {
        guard canGoPrevious else { return }
        historyIndex -= 1
        output = history[historyIndex]
        notice = nil
    }

    func showNextResult() {
        guard canGoNext else { return }
        historyIndex += 1
        output = history[historyIndex]
        notice = nil
    }

    func pick(_ action: WritingAction) {
        generation?.cancel()
        self.action = action
        detail = ""
        notice = nil
        history = []
        historyIndex = 0
        if action.needsDetail {
            output = ""
            screen = .configure
        } else {
            generate()
        }
    }

    func changeAction(to action: WritingAction) {
        guard canChangeAction, self.action != action else { return }
        requiresPreview = true
        pick(action)
    }

    func showChooser() {
        cancel()
        action = nil
        screen = .choose
    }

    func useOutputAsSource() {
        guard !output.isEmpty else { return }
        cancel()
        chainedSource = output
        history = []
        historyIndex = 0
        action = nil
        notice = nil
        screen = .choose
    }

    func generate(allowImmediateReplace: Bool = true) {
        guard selection != nil, let action else { return }
        generation?.cancel()
        notice = nil
        output = ""
        if allowImmediateReplace {
            history = []
            historyIndex = 0
        }
        screen = .working
        let request = WritingRequest(action: action, text: sourceText, detail: detail, variation: !allowImmediateReplace)
        let shouldReplace = allowImmediateReplace && !requiresPreview &&
            !UserDefaults.standard.bool(forKey: Preferences.preview)
        generation = Task { [weak self, rewrite] in
            do {
                let output = try await rewrite(request)
                guard let self, !Task.isCancelled else { return }
                self.output = output
                if self.history.last != output {
                    self.history.append(output)
                }
                self.historyIndex = max(0, self.history.count - 1)
                screen = .result
                if shouldReplace, canReplace {
                    await replace()
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                screen = .problem(WritingIssue(error.localizedDescription))
            }
        }
    }

    func cancel() { generation?.cancel() }

    func copy() {
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        if clipboard.setString(output, forType: .string) { notice = "Copied" }
        else { notice = "Couldn’t copy the text." }
    }

    func replace() async {
        guard !editing, let selection, canReplace else { return }
        editing = true
        defer { editing = false }
        do {
            undoEdit = try await selection.replace(with: output)
            screen = .replaced
            notice = nil
        } catch { notice = error.localizedDescription }
    }

    func undo() async {
        guard !editing, let undoEdit else { return }
        editing = true
        defer { editing = false }
        do {
            try await undoEdit.undo()
            self.undoEdit = nil
            screen = .undone
            notice = nil
        } catch { notice = error.localizedDescription }
    }
}

struct PreviewView: View {
    @ObservedObject var model: PreviewModel
    var close: () -> Void
    var settings: () -> Void
    var useClipboard: () -> Void = {}
    enum Tab: Hashable {
        case favorites
        case category(WritingCategory)

        var title: String {
            switch self {
            case .favorites: "Favorites"
            case .category(let category):
                switch category {
                case .core: "Core"
                case .tone: "Tone"
                case .format: "Format"
                case .languageAndCustom: "More"
                }
            }
        }
    }

    @FocusState private var detailFocused: Bool
    @State private var showDiff = false
    @State private var selectedTab: Tab = .favorites
    @ObservedObject private var favorites = FavoriteActions.shared

    private var displayedActions: [WritingAction] {
        switch selectedTab {
        case .favorites:
            favorites.actions.isEmpty ? FavoriteActions.defaultFavorites : favorites.actions
        case .category(let category):
            category.actions
        }
    }

    private let languages = [
        "English", "Hindi", "Marathi", "Kannada", "Tamil", "Telugu", "Bengali", "Gujarati",
        "Malayalam", "Punjabi", "Urdu", "Spanish", "French", "German", "Italian",
        "Portuguese", "Dutch", "Russian", "Chinese (Simplified)", "Chinese (Traditional)",
        "Japanese", "Korean", "Arabic", "Turkish", "Vietnamese", "Thai", "Indonesian"
    ]

    private var filteredLanguages: [String] {
        let query = model.detail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        return Array(languages.filter { $0.lowercased().contains(query) && $0.lowercased() != query }.prefix(5))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                actionTitle
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Close")
                .keyboardShortcut(.cancelAction)
                .disabled(model.editing)
            }
            .padding(.bottom, 12)
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)

            if !isChooser {
                Divider()
            }

            content
                .frame(maxWidth: .infinity, alignment: .topLeading)

            if let notice = model.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 8)
            }
            if !isChooser {
                Divider()
                footer
                    .padding(.top, 12)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
            }
        }
        .padding(18)
        .frame(width: 480, alignment: .topLeading)
        .ignoresSafeArea(.container, edges: .top)
    }

    @ViewBuilder
    private var actionTitle: some View {
        if model.canChangeAction {
            Menu {
                if !favorites.actions.isEmpty {
                    Section("Favorites") {
                        ForEach(favorites.actions, content: actionItem)
                    }
                }
                ForEach(WritingCategory.allCases) { category in
                    Section(category.title) {
                        ForEach(category.actions, content: actionItem)
                    }
                }
            } label: {
                titleLabel
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .fixedSize()
            .accessibilityLabel("Writing action")
            .accessibilityValue(model.displayName)
        } else {
            titleLabel
        }
    }

    private var titleLabel: some View {
        HStack(spacing: 8) {
            if model.action == nil {
                Image("StatusMenuIcon")
                    .resizable()
                    .renderingMode(.template)
                    .scaledToFit()
                    .frame(width: 15, height: 15)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: model.displayIcon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            Text(model.displayName).font(.headline)
        }
    }

    private func actionItem(_ action: WritingAction) -> some View {
        Button {
            model.changeAction(to: action)
        } label: {
            Label(action.menuTitle, systemImage: model.action == action ? "checkmark" : action.icon)
        }
    }

    private var isChooser: Bool {
        if case .choose = model.screen { return true }
        return false
    }

    @ViewBuilder
    private var content: some View {
        switch model.screen {
        case .choose:
            VStack(alignment: .leading, spacing: 10) {
                if !model.sourceText.isEmpty {
                    let text = model.sourceText
                    HStack(alignment: .top, spacing: 8) {
                        Text(text)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Selected text: \(text)")
                        Spacer(minLength: 4)
                        Text("\(WritingRequest.wordCount(in: text))w")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        tabPill(.favorites, systemImage: "star.fill")
                        ForEach(WritingCategory.allCases) { category in
                            tabPill(.category(category))
                        }
                    }
                    .padding(.vertical, 2)
                }
                .modifier(HideScrollEdgeEffect())

                ScrollView {
                    actionGrid(displayedActions)
                        .padding(.vertical, 2)
                }
                .frame(maxHeight: 240)
                .modifier(HideScrollEdgeEffect())
            }
            .padding(.top, 16)
        case .configure:
            if let action = model.action {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(action.detailLabel).fontWeight(.medium)
                        Spacer()
                        if action == .translate {
                            Menu {
                                ForEach(languages, id: \.self) { language in
                                    Button(language) {
                                        model.detail = language
                                        model.generate()
                                    }
                                }
                            } label: {
                                Text("Languages")
                                    .font(.caption)
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.visible)
                            .fixedSize()
                        }
                    }
                    TextField(action.detailPlaceholder, text: $model.detail, axis: action == .custom ? .vertical : .horizontal)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(action == .custom ? 3...5 : 1...1)
                        .accessibilityLabel(action.detailLabel)
                        .focused($detailFocused)
                        .onAppear { detailFocused = true }
                    if action == .translate, !filteredLanguages.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(filteredLanguages.enumerated()), id: \.element) { index, language in
                                if index > 0 { Divider() }
                                Button {
                                    model.detail = language
                                    model.generate()
                                } label: {
                                    HStack {
                                        Text(language)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator, lineWidth: 0.5))
                    }
                }
                .padding(.vertical, 14)
            }
        case .working:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Rewriting selection…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 84)
        case .result:
            VStack(alignment: .leading, spacing: 8) {
                if !model.sourceText.isEmpty {
                    let original = model.sourceText
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Original")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                            Spacer()
                            Text("\(WritingRequest.wordCount(in: original)) words")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        if original.count > 220 || original.filter(\.isNewline).count > 3 {
                            ScrollView {
                                Text(original)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(height: 76)
                        } else {
                            Text(original)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(model.action?.title ?? "Rewritten")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(WritingRequest.wordCount(in: model.output)) words")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if model.output.count > 320 || model.output.filter(\.isNewline).count > 5 {
                        ScrollView {
                            rewrittenText
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 170)
                    } else {
                        rewrittenText
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .padding(.vertical, 10)
        case .replaced, .undone:
            VStack(alignment: .leading, spacing: 12) {
                if case .undone = model.screen {
                    Label("Original text restored", systemImage: "arrow.uturn.backward")
                } else {
                    Label("Selection replaced", systemImage: "checkmark.circle")
                }
                ScrollView {
                    Text(displayedText).foregroundStyle(.secondary).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 170)
            }
            .padding(.vertical, 12)
        case .problem(let issue, let offerAccessibility, let offerClipboard):
            VStack(alignment: .leading, spacing: 10) {
                Text(issue.message).fixedSize(horizontal: false, vertical: true)
                if offerAccessibility {
                    Button("Allow Accessibility Access…") { Accessibility.requestPermission() }
                }
                if offerClipboard {
                    Button("Use Copied Text", action: useClipboard)
                }
            }
            .padding(.vertical, 14)
            .task(id: offerAccessibility) {
                guard offerAccessibility else { return }
                while !Task.isCancelled {
                    if Accessibility.isTrusted {
                        model.screen = .problem(WritingIssue("Accessibility access enabled. Select text in an app and press \(HotKey.display) or open Writing Tools again."))
                        return
                    }
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { return }
                }
            }
        }
    }

    @ViewBuilder
    private var rewrittenText: some View {
        Group {
            if showDiff, !model.sourceText.isEmpty, model.sourceText != model.output {
                Text(WritingRequest.attributedDiff(from: model.sourceText, to: model.output))
            } else {
                Text(model.output)
            }
        }
        .textSelection(.enabled)
    }

    private var displayedText: String {
        if case .undone = model.screen { return model.selection?.text ?? "" }
        return model.output
    }

    private var footer: some View {
        HStack(alignment: .center, spacing: 8) {
            switch model.screen {
            case .choose:
                EmptyView()
            case .configure:
                Button("Back") { model.showChooser() }
                Spacer()
                Button("Rewrite") { model.generate() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(model.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            case .working:
                Spacer()
                Button("Cancel", action: close)
            case .result:
                if model.history.count > 1 {
                    HStack(spacing: 4) {
                        Button { model.showPreviousResult() } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .buttonStyle(.borderless)
                        .disabled(!model.canGoPrevious)
                        .accessibilityLabel("Previous rewrite")

                        Text("\(model.historyIndex + 1)/\(model.history.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Button { model.showNextResult() } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .buttonStyle(.borderless)
                        .disabled(!model.canGoNext)
                        .accessibilityLabel("Next rewrite")
                    }
                } else if let text = model.selection?.text {
                    let beforeWords = WritingRequest.wordCount(in: text)
                    let afterWords = WritingRequest.wordCount(in: model.output)
                    if text == model.output {
                        Text("No changes needed")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if beforeWords != afterWords {
                        Text("\(beforeWords) → \(afterWords) words")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if !model.canReplace {
                        Text("Copy available")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Regenerate") { model.generate(allowImmediateReplace: false) }
                if model.sourceText != model.output {
                    Button {
                        showDiff = false
                        model.useOutputAsSource()
                    } label: {
                        Image(systemName: "arrow.up.doc")
                    }
                    .help("Use this rewrite as the new source text")
                    .accessibilityLabel("Use rewrite as source")

                    Toggle("Diff", isOn: $showDiff)
                        .toggleStyle(.button)
                        .controlSize(.regular)
                }
                Button("Copy") { model.copy() }.keyboardShortcut("c", modifiers: [.command, .shift])
                if model.canReplace {
                    Button("Replace") { Task { await model.replace() } }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            case .replaced:
                Spacer()
                Button("Undo") { Task { await model.undo() } }.keyboardShortcut("z", modifiers: .command)
                Button("Done", action: close).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            case .undone:
                Spacer()
                Button("Done", action: close).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            case .problem:
                if model.selection != nil {
                    Button("Settings…", action: settings)
                    Spacer()
                    Button("Regenerate") { model.generate(allowImmediateReplace: false) }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Spacer()
                    Button("Done", action: close).keyboardShortcut(.defaultAction)
                }
            }
        }
        .disabled(model.editing)
    }

    private func tabPill(_ tab: Tab, systemImage: String? = nil) -> some View {
        let selected = selectedTab == tab
        return Button {
            selectedTab = tab
        } label: {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 10))
                }
                Text(tab.title).font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(
                selected ? AnyShapeStyle(Color.accentColor.opacity(0.2)) : AnyShapeStyle(Color.primary.opacity(0.06)),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .foregroundStyle(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
        }
        .buttonStyle(.plain)
    }

    private func actionGrid(_ actions: [WritingAction]) -> some View {
        LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 6) {
            ForEach(actions) { action in
                ActionChooserRow(
                    action: action,
                    isFavorite: favorites.isFavorite(action),
                    showStarBadge: selectedTab != .favorites,
                    pick: { model.pick(action) },
                    toggleFavorite: { favorites.toggle(action) }
                )
            }
        }
    }
}

private struct ActionChooserRow: View {
    let action: WritingAction
    let isFavorite: Bool
    let showStarBadge: Bool
    let pick: () -> Void
    let toggleFavorite: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: pick) {
                HStack(spacing: 8) {
                    Image(systemName: action.icon)
                        .frame(width: 16)
                        .foregroundStyle(.secondary)
                    Text(action.menuTitle)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .frame(height: 36)
                .padding(.leading, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(action == .proofread ? .defaultAction : nil)

            if hovering || (showStarBadge && isFavorite) {
                Button(action: toggleFavorite) {
                    Image(systemName: isFavorite ? "star.fill" : "star")
                        .font(.system(size: 11))
                        .foregroundStyle(isFavorite ? AnyShapeStyle(.yellow) : AnyShapeStyle(.tertiary))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isFavorite ? "Remove from Favorites" : "Add to Favorites")
                .accessibilityLabel(isFavorite ? "Remove \(action.title) from Favorites" : "Add \(action.title) to Favorites")
            }
        }
        .padding(.trailing, 6)
        .background(
            hovering ? Color.primary.opacity(0.11) : Color.primary.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .onHover { hovering = $0 }
        .contextMenu {
            Button(isFavorite ? "Remove from Favorites" : "Add to Favorites", action: toggleFavorite)
        }
    }
}

private struct HideScrollEdgeEffect: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.scrollEdgeEffectHidden(true, for: .all)
        } else {
            content
        }
    }
}
