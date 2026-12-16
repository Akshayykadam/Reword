import AppKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @AppStorage(Preferences.engine) private var engine = EngineMode.onDevice
    @AppStorage(Preferences.fallback) private var fallback = false
    @AppStorage(Preferences.preview) private var preview = true
    @AppStorage(Preferences.shortcuts) private var shortcuts = false
    @State private var key = ""
    @State private var hasKey = false
    @State private var editingKey = false
    @State private var trusted = Accessibility.isTrusted
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?
    @State private var keyError: String?
    @State private var chromeError: String?
    @State private var chromeStatus = ChromeIntegration.status
    @State private var onDeviceReason = OnDevice.unavailableReason
    @ObservedObject private var updater = UpdateManager.shared
    var hotKeyAvailable: Bool
    var initialLoginError: String?

    var body: some View {
        Form {
            Section("Writing engine") {
                Picker(selection: $engine) {
                    ForEach(EngineMode.allCases) { mode in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(mode.rawValue).fontWeight(.medium)
                            Text(mode.summary).font(.subheadline).foregroundStyle(.secondary)
                        }
                        .tag(mode)
                    }
                } label: {
                    Text("Writing engine")
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()

                if engine == .automatic {
                    Toggle("Allow cloud fallback", isOn: $fallback)
                    if fallback {
                        Text("If on-device processing is unavailable or can’t handle a selection, Reword sends it to Google.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if engine != .cloud {
                    Label(onDeviceReason ?? "On-device processing is available.",
                          systemImage: onDeviceReason == nil ? "checkmark.shield" : "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Gemini API key") {
                if hasKey, !editingKey {
                    LabeledContent {
                        HStack(spacing: 8) {
                            Button("Change") {
                                key = ""
                                keyError = nil
                                editingKey = true
                            }
                            Button("Remove", role: .destructive, action: removeKey)
                        }
                    } label: {
                        setupCheckmark("API key stored in Keychain")
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        SecureField("Paste your Gemini API key", text: $key)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Gemini API key")
                            .onSubmit(saveKey)
                        HStack {
                            Text("Stored securely in macOS Keychain")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if hasKey {
                                Button("Cancel") {
                                    key = ""
                                    keyError = nil
                                    editingKey = false
                                }
                            }
                            Button("Save Key", action: saveKey)
                                .buttonStyle(.borderedProminent)
                                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
                if let keyError { Text(keyError).font(.caption).foregroundStyle(.red) }
            }

            Section("Workflow") {
                LabeledContent("Keyboard shortcut") {
                    Text(hotKeyAvailable ? HotKey.display : "Unavailable")
                        .font(.system(.body, design: .monospaced))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 5))
                        .accessibilityLabel(hotKeyAvailable ? "Option Shift W" : "Shortcut unavailable")
                }
                Toggle("Launch at login", isOn: Binding(
                    get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                    set: updateLogin
                ))
                if loginStatus == .requiresApproval {
                    Button("Allow in System Settings") { SMAppService.openSystemSettingsLoginItems() }
                }
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
                Toggle("Preview before replacing text", isOn: $preview)
                Toggle("Enable Siri and Shortcuts actions", isOn: $shortcuts)
            }

            Section("Google Chrome") {
                LabeledContent("Right-click writing tools") {
                    switch chromeStatus {
                    case .connected:
                        setupCheckmark("Connected")
                    case .awaitingExtension:
                        Button("Finish Setup…", action: setupChrome)
                    case .notConfigured:
                        Button("Set Up Chrome…", action: setupChrome)
                    }
                }
                if chromeStatus == .awaitingExtension {
                    Text("In Chrome Extensions, turn on Developer mode and choose Load unpacked, or reload Reword if it’s already listed.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let chromeError { Text(chromeError).font(.caption).foregroundStyle(.red) }
            }

            Section("Accessibility") {
                LabeledContent("Read and replace text in Mac apps") {
                    if trusted {
                        setupCheckmark("Allowed")
                    } else {
                        Button("Open Accessibility…") { Accessibility.requestPermission() }
                    }
                }
                if !trusted {
                    Text("If Reword is already switched on, remove its entry and add Reword again from Applications.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Updates") {
                LabeledContent("Version \(updater.currentVersion)") {
                    switch updater.status {
                    case .checking:
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Checking…").foregroundStyle(.secondary)
                        }
                    case .installing:
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Installing…").foregroundStyle(.secondary)
                        }
                    case .available(let update):
                        Button("Install \(update.version)…") { updater.install(update) }
                    default:
                        Button("Check for Updates…") {
                            Task { await updater.checkForUpdates(userInitiated: true) }
                        }
                    }
                }
                if case .upToDate = updater.status {
                    Text("Reword is up to date.").font(.caption).foregroundStyle(.secondary)
                } else if case .unconfigured = updater.status {
                    Text("GitHub repository not configured yet.").font(.caption).foregroundStyle(.secondary)
                } else if case .failed(let message) = updater.status {
                    Text(message).font(.caption).foregroundStyle(.red)
                }
            }
            .task {
                while !Task.isCancelled {
                    refreshSetupStatus()
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { return }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 510)
        .frame(minHeight: 430, idealHeight: 640)
        .onAppear {
            if loginError == nil { loginError = initialLoginError }
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onDisappear { key = "" }
    }

    private func setupCheckmark(_ title: String) -> some View {
        Label {
            Text(title).foregroundStyle(.secondary)
        } icon: {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        }
    }

    private func setupChrome() {
        do {
            let folder = try ChromeIntegration.install()
            NSWorkspace.shared.activateFileViewerSelecting([folder])
            if let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome"),
               let extensions = URL(string: "chrome://extensions") {
                NSWorkspace.shared.open([extensions], withApplicationAt: chrome,
                                        configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            }
            chromeStatus = ChromeIntegration.status
            chromeError = nil
        } catch {
            chromeError = error.localizedDescription
        }
    }

    private func refreshSetupStatus() {
        trusted = Accessibility.isTrusted
        chromeStatus = ChromeIntegration.status
    }

    private func refresh() {
        refreshSetupStatus()
        loginStatus = SMAppService.mainApp.status
        onDeviceReason = OnDevice.unavailableReason
        // Checking status should never reveal the saved key in the interface.
        do { hasKey = try APIKey.read() != nil }
        catch { keyError = error.localizedDescription }
    }

    private func saveKey() {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        guard value.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else {
            keyError = "The API key contains unsupported characters."
            return
        }
        do {
            try APIKey.save(value)
            hasKey = true
            editingKey = false
            key = ""
            keyError = nil
        } catch { keyError = error.localizedDescription }
    }

    private func removeKey() {
        do {
            try APIKey.remove()
            hasKey = false
            editingKey = false
            key = ""
            keyError = nil
        } catch { keyError = error.localizedDescription }
    }

    private func updateLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch { loginError = error.localizedDescription }
        loginStatus = SMAppService.mainApp.status
    }
}
