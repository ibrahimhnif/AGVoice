import AGVoiceCore
import AppKit
import Combine
import Foundation

public enum SkydiveSessionState: Equatable {
    case inactive
    case connecting
    case listening
    case speaking
    case working(String)
    case sleeping
    case error(String)

    public var isVisible: Bool {
        self != .inactive
    }

    public var isConnected: Bool {
        switch self {
        case .listening, .speaking, .working:
            return true
        default:
            return false
        }
    }
}

@MainActor
public final class SkydiveCoordinator: ObservableObject {
    public let settings: AppSettings
    public let permissions: PermissionsManager

    @Published public private(set) var state: SkydiveSessionState = .inactive
    @Published public private(set) var isMuted: Bool = false
    @Published public private(set) var lastUserTranscript: String = ""
    @Published public private(set) var lastAssistantTranscript: String = ""
    @Published public private(set) var costStats: SkydiveCostStats = SkydiveCostStats()
    @Published public private(set) var screenRecordingGranted: Bool = false
    @Published public private(set) var hardwareAECActive: Bool = false

    public var onRequestStopDictation: (() -> Void)?
    public var onOpenSetupRequested: (() -> Void)?

    private let liveClient = SkydiveLiveClient()
    private let duplexAudio = SkydiveDuplexAudioEngine()
    private let screenCapture = ScreenCaptureHelper()
    private let actionExecutor = DesktopActionExecutor()
    private let highlightOverlay = ScreenHighlightOverlayController()

    private var lastDisplayFrame: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private var lastSentFingerprint: ScreenFrameFingerprint?
    private var toolStepsThisTurn: Int = 0
    private var lastActivityAt: Date = Date()
    private var lastSnapshotSentAt: Date = .distantPast
    private var lastSnapshotAppBundleId: String?
    private var isCapturingSnapshot: Bool = false
    private var sentSnapshotForCurrentUtterance: Bool = false
    private var idleWatchdogTimer: Timer?
    private var autopilotFrameTimer: Timer?
    private var globalEscMonitor: Any?
    private var localEscMonitor: Any?
    private var activeSessionToken: UUID?

    public init(settings: AppSettings, permissions: PermissionsManager) {
        self.settings = settings
        self.permissions = permissions
        self.screenRecordingGranted = permissions.isScreenRecordingGranted()
    }

    public var isActive: Bool {
        state != .inactive
    }

    public func refreshPermissions() {
        screenRecordingGranted = permissions.isScreenRecordingGranted()
    }

    public func toggleSession(discoveredLiveModels: [ACPModelInfo] = []) {
        if isActive {
            stopSession()
        } else {
            startSession(discoveredLiveModels: discoveredLiveModels)
        }
    }

    public func toggleMute() {
        isMuted.toggle()
        if !isMuted {
            touchActivity()
        }
    }

    /// Manually interrupts assistant speech (handy when Speaker Echo Guard is ON).
    public func interruptAssistant() {
        duplexAudio.flushPlaybackForBargeIn()
        touchActivity()
        if case .speaking = state {
            state = .listening
        }
    }

    public func switchMode(to newMode: SkydiveMode, discoveredLiveModels: [ACPModelInfo] = []) {
        guard settings.skydiveMode != newMode else { return }
        settings.skydiveMode = newMode
        if state.isConnected {
            // Reconnect cleanly so Gemini receives the updated tool declarations
            stopSession(resetStats: false)
            startSession(discoveredLiveModels: discoveredLiveModels, resetStats: false)
        }
    }

    public func wakeFromSleep(discoveredLiveModels: [ACPModelInfo] = []) {
        guard state == .sleeping || isErrorState else { return }
        startSession(discoveredLiveModels: discoveredLiveModels, resetStats: false)
    }

