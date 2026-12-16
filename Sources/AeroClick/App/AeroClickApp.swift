import AppKit
import Foundation
import OSLog

@MainActor
final class AeroClickAppDelegate: NSObject, NSApplicationDelegate {
    private static let logger = Logger(subsystem: "com.local.aeroclick", category: "App")
    private var overlayController: OverlayPanelController?
    private var menuBarController: MenuBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let config: AppConfig
        do {
            config = try AppConfigStore.load()
        } catch {
            Self.logger.error("Failed to load config, falling back to defaults: \(String(describing: error), privacy: .public)")
            config = .default
        }
        let overlay = OverlayPanelController()
        let menuBar = MenuBarController(overlayController: overlay, config: config)

        self.overlayController = overlay
        self.menuBarController = menuBar
    }

    func applicationWillTerminate(_ notification: Notification) {
        overlayController?.clearAll()
    }
}

@main
@MainActor
enum AeroClickApp {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AeroClickAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
