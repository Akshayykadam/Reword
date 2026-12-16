import AppKit
import ServiceManagement
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let hotKey = HotKey()
    private var hotKeyAvailable = false
    private var statusItem: NSStatusItem?
    private var rewriteMenu: NSMenu?
    private var previewPanel: NSPanel?
    private var preview: PreviewModel?
    private var settings: NSWindow?
    private var lastForegroundApplication: NSRunningApplication?
    private let chrome: ChromeBridge?

    init(chrome: ChromeBridge? = nil) {
        self.chrome = chrome
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Preferences.register()
        if ProcessInfo.processInfo.environment["REWORD_UNIT_TEST"] == "1" { return }
        installMainMenu()
        if let chrome {
            chrome.start { [weak self] in self?.openChromePreview($0) }
            return
        }
        refreshHotKey()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(foregroundOrShortcutChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(foregroundOrShortcutChanged(_:)),
            name: ChromeIntegration.shortcutUpdated, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(favoritesChanged(_:)),
            name: FavoriteActions.didChangeNotification, object: nil)
        installStatusMenu()
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        UpdateManager.shared.checkInBackgroundIfNeeded()

        if !UserDefaults.standard.bool(forKey: Preferences.started) {
            UserDefaults.standard.set(true, forKey: Preferences.started)
            if SMAppService.mainApp.status == .notRegistered {
                do { try SMAppService.mainApp.register() }
                catch { showSettings(loginError: error.localizedDescription) }
            }
            if settings == nil { showSettings() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        hotKey.unregister()
        preview?.cancel()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    @objc private func foregroundOrShortcutChanged(_ notification: Notification) {
        refreshHotKey()
    }

    private func refreshHotKey() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if let frontmost, frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            lastForegroundApplication = frontmost
        }
        let chromeIsActive = frontmost?.bundleIdentifier == ChromeIntegration.bundleIdentifier
        if chromeIsActive, ChromeIntegration.handlesShortcut {
            hotKey.pause()
            hotKeyAvailable = true
        } else {
            hotKeyAvailable = hotKey.register()
        }
    }

    private func installStatusMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(named: "StatusMenuIcon")
        item.button?.setAccessibilityLabel("Reword")
        item.button?.toolTip = "Reword"
        let menu = NSMenu()
        let open = menu.addItem(withTitle: "Writing Tools…", action: #selector(openWritingTools), keyEquivalent: "")
        open.target = self
        if hotKeyAvailable {
            open.keyEquivalent = "w"
            open.keyEquivalentModifierMask = [.option, .shift]
        }

        menu.addItem(.separator())
        let actions = NSMenu()
        rewriteMenu = actions
        rebuildRewriteMenu()
        let rewrite = menu.addItem(withTitle: "Rewrite Selection", action: nil, keyEquivalent: "")
        rewrite.submenu = actions
        menu.addItem(.separator())
        menu.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Quit Reword", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    @objc private func favoritesChanged(_ notification: Notification) {
        rebuildRewriteMenu()
    }

    private func rebuildRewriteMenu() {
        guard let actions = rewriteMenu else { return }
        actions.removeAllItems()
        let favorites = FavoriteActions.shared.actions
        if !favorites.isEmpty {
            let header = NSMenuItem(title: "Favorites", action: nil, keyEquivalent: "")
            header.isEnabled = false
            actions.addItem(header)
            for action in favorites {
                actions.addItem(menuItem(for: action))
            }
            actions.addItem(.separator())
        }
        for category in WritingCategory.allCases {
            let submenu = NSMenu()
            for action in category.actions {
                submenu.addItem(menuItem(for: action))
            }
            let item = NSMenuItem(title: category.title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            actions.addItem(item)
        }
    }

    private func menuItem(for action: WritingAction) -> NSMenuItem {
        let entry = NSMenuItem(title: action.menuTitle, action: #selector(runMenuAction(_:)), keyEquivalent: "")
        entry.target = self
        entry.representedObject = action
        entry.image = NSImage(systemSymbolName: action.icon, accessibilityDescription: nil)
        return entry
    }

    private func installMainMenu() {
        let main = NSMenu()
        let application = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = NSMenu()
        appMenu.addItem(services)
        NSApp.servicesMenu = services.submenu
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Reword", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        application.submenu = appMenu
        main.addItem(application)

        let edit = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        for (title, selector, key) in [
            ("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
            ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")
        ] {
            editMenu.addItem(withTitle: title, action: NSSelectorFromString(selector), keyEquivalent: key)
        }
        edit.submenu = editMenu
        main.addItem(edit)
        NSApp.mainMenu = main
    }

    @objc func openWritingTools() { openSelection(action: nil) }

    @objc private func runMenuAction(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? WritingAction else { return }
        openSelection(action: action)
    }

    private func activeSelection() -> Selection? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return Selection.capture(in: app)
    }

    private func openSelection(action: WritingAction?) {
        if preview?.editing == true { return }
        let selection = activeSelection()
        let model = PreviewModel(selection: selection)
        let frontmost = NSWorkspace.shared.frontmostApplication
        let sourceApp = frontmost?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            ? lastForegroundApplication : frontmost
        if selection == nil, sourceApp?.bundleIdentifier == ChromeIntegration.bundleIdentifier,
           ChromeIntegration.status == .connected {
            let instruction = ChromeIntegration.handlesShortcut
                ? "Press \(HotKey.display) in Chrome or right-click selected text and choose Reword."
                : "In Chrome, right-click selected text and choose Reword."
            model.action = action
            model.screen = .problem(WritingIssue(instruction), offerClipboard: true)
        } else if selection == nil {
            let needsPermission = !Accessibility.isTrusted
            let issue = WritingIssue(needsPermission
                ? "Allow Accessibility access to use Reword on selected text with \(HotKey.display)."
                : "Select text in a supported application, then open Writing Tools again.")
            model.screen = .problem(issue, offerAccessibility: needsPermission)
        } else if let action {
            model.pick(action)
        }
        showPreview(model)
    }

    @objc(rewriteSelection:userData:error:)
    func rewriteSelection(_ pasteboard: NSPasteboard, userData: String?,
                          error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let source = ServiceSelection.read(from: pasteboard) else {
            error.pointee = "Reword needs a text selection." as NSString
            return
        }
        guard preview?.editing != true else {
            error.pointee = "Reword is applying another edit." as NSString
            return
        }
        let focused = source.allowsReplacement ? activeSelection() : nil
        let selection = TextEdit.matches(focused?.text, source.text) ? focused : Selection(text: source.text)
        showPreview(PreviewModel(selection: selection))
    }

    private func openChromePreview(_ message: ChromeBridge.Message) {
        guard preview == nil, let chrome else { return }
        guard let text = message.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            NSApp.terminate(nil)
            return
        }
        let selection: Selection
        if message.editable == true {
            selection = Selection(text: text) { replacement in
                try await chrome.edit("replace", text: replacement)
                return Selection.UndoEdit { try await chrome.edit("undo") }
            }
        } else {
            selection = Selection(text: text)
        }
        showPreview(PreviewModel(selection: selection))
    }

    private func showPreview(_ model: PreviewModel) {
        closePreview()
        preview = model
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 220),
                            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = "Reword"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        panel.contentMinSize = NSSize(width: 480, height: 120)
        panel.contentMaxSize = NSSize(width: 480, height: 520)
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }

        let view = PreviewView(model: model, close: { [weak self] in self?.dismissPreview() },
                               settings: { [weak self] in self?.closePreview(); self?.showSettings() },
                               useClipboard: { [weak self] in self?.openClipboard(action: model.action) })
        let material = NSVisualEffectView(frame: .zero)
        material.material = .windowBackground
        material.blendingMode = .behindWindow
        material.state = .active
        panel.contentView = material
        let host = NSHostingView(rootView: view)
        host.sizingOptions = [.minSize, .intrinsicContentSize, .maxSize]
        host.translatesAutoresizingMaskIntoConstraints = false
        material.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: material.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: material.trailingAnchor),
            host.topAnchor.constraint(equalTo: material.topAnchor),
            host.bottomAnchor.constraint(equalTo: material.bottomAnchor)
        ])
        panel.setContentSize(host.fittingSize)
        position(panel, near: model.selection?.anchor)
        previewPanel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    private func position(_ panel: NSPanel, near anchor: CGRect?) {
        let pointer = NSEvent.mouseLocation
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        let selection = anchor.map { CGRect(x: $0.minX, y: primaryTop - $0.maxY, width: $0.width, height: $0.height) }
        let point = selection.map { CGPoint(x: $0.midX, y: $0.midY) } ?? pointer
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ??
                NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame.insetBy(dx: 10, dy: 10)
        let width = panel.frame.width
        let height = panel.frame.height
        let x = selection?.minX ?? (point.x - width / 2)
        let below = (selection?.minY ?? point.y) - height - 10
        let y = below < visible.minY ? (selection?.maxY ?? point.y) + 10 : below
        panel.setFrameOrigin(CGPoint(x: max(visible.minX, min(visible.maxX - width, x)),
                                     y: max(visible.minY, min(visible.maxY - height, y))))
    }

    private func openClipboard(action: WritingAction?) {
        guard let text = NSPasteboard.general.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            preview?.notice = "Copy some text first."
            return
        }
        let model = PreviewModel(selection: Selection(text: text))
        if let action { model.pick(action) }
        showPreview(model)
    }

    private func dismissPreview() {
        closePreview()
        if chrome != nil { NSApp.terminate(nil) }
    }

    private func closePreview() {
        preview?.cancel()
        preview = nil
        previewPanel?.orderOut(nil)
        previewPanel = nil
    }

    @objc private func openSettings() { showSettings() }

    @objc private func checkForUpdates() {
        Task { await UpdateManager.shared.checkForUpdates(userInitiated: true) }
    }

    private func showSettings(loginError: String? = nil) {
        if settings == nil {
            let controller = NSHostingController(rootView: SettingsView(hotKeyAvailable: hotKeyAvailable, initialLoginError: loginError))
            let window = NSWindow(contentViewController: controller)
            window.title = "Reword Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            settings = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settings?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === settings { settings = nil }
    }
}