    public func startSession(discoveredLiveModels: [ACPModelInfo] = [], resetStats: Bool = true) {
        refreshPermissions()

        let apiKey = KeychainHelper.loadGeminiAPIKey()
        guard !apiKey.isEmpty else {
            state = .error("Set Gemini API key in Settings → Setup & Engine first.")
            onOpenSetupRequested?()
            return
        }

        guard permissions.microphoneStatus().isGranted else {
            state = .error("Microphone permission required.")
            onOpenSetupRequested?()
            return
        }

        if !screenRecordingGranted {
            permissions.requestScreenRecordingAccess()
            refreshPermissions()
            if !screenRecordingGranted {
                state = .error("Grant Screen Recording permission in Setup & Engine.")
                onOpenSetupRequested?()
                return
            }
        }

        if settings.skydiveMode.allowsDesktopActions && !permissions.isAccessibilityGranted() {
            settings.skydiveMode = .coach
        }

        onRequestStopDictation?()
        stopInternalResources(clearHighlights: false)

        if resetStats {
            costStats = SkydiveCostStats()
            lastUserTranscript = ""
            lastAssistantTranscript = ""
        }
        isMuted = false
        toolStepsThisTurn = 0
        lastSentFingerprint = nil
        lastSnapshotSentAt = .distantPast
        lastSnapshotAppBundleId = nil
        isCapturingSnapshot = false
        sentSnapshotForCurrentUtterance = false
        state = .connecting
        touchActivity()
        installEscKillSwitch()

        let sessionToken = UUID()
        activeSessionToken = sessionToken

        let configuredModel = settings.skydiveModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelId = configuredModel.isEmpty
            ? SkydiveProtocol.pickDefaultSkydiveModel(from: discoveredLiveModels)
            : configuredModel
        let mode = settings.skydiveMode
        let voice = settings.skydiveVoiceName
        let vocab = settings.customVocabulary

        Task { [weak self] in
            guard let self else { return }
            do {
                try await liveClient.connect(
                    apiKey: apiKey,
                    modelId: modelId,
                    mode: mode,
                    voiceName: voice,
                    customVocabulary: vocab
                ) { [weak self] event in
                    Task { @MainActor in
                        guard let self, self.activeSessionToken == sessionToken else { return }
                        self.handleServerEvent(event)
                    }
                }

                guard self.activeSessionToken == sessionToken else { return }

                // Capture 1 initial compressed on-demand snapshot (NOT continuous video!)
                await self.captureAndSendSnapshot(reason: "Session start context", includeTextTurn: false)
                guard self.activeSessionToken == sessionToken else { return }

                try self.startMicStreaming(sessionToken: sessionToken)
                self.startIdleWatchdog()
                if mode == .autopilot {
                    self.startAutopilotFrameStream(sessionToken: sessionToken)
                }
                self.state = .listening
            } catch {
                guard self.activeSessionToken == sessionToken else { return }
                self.stopInternalResources(clearHighlights: true)
                self.state = .error(error.localizedDescription)
            }
        }
    }

    /// Manually pushes 1 fresh on-demand compressed JPEG frame whenever the user clicks "Look Now".
    public func sendManualSnapshot() {
        guard state.isConnected else { return }
        touchActivity()
        Task { [weak self] in
            guard let self else { return }
            self.state = .working("Looking at screen…")
            await self.captureAndSendSnapshot(reason: "User requested fresh screenshot", includeTextTurn: false)
            if case .working = self.state {
                self.state = .listening
            }
        }
    }

    public func stopSession(resetStats: Bool = true) {
        activeSessionToken = nil
        stopInternalResources(clearHighlights: true)
        removeEscKillSwitch()
        state = .inactive
        if resetStats {
            lastUserTranscript = ""
            lastAssistantTranscript = ""
        }
    }

    private func sleepSessionForIdle() {
        guard state.isConnected else { return }
        activeSessionToken = nil
        stopInternalResources(clearHighlights: false)
        state = .sleeping
    }

    private func stopInternalResources(clearHighlights: Bool) {
        idleWatchdogTimer?.invalidate()
        idleWatchdogTimer = nil
        autopilotFrameTimer?.invalidate()
        autopilotFrameTimer = nil
        duplexAudio.onPCMChunk = nil
        duplexAudio.onAudioLevel = nil
        duplexAudio.stop()
        hardwareAECActive = false
        Task { await liveClient.disconnect() }
        if clearHighlights {
            highlightOverlay.clearAll()
        }
    }

    private var isErrorState: Bool {
        if case .error = state { return true }
        return false
    }

