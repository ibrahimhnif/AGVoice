import AGVoiceCore
import AppKit
import Foundation

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: DictationCoordinator!
    private var menuBarController: MenuBarController!
    private var floatingHUDController: FloatingHUDController!
    private var settingsWindowController: SettingsWindowController!

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let settings = AppSettings()
        let coordinator = DictationCoordinator(settings: settings)
        self.coordinator = coordinator

        let settingsController = SettingsWindowController(coordinator: coordinator)
        self.settingsWindowController = settingsController

        self.floatingHUDController = FloatingHUDController(coordinator: coordinator)
        self.menuBarController = MenuBarController(coordinator: coordinator) { tab in
            settingsController.show(tab: tab)
        }

        coordinator.onOpenPermissionsRequested = { [weak settingsController] in
            settingsController?.show(tab: .permissions)
        }

        coordinator.start()

        // If permissions or agy auth aren't ready yet, show the Setup tab automatically.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            self.coordinator.refreshPermissions()
            if self.coordinator.needsSetup {
                self.settingsWindowController.show(tab: .permissions)
            }
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        coordinator?.shutdown()
    }
}
