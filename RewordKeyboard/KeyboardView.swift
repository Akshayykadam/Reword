import SwiftUI
import UIKit

@MainActor
final class KeyboardModel: ObservableObject {
    enum Screen {
        case choose
        case configure(WritingAction)
        case working(WritingAction)
        case result(WritingAction)
        case replaced(WritingAction)
        case error(String)
    }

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

        var icon: String {
            switch self {
            case .favorites: "star"
            case .category(let category):
                switch category {
                case .core: "text.badge.checkmark"
                case .tone: "theatermasks"
                case .format: "list.bullet.rectangle"
                case .languageAndCustom: "translate"
                }
            }
        }
    }

    @Published var screen: Screen = .choose
    @Published var selectedTab: Tab = .favorites
    @Published var sourceText = ""
    @Published var usingClipboard = false
    @Published var history: [String] = []
    @Published var historyIndex = 0
    @Published var needsGlobeButton = true
    @Published var notice: String?

    var onNextKeyboard: (() -> Void)?
    var onDismissKeyboard: (() -> Void)?
    var onReadProxy: (() -> String)?
    var onReplaceProxy: ((String, String) -> Bool)?
    var hasFullAccessProvider: (() -> Bool)?

    private var activeTask: Task<Void, Never>?
    private var lastDetail = ""
    private var replacedOriginal: String?
    private var replacedText: String?

    var currentOutput: String {
        guard history.indices.contains(historyIndex) else { return "" }
        return history[historyIndex]
    }

    var canGoPrevious: Bool { historyIndex > 0 }
    var canGoNext: Bool { historyIndex + 1 < history.count }

    func refreshFromProxy() {
        guard !usingClipboard else { return }
        if case .choose = screen {
            sourceText = onReadProxy?() ?? ""
        }
    }

    func useClipboard() {
        haptic()
        if let pasted = UIPasteboard.general.string, !pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sourceText = pasted
            usingClipboard = true
            notice = nil
        } else {
            notice = hasFullAccessProvider?() == false
                ? "Turn on Allow Full Access in Keyboard Settings to read the clipboard."
                : "Clipboard is empty."
        }
    }

    func useFieldText() {
        haptic()
        usingClipboard = false
        sourceText = onReadProxy?() ?? ""
        notice = nil
    }

    func pick(_ action: WritingAction) {
        haptic()
        if sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sourceText = onReadProxy?() ?? ""
        }
        guard !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            screen = .error("Type or paste some text first, then tap a Reword tool.")
            return
        }
        if action.needsDetail {
            screen = .configure(action)
        } else {
            run(action, detail: "", variation: false)
        }
    }

    private static let lastLanguageKey = "reword.keyboard.lastLanguage"
    private static let lastCustomKey = "reword.keyboard.lastCustom"

    var lastLanguage: String? {
        RewordStorage.defaults.string(forKey: Self.lastLanguageKey)
    }

    var lastCustomPreset: String? {
        RewordStorage.defaults.string(forKey: Self.lastCustomKey)
    }

    func run(_ action: WritingAction, detail: String, variation: Bool) {
        haptic()
        activeTask?.cancel()
        lastDetail = detail
        if !detail.isEmpty {
            if action == .translate { RewordStorage.defaults.set(detail, forKey: Self.lastLanguageKey) }
            if action == .custom { RewordStorage.defaults.set(detail, forKey: Self.lastCustomKey) }
        }
        if !variation {
            history = []
            historyIndex = 0
        }
        screen = .working(action)
        let request = WritingRequest(action: action, text: sourceText, detail: detail, variation: variation)
        activeTask = Task {
            do {
                let output = try await EngineManager.configured().rewrite(request)
                guard !Task.isCancelled else { return }
                if history.last != output { history.append(output) }
                historyIndex = max(0, history.count - 1)
                screen = .result(action)
                notify(.success)
            } catch {
                guard !Task.isCancelled else { return }
                notify(.error)
                if hasFullAccessProvider?() == false {
                    screen = .error("Enable Allow Full Access in Settings → Keyboards → Reword to use Cloud Gemini or shared settings.")
                } else if OnDevice.unavailableReason != nil, (try? APIKey.read()) == nil {
                    screen = .error("On-device AI isn’t available on this device/simulator. Add your Gemini API key in the Reword app’s Settings tab.")
                } else {
                    screen = .error(error.localizedDescription)
                }
            }
        }
    }

    func regenerate(_ action: WritingAction) {
        run(action, detail: lastDetail, variation: true)
    }

    func showPrevious() {
        guard canGoPrevious else { return }
        selectionHaptic()
        historyIndex -= 1
    }

    func showNext() {
        guard canGoNext else { return }
        selectionHaptic()
        historyIndex += 1
    }

    func replace(_ action: WritingAction) {
        haptic()
        let output = currentOutput
        guard !output.isEmpty else { return }
        if onReplaceProxy?(sourceText, output) == true {
            replacedOriginal = sourceText
            replacedText = output
            screen = .replaced(action)
            notify(.success)
        } else {
            notify(.warning)
            notice = "Couldn’t replace directly. Use Copy instead."
        }
    }

    func undo(_ action: WritingAction) {
        haptic()
        guard let original = replacedOriginal, let replaced = replacedText else { return }
        if onReplaceProxy?(replaced, original) == true {
            sourceText = original
            screen = .result(action)
        }
    }

    func copyOutput() {
        haptic()
        UIPasteboard.general.string = currentOutput
        notice = "Copied"
    }

    func backToChooser() {
        haptic()
        activeTask?.cancel()
        notice = nil
        screen = .choose
        refreshFromProxy()
    }

    func haptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func selectionHaptic() {
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        UINotificationFeedbackGenerator().notificationOccurred(type)
    }
}

