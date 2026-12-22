// Entry point: menu bar panel, Settings window, Add Headphones window. Shown only in the menu bar (LSUIElement in Info.plist).
import AppKit
import BlueBloomEngine
import SwiftUI

@main
struct BlueBloomApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // macOS only lays an app out from right to left when AppleTextDirection is set; a right-to-left localization alone doesn't
        // do it. Set in the argument domain, so nothing is saved: AppKit ignores it as a registered default (tested on macOS 27.3)
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        if Locale.Language(identifier: language).characterDirection == .rightToLeft {
            var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            arguments["AppleTextDirection"] = true
            UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environment(appDelegate.model)
        } label: {
            MenuBarLabel()
                .environment(appDelegate.model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(appDelegate.model)
        }

        Window(Text("Add Headphones"), id: "pairing") {
            PairingView()
                .environment(appDelegate.model)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window(Text("Plugin Studio"), id: "plugin-studio") {
            PluginStudioWindow()
                .environment(appDelegate.model)
        }
        .defaultSize(width: 1080, height: 700)
        .defaultPosition(.center)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var terminationSignal: DispatchSourceSignal?
    private var welcomeWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // kill/pkill (SIGTERM) also takes the normal quit path: close the stream, hand back the headphones and sound output (the install script relies on this to replace the running version)
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        // Can't terminate directly in a main-queue callback: terminateLater starts a nested event loop here, but the main queue is busy running this callback and can't re-enter,
        // and the stream-close callback and timeout are both queued on the main queue, so they never run (observed hang 2026-10-13 19:46:59). Start it from a run loop timer instead
        source.setEventHandler {
            MainActor.assumeIsolated { NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0) }
        }
        source.resume()
        terminationSignal = source
        // The About pane's "Welcome Notes…" must also open in demo mode, so hook it up before the early return for demo mode
        model.openWelcome = { [weak self] in self?.showWelcome() }
        if Snapshot.isActive {
            UserDefaults.standard.removePersistentDomain(forName: "app.bluebloom.snapshot")
            Snapshot.run(model: model)
            return
        }
        if model.noticePending { showWelcome() }
    }

    // First-run notice window (a menu bar app has no main window, so an AppKit window hosts it); if closed without accepting, it can be reopened from the setup checklist
    private func showWelcome() {
        if welcomeWindow == nil {
            let view = WelcomeView(close: { [weak self] in self?.welcomeWindow?.close() }).environment(model)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = String(localized: "Welcome to Blue Bloom")
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            welcomeWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        welcomeWindow?.makeKeyAndOrderFront(nil)
    }

    // Close the stream and hand the headphones and sound output back to macOS before quitting
    // Plugin files (.bbplugin, see Info.plist) opened in Finder
    func application(_ application: NSApplication, open urls: [URL]) {
        guard !Snapshot.isActive else { return }
        model.openPluginFiles(urls)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.prepareForQuit {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

// Menu bar icon (template images from App/MenuBarIcons): a filled flower with the headphones cut out while streaming,
// an outlined flower with small headphones when connected, otherwise just the outlined flower; optionally with the codec
// name or live bitrate
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let name: String = {
            switch model.status {
            case .streaming: return "MenuBarStreaming"
            case .idle: return "MenuBarConnected"
            default: return "MenuBarDisconnected"
            }
        }()
        let alert = model.hasCriticalAlert
        HStack(spacing: 3) {
            Image(nsImage: alert ? Self.iconWithDot(name) : Self.icon(name))
            if model.isStreaming {
                switch model.settings.menuBarStyle {
                case .codec: Text(verbatim: Format.codecName(model.configuration?.codec))
                case .bitrate: Text(verbatim: Format.kbps(model.liveKbps)).monospacedDigit()
                case .icon: EmptyView()
                }
            }
        }
        .opacity(model.settings.enabled ? 1 : 0.55)
        .accessibilityLabel(alert ? Text("Blue Bloom, an automatic headphone command didn't take effect") : Text(verbatim: "Blue Bloom"))
    }

    // NSImage(named:) picks up the 1x and 2x PNGs; template so macOS tints it for the menu bar appearance
    private static func icon(_ name: String) -> NSImage {
        let image = NSImage(named: name) ?? NSImage()
        image.isTemplate = true
        image.size = NSSize(width: 18, height: 18)
        return image
    }

    // A critical automatic command didn't take effect (AppModel.hasCriticalAlert): a 5 pt solid amber dot in the icon's
    // bottom right corner, cut out of the flower with a 1 pt gap so it reads as separate. Amber cannot be part of a template
    // image, so the flower is drawn in the menu bar's label color when the image is drawn (the drawing handler runs with
    // the menu bar's appearance, light or dark) and the image is not a template
    private static func iconWithDot(_ name: String) -> NSImage {
        let base = icon(name)
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect)
            NSColor.labelColor.set()
            rect.fill(using: .sourceAtop)
            let dot = NSRect(x: rect.maxX - 5, y: rect.minY, width: 5, height: 5)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1, dy: -1)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}
