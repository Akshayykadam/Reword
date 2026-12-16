import SwiftUI

@main
struct RewordiOSApp: App {
    init() {
        Preferences.register()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .defaultAppStorage(RewordStorage.defaults)
        }
    }
}

private struct ContentView: View {
    var body: some View {
        TabView {
            RewriteEditorView()
                .tabItem {
                    Label("Rewrite", systemImage: "wand.and.sparkles")
                }
            IOSSettingsView()
                .tabItem {
                    Label("Settings", systemImage: "gearshape")
                }
        }
    }
}

private struct RewriteEditorView: View {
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

    @State private var inputText = ""
    @State private var selectedTab: Tab = .favorites
    @State private var activeAction: WritingAction?
    @State private var configuringAction: WritingAction?
    @State private var detail = ""
    @State private var history: [String] = []
    @State private var historyIndex = 0
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var copiedNotice = false
    @State private var showDiff = false
    @FocusState private var editorFocused: Bool
    @ObservedObject private var favorites = FavoriteActions.shared
    @AppStorage(Preferences.engine, store: RewordStorage.defaults) private var engine = EngineMode.automatic

    private var currentOutput: String {
        guard history.indices.contains(historyIndex) else { return "" }
        return history[historyIndex]
    }

    private var displayedActions: [WritingAction] {
        switch selectedTab {
        case .favorites:
            favorites.actions.isEmpty ? FavoriteActions.defaultFavorites : favorites.actions
        case .category(let category):
            category.actions
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        HStack(spacing: 8) {
                            Image("StatusMenuIcon")
                                .resizable()
                                .renderingMode(.template)
                                .scaledToFit()
                                .frame(width: 18, height: 18)
                                .foregroundStyle(.secondary)
                            Text("Reword")
                                .font(.title2.weight(.bold))
                        }
                        Spacer()
                        Button {
                            cycleEngine()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: engineIcon)
                                    .font(.caption.weight(.semibold))
                                Text(engine.rawValue)
                                    .font(.subheadline.weight(.medium))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Writing engine: \(engine.rawValue). Tap to switch.")
                    }

                    sourceCard

                    if let configuringAction {
                        configureCard(for: configuringAction)
                    }

                    if isWorking {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Rewriting with \(activeAction?.title ?? "Reword")…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.red)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }

                    if !currentOutput.isEmpty {
                        resultCard
                    }