struct KeyboardView: View {
    @ObservedObject var model: KeyboardModel
    @ObservedObject private var favorites = FavoriteActions.shared

    private let languages = ["Hindi", "Marathi", "Spanish", "French", "German", "Chinese", "Japanese", "Arabic", "Portuguese", "Korean"]
    private let customPresets = [
        "Make it shorter and punchier",
        "Make it more polite and tactful",
        "Fix grammar and improve clarity",
        "Turn into concise bullet points"
    ]

    var body: some View {
        VStack(spacing: 8) {
            header
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var header: some View {
        HStack(spacing: 4) {
            switch model.screen {
            case .choose:
                tabIcon(.favorites)
                ForEach(WritingCategory.allCases) { category in
                    tabIcon(.category(category))
                }

                if model.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.usingClipboard {
                    Button {
                        model.haptic()
                        if model.usingClipboard { model.useFieldText() } else { model.useClipboard() }
                    } label: {
                        Image(systemName: model.usingClipboard ? "text.cursor" : "doc.on.clipboard")
                            .font(.system(size: 17, weight: .regular))
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(model.usingClipboard ? "Use Field Text" : "Paste from Clipboard")
                }
            case .configure(let action), .working(let action), .result(let action), .replaced(let action):
                Button { model.backToChooser() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15, weight: .semibold))
                        Text(action.title)
                            .font(.headline)
                    }
                    .padding(.horizontal, 6)
                }
                .buttonStyle(.plain)
                Spacer()
                if case .result = model.screen {
                    let before = WritingRequest.wordCount(in: model.sourceText)
                    let after = WritingRequest.wordCount(in: model.currentOutput)
                    if before != after {
                        Text("\(before) → \(after) words")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            case .error:
                Button { model.backToChooser() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15, weight: .semibold))
                        Text("Reword")
                            .font(.headline)
                    }
                    .padding(.horizontal, 6)
                }
                .buttonStyle(.plain)
                Spacer()
            }

            if model.needsGlobeButton {
                Button {
                    model.haptic()
                    model.onNextKeyboard?()
                } label: {
                    Image(systemName: "globe")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next Keyboard")
            }

            Button {
                model.haptic()
                model.onDismissKeyboard?()
            } label: {
                Image(systemName: "keyboard.chevron.compact.down")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Minimize Keyboard")
        }
        .frame(height: 44)
        .padding(.horizontal, 6)
        .zIndex(1)
    }

    private var isChooser: Bool {
        if case .choose = model.screen { return true }
        return false
    }

    @ViewBuilder
    private var content: some View {
        switch model.screen {
        case .choose:
            VStack(spacing: 10) {
                if let notice = model.notice {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
                actionGrid
            }
        case .configure(let action):
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    let recent = action == .translate ? model.lastLanguage : model.lastCustomPreset
                    if let recent, !recent.isEmpty {
                        Button {
                            model.run(action, detail: recent, variation: false)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.caption)
                                Text("Recent: \(recent)")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 40)
                        }
                        .buttonStyle(KeycapButtonStyle())
                    }

                    if action == .custom {
                        Button {
                            if let copied = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !copied.isEmpty {
                                model.run(action, detail: copied, variation: false)
                            } else {
                                model.screen = .error("Copy an instruction first, or pick a preset below.")
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "doc.on.clipboard")
                                    .font(.caption)
                                Text("Use Copied Instruction")
                                    .font(.subheadline.weight(.medium))
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 40)
                        }
                        .buttonStyle(KeycapButtonStyle())
                    }

                    Text(action == .translate ? "Choose a language" : "Choose an instruction")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 8) {
                        ForEach(action == .translate ? languages : customPresets, id: \.self) { item in
                            Button {
                                model.run(action, detail: item, variation: false)
                            } label: {
                                Text(item)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                            }
                            .buttonStyle(KeycapButtonStyle())
                        }
                    }
                }
            }
        case .working:
            VStack(spacing: 12) {
                Spacer()
                ProgressView()
                    .controlSize(.regular)
                Text("Rewriting…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        case .result(let action):
            VStack(spacing: 10) {
                ScrollView {
                    Text(model.currentOutput)
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 12))

                HStack(spacing: 8) {
                    if model.history.count > 1 {
                        HStack(spacing: 4) {
                            Button { model.showPrevious() } label: {
                                Image(systemName: "chevron.left")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(width: 32, height: 36)
                            }
                            .disabled(!model.canGoPrevious)
                            .buttonStyle(KeycapButtonStyle())

                            Text("\(model.historyIndex + 1)/\(model.history.count)")
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 2)

                            Button { model.showNext() } label: {
                                Image(systemName: "chevron.right")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(width: 32, height: 36)
                            }
                            .disabled(!model.canGoNext)
                            .buttonStyle(KeycapButtonStyle())
                        }
                    }

                    Button { model.regenerate(action) } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(KeycapButtonStyle())

                    Spacer()

                    Button {
                        model.copyOutput()
                    } label: {
                        Text(model.notice == "Copied" ? "Copied" : "Copy")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                    }
                    .buttonStyle(KeycapButtonStyle())

                    Button {
                        model.replace(action)
                    } label: {
                        Text("Replace")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .frame(height: 36)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        case .replaced(let action):
            VStack(spacing: 12) {
                Spacer()
                Label("Replaced", systemImage: "checkmark.circle.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.green)
                HStack(spacing: 12) {
                    Button { model.undo(action) } label: {
                        Text("Undo")
                            .font(.subheadline.weight(.medium))
                            .frame(minWidth: 84)
                            .frame(height: 36)
                            .padding(.horizontal, 12)
                    }
                    .buttonStyle(KeycapButtonStyle())

                    Button { model.backToChooser() } label: {
                        Text("Done")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(minWidth: 84)
                            .frame(height: 36)
                            .padding(.horizontal, 12)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
        case .error(let message):
            VStack(spacing: 12) {
                Spacer()
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                Button("Back") { model.backToChooser() }
                    .font(.subheadline.weight(.medium))
                    .frame(height: 36)
                    .buttonStyle(KeycapButtonStyle(compact: true))
                Spacer()
            }
        }
    }

    private var sourcePreview: some View {
        HStack(spacing: 8) {
            Text(model.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                 ? (model.notice ?? "Type in the field or tap Paste…")
                 : model.sourceText.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.footnote)
                .foregroundStyle(model.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .tertiary : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func tabIcon(_ tab: KeyboardModel.Tab) -> some View {
        let selected = model.selectedTab == tab
        return Button {
            model.selectionHaptic()
            model.selectedTab = tab
        } label: {
            Image(systemName: tab.icon)
                .symbolVariant(selected ? .fill : .none)
                .font(.system(size: 17, weight: selected ? .semibold : .regular))
                .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
                .contentShape(Rectangle())
                .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityLabel(tab.title)
    }

    private var displayedActions: [WritingAction] {
        switch model.selectedTab {
        case .favorites:
            favorites.actions.isEmpty ? FavoriteActions.defaultFavorites : favorites.actions
        case .category(let category):
            category.actions
        }
    }

    private var actionGrid: some View {
        ScrollView {
            LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 8) {
                ForEach(displayedActions) { action in
                    Button {
                        model.pick(action)
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: action.icon)
                                .font(.system(size: 15, weight: .regular))
                                .frame(width: 20)
                                .foregroundStyle(.secondary)
                            Text(action.menuTitle)
                                .font(.system(size: 16, weight: .regular))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if case .category = model.selectedTab, favorites.isFavorite(action) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.yellow)
                            }
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 56)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(KeycapButtonStyle())
                    .contextMenu {
                        Button {
                            model.selectionHaptic()
                            favorites.toggle(action)
                        } label: {
                            Label(favorites.isFavorite(action) ? "Remove from Favorites" : "Add to Favorites",
                                  systemImage: favorites.isFavorite(action) ? "star.slash" : "star")
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
        .clipped()
        .modifier(HideScrollEdgeEffect())
    }
}

private struct HideScrollEdgeEffect: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.scrollEdgeEffectHidden(true, for: .all)
        } else {
            content
        }
    }
}

private struct KeycapButtonStyle: ButtonStyle {
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, compact ? 10 : 0)
            .padding(.vertical, compact ? 4 : 0)
            .background(
                RoundedRectangle(cornerRadius: compact ? 8 : 12, style: .continuous)
                    .fill(configuration.isPressed
                          ? Color(uiColor: .systemFill)
                          : Color(uiColor: .secondarySystemGroupedBackground))
            )
            .shadow(color: .black.opacity(0.16), radius: 0.5, x: 0, y: 1)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}