@MainActor
struct ServiceSelection {
    let text: String
    let allowsReplacement: Bool

    static func read(from pasteboard: NSPasteboard) -> Self? {
        let legacyText = NSPasteboard.PasteboardType("NSStringPboardType")
        let legacyRTF = NSPasteboard.PasteboardType("NSRTFPboardType")
        let utf16 = NSPasteboard.PasteboardType("public.utf16-external-plain-text")

        let richData = pasteboard.data(forType: .rtf) ?? pasteboard.data(forType: legacyRTF)
        let rich = richData.flatMap {
            try? NSAttributedString(data: $0, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                    documentAttributes: nil)
        }
        let plainText = pasteboard.string(forType: .string) ?? pasteboard.string(forType: legacyText)
            ?? pasteboard.data(forType: utf16).flatMap { String(data: $0, encoding: .utf16) }
        guard let text = plainText ?? rich?.string,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        // A plain-text replacement would discard embedded links or attachments.
        var allowsReplacement = richData == nil || rich != nil
        if let rich {
            rich.enumerateAttributes(in: NSRange(location: 0, length: rich.length)) { attributes, _, stop in
                if attributes[.link] != nil || attributes[.attachment] != nil {
                    allowsReplacement = false
                    stop.pointee = true
                }
            }
        }
        return Self(text: text, allowsReplacement: allowsReplacement)
    }
}
