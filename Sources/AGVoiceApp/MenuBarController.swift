import AGVoiceCore
import AppKit
import Combine
import Foundation

@MainActor
public final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let coordinator: DictationCoordinator
    private let onOpenSettings: (SettingsTab) -> Void
    private var cancellables: Set<AnyCancellable> = []

    public init(coordinator: DictationCoordinator, onOpenSettings: @escaping (SettingsTab) -> Void) {
        self.coordinator = coordinator
        self.onOpenSettings = onOpenSettings
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        updateIcon()
        observeState()
    }

    private func observeState() {
        coordinator.$hudPhase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)

        coordinator.$engineStatus
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)

        coordinator.settings.$engine
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)

        coordinator.$hasGeminiAPIKey
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)

        coordinator.$conversationState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)

        coordinator.$bleRemoteConnected
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }

        let symbolName: String
        var tintColor: NSColor? = nil

        switch coordinator.hudPhase {
        case .recording:
            symbolName = "waveform.circle.fill"
            tintColor = .systemRed
        case .transcribing:
            symbolName = "ellipsis.circle.fill"
            tintColor = .systemBlue
        default:
            if coordinator.isConversationActive {
                switch coordinator.conversationState {
                case .speaking:
                    symbolName = "waveform.circle.fill"
                    tintColor = .systemRed
                case .countdown:
                    symbolName = "paperplane.circle.fill"
                    tintColor = .systemOrange
                case .paused, .pausedByManual:
                    symbolName = "pause.circle.fill"
                    tintColor = .systemYellow
                default:
                    symbolName = "pin.circle.fill"
                    tintColor = .systemGreen
                }
            } else if coordinator.settings.engine == .geminiLive {
                symbolName = coordinator.hasGeminiAPIKey ? "mic.fill" : "exclamationmark.triangle"
                tintColor = coordinator.hasGeminiAPIKey ? nil : .systemOrange
            } else if case .error = coordinator.engineStatus {
                symbolName = "exclamationmark.triangle"
                tintColor = .systemOrange
            } else {
                symbolName = "mic.fill"
                tintColor = nil
            }
        }

        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "AGVoice")?
            .withSymbolConfiguration(config) {
            if let tintColor {
                image.isTemplate = false
                button.contentTintColor = tintColor
            } else {
                image.isTemplate = true
                button.contentTintColor = nil
            }
            button.image = image
        } else {
            button.title = "AG"
        }
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        // 1. Engine Status
        let statusTitle: String
        if coordinator.settings.engine == .geminiLive {
            if coordinator.hasGeminiAPIKey {
                statusTitle = "● Live · \(coordinator.settings.geminiLiveModelId)"
            } else {
                statusTitle = "⚠ Gemini Live · Set API Key in Settings"
            }
        } else {
            switch coordinator.engineStatus {
            case .ready:
                let activeModelName = coordinator.availableModels
                    .first(where: { $0.modelId == coordinator.settings.modelId })?.name
                    ?? coordinator.settings.modelId
                statusTitle = "● ACP · \(activeModelName)"
            case .starting:
                statusTitle = "○ Starting Antigravity ACP…"
            case .stopped:
                statusTitle = "○ Engine Stopped"
            case .error(let msg):
                let short = msg.count > 44 ? String(msg.prefix(42)) + "…" : msg
                statusTitle = "⚠ \(short)"
            }
        }
        let statusEntry = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusEntry.isEnabled = false
        menu.addItem(statusEntry)

        // 1b. BLE Remote Hardware Status & Submenu
        let remoteTitle: String
        if coordinator.bleRemoteConnected {
            if let pct = coordinator.bleRemoteBattery {
                remoteTitle = "● Remote · \(coordinator.bleRemote.deviceName ?? "AGVoice-Remote") (\(pct)%)"
            } else {
                remoteTitle = "● Remote · \(coordinator.bleRemote.deviceName ?? "AGVoice-Remote")"
            }
        } else {
            remoteTitle = "○ Remote · \(coordinator.bleRemoteStatus)"
        }
        let remoteMenuItem = NSMenuItem(title: remoteTitle, action: nil, keyEquivalent: "")
        let remoteSubmenu = NSMenu()

        let enableRemoteItem = NSMenuItem(
            title: "Auto-Connect AGVoice Remote (BLE)",
            action: #selector(handleToggleBLERemote),
            keyEquivalent: ""
        )
        enableRemoteItem.target = self
        enableRemoteItem.state = coordinator.settings.bleRemoteEnabled ? .on : .off
        remoteSubmenu.addItem(enableRemoteItem)

        let reconnectItem = NSMenuItem(
            title: "Reconnect Remote",
            action: #selector(handleReconnectBLERemote),
            keyEquivalent: ""
        )
        reconnectItem.target = self
        remoteSubmenu.addItem(reconnectItem)

        let testChimeItem = NSMenuItem(
            title: "Test Remote Chime",
            action: #selector(handleTestBLERemoteChime),
            keyEquivalent: ""
        )
        testChimeItem.target = self
        testChimeItem.isEnabled = coordinator.bleRemoteConnected
        remoteSubmenu.addItem(testChimeItem)

        remoteSubmenu.addItem(.separator())

        let configRemoteItem = NSMenuItem(
            title: "Configure Remote & TTS Hook…",
            action: #selector(handleOpenRemoteSettings),
            keyEquivalent: ""
        )
        configRemoteItem.target = self
        remoteSubmenu.addItem(configRemoteItem)

        if coordinator.bleRemoteConnected, let telem = coordinator.bleRemoteTelemetry {
            let infoStr = String(format: "Gain %.1fx · Vol %d%% · PTT %@", telem.micGain, telem.speakerVolume, telem.pttMode.apiName)
            let infoItem = NSMenuItem(title: infoStr, action: nil, keyEquivalent: "")
            infoItem.isEnabled = false
            remoteSubmenu.addItem(infoItem)
        }

        remoteMenuItem.submenu = remoteSubmenu
        menu.addItem(remoteMenuItem)

        // 2. Manual Start / Stop Dictation & Hands-Free Conversation Mode
        let actionTitle = coordinator.isRecording
            ? "Stop & Transcribe"
            : "Start Dictation (\(coordinator.settings.shortcut.displayString))"
        let toggleItem = NSMenuItem(title: actionTitle, action: #selector(handleToggleDictation), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let convTitle: String
        if coordinator.isConversationActive {
            let target = coordinator.pinnedTargetName ?? "Target"
            convTitle = "Stop Live Chat (📌 \(target))"
        } else {
            let hint = coordinator.settings.conversationShortcut?.displayString
                ?? "2× \(coordinator.settings.shortcut.displayString)"
            convTitle = "Start Live Chat (\(hint))"
        }
        let convItem = NSMenuItem(title: convTitle, action: #selector(handleToggleConversation), keyEquivalent: "")
        convItem.target = self
        menu.addItem(convItem)

        if coordinator.isConversationActive {
            let isPaused: Bool
            if case .paused = coordinator.conversationState { isPaused = true } else { isPaused = false }
            let pauseItem = NSMenuItem(
                title: isPaused ? "Resume Live Chat" : "Pause Live Chat",
                action: #selector(handlePauseResumeConversation),
                keyEquivalent: ""
            )
            pauseItem.target = self
            menu.addItem(pauseItem)

            let repinItem = NSMenuItem(title: "Re-pin Focused Textbox", action: #selector(handleRepinTarget), keyEquivalent: "")
            repinItem.target = self
            menu.addItem(repinItem)
        }

        menu.addItem(.separator())

        // 3. Engine Switcher
        let engineHeader = NSMenuItem(title: "Engine", action: nil, keyEquivalent: "")
        engineHeader.isEnabled = false
        menu.addItem(engineHeader)

        for eng in TranscriptionEngine.allCases {
            let item = NSMenuItem(title: eng.displayName, action: #selector(handleSelectEngine(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = eng.rawValue
            item.state = (coordinator.settings.engine == eng) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        // 4. Mode selection
        let modeHeader = NSMenuItem(title: "Transcription Mode", action: nil, keyEquivalent: "")
        modeHeader.isEnabled = false
        menu.addItem(modeHeader)

        for mode in TranscriptionMode.allCases {
            let item = NSMenuItem(title: mode.displayName, action: #selector(handleSelectMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (coordinator.settings.mode == mode) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        // 5. Model submenu (engine-aware)
        let modelSubmenuItem = NSMenuItem(title: "Model", action: nil, keyEquivalent: "")
        let modelSubmenu = NSMenu()
        if coordinator.settings.engine == .geminiLive {
            let liveModels = coordinator.geminiLiveModels.isEmpty
                ? [ACPModelInfo(modelId: AppSettings.defaultGeminiLiveModelId, name: AppSettings.defaultGeminiLiveModelId)]
                : coordinator.geminiLiveModels
            for model in liveModels {
                let item = NSMenuItem(title: model.name, action: #selector(handleSelectLiveModel(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = model.modelId
                item.state = (coordinator.settings.geminiLiveModelId == model.modelId) ? .on : .off
                modelSubmenu.addItem(item)
            }
        } else {
            let models = coordinator.availableModels.isEmpty
                ? [
                    ACPModelInfo(modelId: "gemini-4-hydrogen-low", name: "Gemini 4 Hydrogen (Low) — Fast"),
                    ACPModelInfo(modelId: "gemini-4-carbon-low", name: "Gemini 4 Carbon (Low)"),
                    ACPModelInfo(modelId: "gemini-4-neon-low", name: "Gemini 4 Neon (Low)")
                ]
                : coordinator.availableModels

            for model in models {
                let item = NSMenuItem(title: model.name, action: #selector(handleSelectACPModel(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = model.modelId
                item.state = (coordinator.settings.modelId == model.modelId) ? .on : .off
                modelSubmenu.addItem(item)
            }
        }
        modelSubmenuItem.submenu = modelSubmenu
        menu.addItem(modelSubmenuItem)

        // 6. Recent History submenu
        let historyMenuItem = NSMenuItem(title: "Recent History", action: nil, keyEquivalent: "")
        let historyMenu = NSMenu()
        if coordinator.history.isEmpty {
            let emptyItem = NSMenuItem(title: "No transcriptions yet", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            historyMenu.addItem(emptyItem)
        } else {
            for (idx, entry) in coordinator.history.enumerated() {
                let item = NSMenuItem(
                    title: entry.menuPreview,
                    action: #selector(handleCopyHistory(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.tag = idx
                historyMenu.addItem(item)
            }
        }
        historyMenuItem.submenu = historyMenu
        menu.addItem(historyMenuItem)

        menu.addItem(.separator())

        // 7. Restart / Refresh Engine, Settings, Quit
        let restartTitle = coordinator.settings.engine == .geminiLive ? "Refresh Gemini Live Models" : "Restart Antigravity Engine"
        let restartItem = NSMenuItem(title: restartTitle, action: #selector(handleRestartEngine), keyEquivalent: "")
        restartItem.target = self
        menu.addItem(restartItem)

        let settingsItem = NSMenuItem(title: "Settings & API Key…", action: #selector(handleOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit AGVoice", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func handleToggleDictation() {
        coordinator.toggleManualRecording()
    }

    @objc private func handleToggleBLERemote() {
        coordinator.settings.bleRemoteEnabled.toggle()
    }

    @objc private func handleReconnectBLERemote() {
        coordinator.reconnectBLERemote()
    }

    @objc private func handleTestBLERemoteChime() {
        coordinator.testBLERemoteChime()
    }

    @objc private func handleOpenRemoteSettings() {
        onOpenSettings(.remote)
    }

    @objc private func handleToggleConversation() {
        coordinator.toggleConversationMode()
    }

    @objc private func handlePauseResumeConversation() {
        if case .paused = coordinator.conversationState {
            coordinator.resumeConversation()
        } else {
            coordinator.pauseConversation()
        }
    }

    @objc private func handleRepinTarget() {
        coordinator.repinConversationTarget()
    }

    @objc private func handleSelectEngine(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let eng = TranscriptionEngine(rawValue: raw) else { return }
        coordinator.settings.engine = eng
        if eng == .geminiLive && !coordinator.hasGeminiAPIKey {
            onOpenSettings(.permissions)
        }
    }

    @objc private func handleSelectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = TranscriptionMode(rawValue: raw) else { return }
        coordinator.settings.mode = mode
    }

    @objc private func handleSelectACPModel(_ sender: NSMenuItem) {
        guard let modelId = sender.representedObject as? String else { return }
        coordinator.settings.modelId = modelId
    }

    @objc private func handleSelectLiveModel(_ sender: NSMenuItem) {
        guard let modelId = sender.representedObject as? String else { return }
        coordinator.settings.geminiLiveModelId = modelId
    }

    @objc private func handleCopyHistory(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx >= 0 && idx < coordinator.history.count else { return }
        coordinator.copyHistoryItem(coordinator.history[idx])
    }

    @objc private func handleRestartEngine() {
        coordinator.restartEngine()
    }

    @objc private func handleOpenSettings() {
        onOpenSettings(.general)
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