    private func startMicStreaming(sessionToken: UUID) throws {
        duplexAudio.onPCMChunk = { [weak self] chunk in
            guard let self else { return }
            Task { @MainActor in
                guard self.activeSessionToken == sessionToken, !self.isMuted else { return }
                // Speaker Echo Guard: suppress mic transmission while assistant audio is playing (+350ms room tail)
                // so open speakers never trigger false VAD / self-interruption and zero input tokens are wasted.
                if self.settings.skydiveSpeakerEchoGuard &&
                    (self.state == .speaking || self.duplexAudio.isWithinEchoGuardWindow(tailSeconds: 0.35)) {
                    return
                }
                // Track audio input duration (16kHz * 2 bytes = 32,000 bytes/sec)
                self.costStats.audioInputSeconds += Double(chunk.count) / 32_000.0
                await self.liveClient.sendAudioChunk(chunk)
            }
        }
        duplexAudio.onAudioLevel = { [weak self] level in
            guard let self else { return }
            if level > 0.14 {
                Task { @MainActor in
                    guard !self.isMuted else { return }
                    if self.settings.skydiveSpeakerEchoGuard &&
                        (self.state == .speaking || self.duplexAudio.isWithinEchoGuardWindow(tailSeconds: 0.35)) {
                        return
                    }
                    self.touchActivity()
                    if level > 0.18 {
                        self.triggerAutoSnapshotIfNeeded(sessionToken: sessionToken)
                    }
                }
            }
        }
        try duplexAudio.start(enableVoiceProcessingAEC: true)
        hardwareAECActive = duplexAudio.voiceProcessingActive
    }

    /// Sends 1 compressed JPEG frame when the user begins speaking or switches apps so Gemini
    /// always sees the live current screen before replying — while staying 0 FPS during silence.
    private func triggerAutoSnapshotIfNeeded(sessionToken: UUID) {
        guard settings.skydiveAutoSnapshotOnSpeech,
              state == .listening,
              !isCapturingSnapshot else { return }

        let now = Date()
        let elapsed = now.timeIntervalSince(lastSnapshotSentAt)
        let currentAppBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let appChanged = currentAppBundle != lastSnapshotAppBundleId

        let shouldSend = (!sentSnapshotForCurrentUtterance && elapsed >= 2.0)
            || (appChanged && elapsed >= 1.2)
            || (elapsed >= 6.0)

        guard shouldSend else { return }

        sentSnapshotForCurrentUtterance = true
        Task { [weak self] in
            guard let self, self.activeSessionToken == sessionToken else { return }
            await self.captureAndSendSnapshot(reason: "User speech context", includeTextTurn: false)
        }
    }

    @discardableResult
    private func captureAndSendSnapshot(reason: String, includeTextTurn: Bool) async -> [String: Any] {
        guard !isCapturingSnapshot else {
            return ["ok": true, "note": "Snapshot already in progress"]
        }
        isCapturingSnapshot = true
        defer { isCapturingSnapshot = false }

        do {
            let snap = try await screenCapture.captureActiveDisplay(
                maxDimension: settings.skydiveMaxImageDimension,
                jpegQuality: 0.65
            )
            lastDisplayFrame = snap.displayFrame
            lastSentFingerprint = snap.fingerprint
            lastSnapshotSentAt = Date()
            lastSnapshotAppBundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            try await liveClient.sendImageFrame(snap.jpegData)
            costStats.framesSent += 1
            if includeTextTurn {
                await liveClient.sendContextText("Screen snapshot (\(reason)):\n\(snap.uiContextSummary)", endOfTurn: false)
            }
            return [
                "ok": true,
                "active_app": snap.activeAppName,
                "ui_summary": snap.uiContextSummary,
                "jpeg_kb": snap.jpegData.count / 1024
            ]
        } catch {
            return [
                "ok": false,
                "error": error.localizedDescription
            ]
        }
    }