                    toolsSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(Color(.systemGroupedBackground))
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private var sourceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Source Text")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    if let pasted = UIPasteboard.general.string { inputText = pasted }
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if !inputText.isEmpty {
                    Button("Clear", role: .destructive) {
                        inputText = ""
                        history = []
                        errorMessage = nil
                        configuringAction = nil
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            TextEditor(text: $inputText)
                .focused($editorFocused)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 120)
                .overlay(alignment: .topLeading) {
                    if inputText.isEmpty {
                        Text("Paste or type text to rewrite…")
                            .foregroundStyle(.tertiary)
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }

            if !inputText.isEmpty {
                HStack {
                    Spacer()
                    Text("\(WritingRequest.wordCount(in: inputText)) words")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var toolsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    tabPill(.favorites, systemImage: "star.fill")
                    ForEach(WritingCategory.allCases) { category in
                        tabPill(.category(category))
                    }
                }
            }
            .modifier(HideScrollEdgeEffect())

            LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 8) {
                ForEach(displayedActions) { action in
                    Button {
                        pick(action)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: action.icon)
                                .font(.system(size: 14, weight: .medium))
                                .frame(width: 18)
                                .foregroundStyle(.secondary)
                            Text(action.menuTitle)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if case .category = selectedTab, favorites.isFavorite(action) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.yellow)
                            }
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 44)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(activeAction == action
                                      ? Color.accentColor.opacity(0.18)
                                      : Color(.secondarySystemGroupedBackground))
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isWorking)
                    .contextMenu {
                        Button {
                            favorites.toggle(action)
                        } label: {
                            Label(favorites.isFavorite(action) ? "Remove from Favorites" : "Add to Favorites",
                                  systemImage: favorites.isFavorite(action) ? "star.slash" : "star")
                        }
                    }
                }
            }
        }
    }

    private let languages = [
        "English", "Hindi", "Marathi", "Kannada", "Tamil", "Telugu", "Bengali", "Gujarati",
        "Malayalam", "Punjabi", "Urdu", "Spanish", "French", "German", "Italian",
        "Portuguese", "Dutch", "Russian", "Chinese (Simplified)", "Chinese (Traditional)",
        "Japanese", "Korean", "Arabic", "Turkish", "Vietnamese", "Thai", "Indonesian"
    ]

    private var filteredLanguages: [String] {
        let query = detail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        return Array(languages.filter { $0.lowercased().contains(query) && $0.lowercased() != query }.prefix(5))
    }

    private func configureCard(for action: WritingAction) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(action.detailLabel)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if action == .translate {
                    Menu {
                        ForEach(languages, id: \.self) { language in
                            Button(language) {
                                detail = language
                                configuringAction = nil
                                runRewrite(action: action, variation: false)
                            }
                        }
                    } label: {
                        Label("Languages", systemImage: "chevron.down")
                            .font(.caption.weight(.medium))
                    }
                }
            }

            TextField(action.detailPlaceholder, text: $detail)
                .textFieldStyle(.roundedBorder)

            if action == .translate, !filteredLanguages.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(filteredLanguages.enumerated()), id: \.element) { index, language in
                        if index > 0 { Divider() }
                        Button {
                            detail = language
                            configuringAction = nil
                            runRewrite(action: action, variation: false)
                        } label: {
                            HStack {
                                Text(language)
                                    .font(.subheadline)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            HStack {
                Button("Cancel") { configuringAction = nil }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Spacer()
                Button("Rewrite") {
                    configuringAction = nil
                    runRewrite(action: action, variation: false)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var resultCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if let activeAction {
                    Label(activeAction.title, systemImage: activeAction.icon)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                let before = WritingRequest.wordCount(in: inputText)
                let after = WritingRequest.wordCount(in: currentOutput)
                if before != after {
                    Text("\(before) → \(after) words")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if inputText != currentOutput {
                    Button {
                        showDiff.toggle()
                    } label: {
                        Label("Diff", systemImage: "highlighter")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .tint(showDiff ? .accentColor : .secondary)
                    .controlSize(.small)
                }
            }

            Group {
                if showDiff, inputText != currentOutput {
                    Text(WritingRequest.attributedDiff(from: inputText, to: currentOutput))
                } else {
                    Text(currentOutput)
                }
            }
            .font(.body)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                if history.count > 1 {
                    HStack(spacing: 4) {
                        Button {
                            if historyIndex > 0 { historyIndex -= 1 }
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .disabled(historyIndex == 0)
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Text("\(historyIndex + 1)/\(history.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Button {
                            if historyIndex + 1 < history.count { historyIndex += 1 }
                        } label: {
                            Image(systemName: "chevron.right")
                        }
                        .disabled(historyIndex + 1 >= history.count)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Button {
                    if let activeAction { runRewrite(action: activeAction, variation: true) }
                } label: {
                    Label("Regenerate", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isWorking)

                Button {
                    inputText = currentOutput
                    history = []
                    historyIndex = 0
                    activeAction = nil
                    showDiff = false
                } label: {
                    Label("Use", systemImage: "arrow.up.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Replace source text with result")

                Spacer()

                ShareLink(item: currentOutput) {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(copiedNotice ? "Copied" : "Copy") {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    UIPasteboard.general.string = currentOutput
                    copiedNotice = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedNotice = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func tabPill(_ tab: Tab, systemImage: String? = nil) -> some View {
        let selected = selectedTab == tab
        return Button {
            UISelectionFeedbackGenerator().selectionChanged()
            selectedTab = tab
        } label: {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 11))
                }
                Text(tab.title).font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                selected ? AnyShapeStyle(Color.accentColor.opacity(0.2)) : AnyShapeStyle(Color(.secondarySystemGroupedBackground)),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .foregroundStyle(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
        }
        .buttonStyle(.plain)
    }

    private var engineIcon: String {
        switch engine {
        case .onDevice: "cpu"
        case .cloud: "cloud"
        case .automatic: "sparkles"
        }
    }

    private func cycleEngine() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        switch engine {
        case .automatic: engine = .cloud
        case .cloud: engine = .onDevice
        case .onDevice: engine = .automatic
        }
    }

    private func pick(_ action: WritingAction) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        editorFocused = false
        errorMessage = nil
        guard !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = "Paste or type some text first."
            return
        }
        activeAction = action
        if action.needsDetail {
            detail = ""
            configuringAction = action
        } else {
            configuringAction = nil
            runRewrite(action: action, variation: false)
        }
    }

    private func runRewrite(action: WritingAction, variation: Bool) {
        editorFocused = false
        errorMessage = nil
        if !variation {
            history = []
            historyIndex = 0
        }
        isWorking = true
        let request = WritingRequest(action: action, text: inputText, detail: detail, variation: variation)
        Task {
            defer { isWorking = false }
            do {
                let result = try await EngineManager.configured().rewrite(request)
                if history.last != result { history.append(result) }
                historyIndex = max(0, history.count - 1)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                errorMessage = error.localizedDescription
            }
        }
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

private struct IOSSettingsView: View {
    @AppStorage(Preferences.engine, store: RewordStorage.defaults) private var engine = EngineMode.automatic
    @AppStorage(Preferences.fallback, store: RewordStorage.defaults) private var fallback = true
    @State private var key = ""
    @State private var hasKey = false
    @State private var editingKey = false
    @State private var keyError: String?
    @State private var onDeviceReason = OnDevice.unavailableReason
    @ObservedObject private var favorites = FavoriteActions.shared

    var body: some View {
        NavigationStack {
            Form {
                Section("Keyboard Setup") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("1. Open **Settings → General → Keyboard → Keyboards**")
                        Text("2. Tap **Add New Keyboard…** and choose **Reword**")
                        Text("3. Tap **Reword** and turn on **Allow Full Access** for Cloud Gemini & shared settings")
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                    Button("Open iOS Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }

                Section("Writing Engine") {
                    Picker("Engine", selection: $engine) {
                        ForEach(EngineMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    if engine == .automatic {
                        Toggle("Allow Cloud Fallback", isOn: $fallback)
                    }
                    if engine != .cloud {
                        Label(onDeviceReason ?? "On-device processing is available.",
                              systemImage: onDeviceReason == nil ? "checkmark.shield" : "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Gemini API Key") {
                    if hasKey, !editingKey {
                        HStack(spacing: 10) {
                            Label {
                                Text("API key saved")
                                    .font(.subheadline)
                            } icon: {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            }
                            Spacer()
                            Button("Change") {
                                key = ""
                                keyError = nil
                                editingKey = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("Remove", role: .destructive) {
                                do {
                                    try APIKey.remove()
                                    key = ""
                                    hasKey = false
                                    editingKey = false
                                    keyError = nil
                                } catch { keyError = error.localizedDescription }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    } else {
                        SecureField("Paste your Gemini API key", text: $key)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        HStack {
                            Text("Used for Cloud and Automatic fallback")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if hasKey {
                                Button("Cancel") {
                                    key = ""
                                    keyError = nil
                                    editingKey = false
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            Button("Save") {
                                let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !trimmed.isEmpty else { return }
                                do {
                                    try APIKey.save(trimmed)
                                    key = ""
                                    hasKey = true
                                    editingKey = false
                                    keyError = nil
                                } catch { keyError = error.localizedDescription }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    if let keyError {
                        Text(keyError).font(.caption).foregroundStyle(.red)
                    }
                }

                Section("Favorite Tools") {
                    ForEach(WritingAction.allCases) { action in
                        Button {
                            favorites.toggle(action)
                        } label: {
                            HStack {
                                Label(action.title, systemImage: action.icon)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: favorites.isFavorite(action) ? "star.fill" : "star")
                                    .foregroundStyle(favorites.isFavorite(action) ? .yellow : .secondary)
                            }
                        }
                    }
                }
            }
            .contentMargins(.top, 12, for: .scrollContent)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                onDeviceReason = OnDevice.unavailableReason
                hasKey = (try? APIKey.read()) != nil
            }
        }
    }
}
