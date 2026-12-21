import AGVoiceCore
import AppKit
import Foundation

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: DictationCoordinator!
    private var skydiveCoordinator: SkydiveCoordinator!
    private var menuBarController: MenuBarController!
    private var floatingHUDController: FloatingHUDController!
    private var skydiveHUDController: SkydiveHUDController!
    private var settingsWindowController: SettingsWindowController!

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let settings = AppSettings()
        let coordinator = DictationCoordinator(settings: settings)
        let skydive = SkydiveCoordinator(settings: settings, permissions: coordinator.permissions)
        self.coordinator = coordinator
        self.skydiveCoordinator = skydive

        let settingsController = SettingsWindowController(coordinator: coordinator, skydive: skydive)
        self.settingsWindowController = settingsController

        self.floatingHUDController = FloatingHUDController(coordinator: coordinator)
        self.skydiveHUDController = SkydiveHUDController(skydive: skydive) { [weak coordinator] in
            coordinator?.geminiLiveModels ?? []
        }
        self.menuBarController = MenuBarController(coordinator: coordinator, skydive: skydive) { tab in
            settingsController.show(tab: tab)
        }

        skydive.onRequestStopDictation = { [weak coordinator] in
            if coordinator?.isRecording == true {
                coordinator?.cancelRecording()
            }
            if coordinator?.isConversationActive == true {
                coordinator?.stopConversationMode()
            }
        }
        skydive.onOpenSetupRequested = { [weak settingsController] in
            settingsController?.show(tab: .permissions)
        }

        coordinator.onOpenPermissionsRequested = { [weak settingsController] in
            settingsController?.show(tab: .permissions)
        }

        coordinator.start()

        // If permissions or agy auth aren't ready yet, show the Setup tab automatically.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            self.coordinator.refreshPermissions()
            self.skydiveCoordinator.refreshPermissions()
            if self.coordinator.needsSetup {
                self.settingsWindowController.show(tab: .permissions)
            }
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        skydiveCoordinator?.stopSession()
        coordinator?.shutdown()
    }
}