    private func handleServerEvent(_ event: SkydiveServerEvent) {
        switch event {
        case .setupComplete:
            touchActivity()

        case .audioOutput(let pcm24k):
            touchActivity()
            state = .speaking
            // 24kHz * 2 bytes = 48,000 bytes/sec
            costStats.audioOutputSeconds += Double(pcm24k.count) / 48_000.0
            duplexAudio.enqueuePCM24k(pcm24k)

        case .inputTranscript(let text):
            touchActivity()
            lastUserTranscript = appendTranscriptFragment(lastUserTranscript, fragment: text)
            if let token = activeSessionToken {
                triggerAutoSnapshotIfNeeded(sessionToken: token)
            }

        case .outputTranscript(let text):
            touchActivity()
            lastAssistantTranscript = appendTranscriptFragment(lastAssistantTranscript, fragment: text)

        case .interrupted:
            touchActivity()
            sentSnapshotForCurrentUtterance = false
            duplexAudio.flushPlaybackForBargeIn()
            state = .listening

        case .turnComplete:
            toolStepsThisTurn = 0
            sentSnapshotForCurrentUtterance = false
            touchActivity()
            if case .speaking = state {
                state = .listening
            } else if case .working = state {
                state = .listening
            }

        case .toolCalls(let calls):
            touchActivity()
            Task { [weak self] in
                await self?.executeToolCalls(calls)
            }

        case .toolCallCancellation:
            break

        case .usageMetadata(let usage):
            if usage.totalTokens > 0 {
                costStats.serverTotalTokens = max(costStats.serverTotalTokens, usage.totalTokens)
            }

        case .error(let msg):
            stopInternalResources(clearHighlights: false)
            state = .error(msg)

        case .ignored:
            break
        }
    }

