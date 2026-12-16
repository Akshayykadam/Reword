import AppKit

@main
enum RewordApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let origin = CommandLine.arguments.dropFirst().first ?? ""
        let fromChrome = origin.hasPrefix("chrome-extension://")
        if fromChrome && origin != ChromeIntegration.origin { return }
        let delegate = AppDelegate(chrome: fromChrome ? ChromeBridge() : nil)
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