    private func executeToolCalls(_ calls: [SkydiveToolCall]) async {
        let maxSteps = settings.skydiveMode == .autopilot
            ? max(4, settings.skydiveAutopilotMaxSteps)
            : max(1, settings.skydiveMaxToolSteps)
        for call in calls {
            guard state.isConnected else { return }

            if toolStepsThisTurn >= maxSteps {
                await liveClient.sendToolResponse(
                    id: call.id,
                    name: call.name,
                    response: [
                        "ok": false,
                        "error": "Reached per-turn step limit (\(maxSteps)). Summarize progress and ask the user to continue."
                    ]
                )
                continue
            }

            toolStepsThisTurn += 1
            costStats.toolCallsExecuted += 1
            let args = call.decodedArguments()

            let response: [String: Any]
            switch call.name {
            case "capture_screen":
                let reason = (args["reason"] as? String) ?? "On-demand tool request"
                state = .working("Looking at screen…")
                response = await captureAndSendSnapshot(reason: reason, includeTextTurn: false)

            case "highlight_region":
                let x = Self.doubleArg(args["x"]) ?? 400
                let y = Self.doubleArg(args["y"]) ?? 400
                let w = Self.doubleArg(args["width"]) ?? 120
                let h = Self.doubleArg(args["height"]) ?? 50
                let label = (args["label"] as? String) ?? ""
                let box = SkydiveHighlightBox(x: x, y: y, width: w, height: h, label: label)
                highlightOverlay.showHighlight(box, on: lastDisplayFrame)
                response = ["ok": true, "highlighted": label]

            case "clear_highlights":
                highlightOverlay.clearAll()
                response = ["ok": true]

            case "open_url":
                guard settings.skydiveMode.allowsDesktopActions else {
                    response = ["ok": false, "error": "Disabled in Screen Coach mode. Tell the user to switch the HUD pill to Agent or Auto."]
                    break
                }
                let urlStr = (args["url"] as? String) ?? ""
                state = .working("Opening URL…")
                do {
                    try actionExecutor.openURL(urlStr)
                    try? await Task.sleep(nanoseconds: 750_000_000)
                    var snapRes = await captureAndSendSnapshot(reason: "After open_url", includeTextTurn: false)
                    snapRes["opened_url"] = urlStr
                    response = snapRes
                } catch {
                    response = ["ok": false, "error": error.localizedDescription]
                }

            case "focus_app":
                guard settings.skydiveMode.allowsDesktopActions else {
                    response = ["ok": false, "error": "Disabled in Screen Coach mode. Tell the user to switch the HUD pill to Agent or Auto."]
                    break
                }
                let appName = (args["app_name"] as? String) ?? ""
                state = .working("Switching to \(appName)…")
                do {
                    let focused = try actionExecutor.focusApp(appName)
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    var snapRes = await captureAndSendSnapshot(reason: "After focus_app", includeTextTurn: false)
                    snapRes["focused_app"] = focused
                    response = snapRes
                } catch {
                    response = ["ok": false, "error": error.localizedDescription]
                }

            case "click_point":
                guard settings.skydiveMode.allowsDesktopActions else {
                    response = ["ok": false, "error": "Click is disabled in Screen Coach mode. Switch HUD pill to Agent or Auto."]
                    break
                }
                let x = Self.doubleArg(args["x"]) ?? 500
                let y = Self.doubleArg(args["y"]) ?? 500
                let doubleClick = (args["double_click"] as? Bool) ?? false
                let rightClick = (args["right_click"] as? Bool) ?? false
                state = .working("Clicking (\(Int(x)), \(Int(y)))…")
                do {
                    let clickBox = SkydiveHighlightBox(x: max(0, x - 14), y: max(0, y - 14), width: 28, height: 28, label: "Click")
                    highlightOverlay.showHighlight(clickBox, on: lastDisplayFrame, autoClearAfter: 1.4)
                    try actionExecutor.click(x: x, y: y, doubleClick: doubleClick, rightClick: rightClick, displayFrame: lastDisplayFrame)
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    response = await captureAndSendSnapshot(reason: "After click_point", includeTextTurn: false)
                } catch {
                    response = ["ok": false, "error": error.localizedDescription]
                }

            case "drag_point":
                guard settings.skydiveMode.allowsDesktopActions else {
                    response = ["ok": false, "error": "Drag is disabled in Screen Coach mode."]
                    break
                }
                let fx = Self.doubleArg(args["from_x"]) ?? 500
                let fy = Self.doubleArg(args["from_y"]) ?? 500
                let tx = Self.doubleArg(args["to_x"]) ?? 500
                let ty = Self.doubleArg(args["to_y"]) ?? 500
                state = .working("Dragging…")
                do {
                    try actionExecutor.drag(fromX: fx, fromY: fy, toX: tx, toY: ty, displayFrame: lastDisplayFrame)
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    response = await captureAndSendSnapshot(reason: "After drag_point", includeTextTurn: false)
                } catch {
                    response = ["ok": false, "error": error.localizedDescription]
                }

            case "type_text":
                guard settings.skydiveMode.allowsDesktopActions else {
                    response = ["ok": false, "error": "Typing is disabled in Screen Coach mode. Switch HUD pill to Agent or Auto."]
                    break
                }
                let text = (args["text"] as? String) ?? ""
                let clearExisting = (args["clear_existing"] as? Bool) ?? false
                let pressEnter = (args["press_enter"] as? Bool) ?? false
                state = .working("Typing text…")
                do {
                    try await actionExecutor.typeText(text, clearExisting: clearExisting, pressEnter: pressEnter)
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    response = await captureAndSendSnapshot(reason: "After type_text", includeTextTurn: false)
                } catch {
                    response = ["ok": false, "error": error.localizedDescription]
                }

            case "press_hotkey":
                guard settings.skydiveMode.allowsDesktopActions else {
                    response = ["ok": false, "error": "Hotkeys are disabled in Screen Coach mode."]
                    break
                }
                let keys = (args["keys"] as? [String]) ?? []
                state = .working("Pressing \(keys.joined(separator: "+"))…")
                do {
                    try actionExecutor.pressHotkey(keys)
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    response = await captureAndSendSnapshot(reason: "After press_hotkey", includeTextTurn: false)
                } catch {
                    response = ["ok": false, "error": error.localizedDescription]
                }

            case "scroll_at":
                guard settings.skydiveMode.allowsDesktopActions else {
                    response = ["ok": false, "error": "Scrolling is disabled in Screen Coach mode."]
                    break
                }
                let x = Self.doubleArg(args["x"]) ?? 500
                let y = Self.doubleArg(args["y"]) ?? 500
                let deltaY = Int(Self.doubleArg(args["delta_y"]) ?? -5)
                state = .working("Scrolling…")
                do {
                    try actionExecutor.scroll(x: x, y: y, deltaY: deltaY, displayFrame: lastDisplayFrame)
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    response = await captureAndSendSnapshot(reason: "After scroll_at", includeTextTurn: false)
                } catch {
                    response = ["ok": false, "error": error.localizedDescription]
                }

            case "wait_seconds":
                let secs = max(0.5, min(5.0, Self.doubleArg(args["seconds"]) ?? 1.5))
                state = .working(String(format: "Waiting %.1fs…", secs))
                try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
                response = await captureAndSendSnapshot(reason: "After wait_seconds", includeTextTurn: false)

            default:
                response = ["ok": false, "error": "Unknown tool: \(call.name)"]
            }

            await liveClient.sendToolResponse(id: call.id, name: call.name, response: response)
        }

        if case .working = state {
            state = .listening
        }
    }

    /// Smart change-detected screen streamer for Autopilot mode:
    /// checks the display every `skydiveAutopilotFrameInterval` seconds, but ONLY encodes & transmits
    /// a JPEG frame when the 16x16 perceptual diff detects a real visual change (skipping static frames!).
    private func startAutopilotFrameStream(sessionToken: UUID) {
        autopilotFrameTimer?.invalidate()
        let interval = max(1.5, min(6.0, settings.skydiveAutopilotFrameInterval))
        autopilotFrameTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self,
                      self.activeSessionToken == sessionToken,
                      self.settings.skydiveMode == .autopilot,
                      self.state == .listening,
                      !self.isCapturingSnapshot else { return }

                self.isCapturingSnapshot = true
                defer { self.isCapturingSnapshot = false }

                do {
                    let outcome = try await self.screenCapture.captureConditional(
                        previousFingerprint: self.lastSentFingerprint,
                        maxDimension: self.settings.skydiveMaxImageDimension,
                        jpegQuality: 0.60,
                        includeAXSummary: false
                    )
                    guard self.activeSessionToken == sessionToken else { return }
                    switch outcome {
                    case .captured(let snap):
                        self.lastDisplayFrame = snap.displayFrame
                        self.lastSentFingerprint = snap.fingerprint
                        self.lastSnapshotSentAt = Date()
                        self.lastSnapshotAppBundleId = snap.fingerprint.appBundleId
                        try await self.liveClient.sendImageFrame(snap.jpegData)
                        self.costStats.framesSent += 1
                    case .unchanged:
                        // Static screen -> 0 JPEG encoded, 0 bytes sent, 0 tokens burned!
                        break
                    }
                } catch {
                    // Ignore transient capture errors in background poll
                }
            }
        }
    }

    private func startIdleWatchdog() {
        idleWatchdogTimer?.invalidate()
        idleWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .listening, !self.duplexAudio.isPlaying else { return }
                let idle = Date().timeIntervalSince(self.lastActivityAt)
                if idle >= self.settings.skydiveIdleSleepSeconds {
                    self.sleepSessionForIdle()
                }
            }
        }
    }

    private func touchActivity() {
        lastActivityAt = Date()
    }

    private func installEscKillSwitch() {
        removeEscKillSwitch()
        globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                Task { @MainActor in
                    self?.stopSession()
                }
            }
        }
        localEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor in
                    self?.stopSession()
                }
                return nil
            }
            return event
        }
    }

    private func removeEscKillSwitch() {
        if let m = globalEscMonitor { NSEvent.removeMonitor(m); globalEscMonitor = nil }
        if let m = localEscMonitor { NSEvent.removeMonitor(m); localEscMonitor = nil }
    }

    private func appendTranscriptFragment(_ existing: String, fragment: String) -> String {
        let trimmed = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return existing }
        if existing.isEmpty { return trimmed }
        let combined = existing.hasSuffix(" ") || fragment.hasPrefix(" ")
            ? existing + fragment
            : existing + " " + trimmed
        // Keep subtitle compact (last 180 chars)
        if combined.count > 180 {
            return String(combined.suffix(180))
        }
        return combined
    }

    private static func doubleArg(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String { return Double(s) }
        return nil
    }
}
