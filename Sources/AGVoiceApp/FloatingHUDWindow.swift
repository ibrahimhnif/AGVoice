import AGVoiceCore
import AppKit
import Combine
import SwiftUI

private final class NonActivatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
public final class FloatingHUDController {
    private let panel: NonActivatingHUDPanel
    private let hostingView: NSHostingView<FloatingHUDView>
    private let coordinator: DictationCoordinator
    private var cancellables: Set<AnyCancellable> = []

    private static let idleSize = NSSize(width: 146, height: 34)
    private static let activeSize = NSSize(width: 356, height: 56)
    private static let conversationCompactSize = NSSize(width: 340, height: 52)
    private static let expandedPreviewSize = NSSize(width: 450, height: 108)

    public init(coordinator: DictationCoordinator) {
        self.coordinator = coordinator

        let panel = NonActivatingHUDPanel(
            contentRect: NSRect(origin: .zero, size: Self.idleSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false

        let hostingView = NSHostingView(rootView: FloatingHUDView(coordinator: coordinator))
        // Critical on macOS 14+: prevent SwiftUI intrinsicContentSize from collapsing NSPanel to 0x0.
        hostingView.sizingOptions = []
        hostingView.frame = NSRect(origin: .zero, size: Self.idleSize)
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView

        self.panel = panel
        self.hostingView = hostingView

        observeState()
        updatePanel()
    }

    private func observeState() {
        coordinator.$hudPhase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updatePanel() }
            .store(in: &cancellables)

        coordinator.$conversationState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updatePanel() }
            .store(in: &cancellables)

        coordinator.$conversationLiveText
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updatePanel() }
            .store(in: &cancellables)

        coordinator.settings.$alwaysShowFloatingPill
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updatePanel() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updatePanel() }
            .store(in: &cancellables)
    }

    private func updatePanel() {
        let phase = coordinator.hudPhase
        let conv = coordinator.conversationState
        let alwaysShow = coordinator.settings.alwaysShowFloatingPill

        let shouldShow = phase.isVisible || conv != .inactive || alwaysShow
        guard shouldShow else {
            if panel.isVisible {
                panel.orderOut(nil)
            }
            return
        }

        let targetSize: NSSize
        if phase.hasLiveText {
            targetSize = Self.expandedPreviewSize
        } else if phase.isVisible {
            targetSize = Self.activeSize
        } else if conv != .inactive {
            switch conv {
            case .buffering, .countdown, .targetLost:
                targetSize = Self.expandedPreviewSize
            case .speaking(let draft) where !draft.isEmpty || !coordinator.conversationLiveText.isEmpty:
                targetSize = Self.expandedPreviewSize
            default:
                targetSize = Self.conversationCompactSize
            }
        } else {
            targetSize = Self.idleSize
        }

        let followMouse = phase.isVisible
        positionPanel(size: targetSize, followMouseScreen: followMouse)
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
    }

    private func positionPanel(size: NSSize, followMouseScreen: Bool) {
        let screen: NSScreen?
        if followMouseScreen {
            let mouseLocation = NSEvent.mouseLocation
            screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
                ?? NSScreen.main
                ?? NSScreen.screens.first
        } else {
            screen = NSScreen.main ?? NSScreen.screens.first
        }
        guard let screen else { return }

        let visible = screen.visibleFrame
        let x = round(visible.midX - (size.width / 2))
        let y = round(visible.minY + 14)
        let frame = NSRect(x: x, y: y, width: size.width, height: size.height)

        if panel.frame != frame {
            panel.setFrame(frame, display: true)
            hostingView.frame = NSRect(origin: .zero, size: size)
        }
    }
}

private struct FloatingHUDView: View {
    @ObservedObject var coordinator: DictationCoordinator
    @State private var pulse = false
    @State private var isHoveringIdle = false

    var body: some View {
        ZStack {
            if coordinator.hudPhase.isVisible {
                singleShotView(coordinator.hudPhase)
            } else if coordinator.conversationState != .inactive {
                conversationView(coordinator.conversationState)
            } else {
                idleMiniPill
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Single-Shot Dictation Views

    @ViewBuilder
    private func singleShotView(_ phase: HUDPhase) -> some View {
        switch phase {
        case .hidden:
            EmptyView()

        case .recording(let mode, let elapsed, let levels, let liveText):
            VStack(spacing: 6) {
                if !liveText.isEmpty {
                    previewCard(liveText)
                }

                pillContainer {
                    HStack(spacing: 10) {
                        pulsingDot(color: .red)

                        WaveformBarsView(levels: levels)
                            .frame(width: 78, height: 22)

                        Text(formatTime(elapsed))
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)

                        modeBadge(coordinator.settings.engine == .geminiLive ? "LIVE · \(mode.shortBadge)" : mode.shortBadge)

                        circleActionButton(systemName: "xmark", tint: .white.opacity(0.75), help: "Cancel (Esc)") {
                            coordinator.cancelRecording()
                        }
                    }
                }
                .onTapGesture {
                    coordinator.toggleManualRecording()
                }
            }

        case .transcribing(let mode):
            pillContainer {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                        .colorScheme(.dark)

                    Text(coordinator.settings.engine == .geminiLive ? "Finalizing…" : "Transcribing…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)

                    modeBadge(mode.shortBadge)
                }
            }

        case .success(let message):
            pillContainer {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.system(size: 14, weight: .semibold))

                    Text(message)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                        .lineLimit(1)
                }
            }

        case .error(let message):
            pillContainer {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.system(size: 14, weight: .semibold))

                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
    }

    // MARK: - Hands-Free Conversation Mode Views

    @ViewBuilder
    private func conversationView(_ state: ConversationStateMachine.State) -> some View {
        let targetLabel = coordinator.pinnedTargetName ?? "Target"

        switch state {
        case .inactive:
            EmptyView()

        case .listeningIdle:
            pillContainer(borderColor: Color.green.opacity(0.45)) {
                HStack(spacing: 9) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 8, height: 8)

                    Image(systemName: "pin.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.green)

                    Text("Listening · \(targetLabel)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    circleActionButton(systemName: "pause.fill", tint: .white.opacity(0.85), help: "Pause listening") {
                        coordinator.pauseConversation()
                    }
                    circleActionButton(systemName: "stop.fill", tint: .red.opacity(0.9), help: "Stop Live Chat") {
                        coordinator.stopConversationMode()
                    }
                }
            }

        case .speaking(let draft):
            let live = coordinator.conversationLiveText.trimmingCharacters(in: .whitespacesAndNewlines)
            let combinedPreview = draft.isEmpty ? live : (live.isEmpty ? "Draft: \(draft)" : "\(draft) \(live)")

            VStack(spacing: 6) {
                if !combinedPreview.isEmpty {
                    previewCard(combinedPreview)
                }
                pillContainer(borderColor: Color.red.opacity(0.55)) {
                    HStack(spacing: 9) {
                        pulsingDot(color: .red)

                        WaveformBarsView(levels: coordinator.conversationLevels)
                            .frame(width: 72, height: 20)

                        Text(formatTime(coordinator.conversationSpeechElapsed))
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)

                        modeBadge("📌 \(targetLabel)")

                        circleActionButton(systemName: "xmark", tint: .white.opacity(0.75), help: "Discard speech") {
                            coordinator.clearConversationDraft()
                        }
                    }
                }
            }

        case .evaluating:
            pillContainer(borderColor: Color.blue.opacity(0.45)) {
                HStack(spacing: 9) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                        .colorScheme(.dark)

                    Text("Thinking…")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(.white)

                    modeBadge("📌 \(targetLabel)")

                    circleActionButton(systemName: "stop.fill", tint: .red.opacity(0.85), help: "Stop Live Chat") {
                        coordinator.stopConversationMode()
                    }
                }
            }

        case .buffering(let draft):
            VStack(spacing: 6) {
                previewCard(draft)
                pillContainer(borderColor: Color.cyan.opacity(0.45)) {
                    HStack(spacing: 8) {
                        Image(systemName: "text.bubble.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.cyan)

                        Text("Draft · keep talking")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(.white.opacity(0.9))

                        pillActionButton("Send", tint: .green) {
                            coordinator.sendConversationDraftNow()
                        }
                        pillActionButton("Clear", tint: .white.opacity(0.25)) {
                            coordinator.clearConversationDraft()
                        }
                        circleActionButton(systemName: "stop.fill", tint: .red.opacity(0.85), help: "Stop Live Chat") {
                            coordinator.stopConversationMode()
                        }
                    }
                }
            }

        case .countdown(let text, let remaining, let waitingForTyping):
            VStack(spacing: 6) {
                previewCard(text)
                pillContainer(borderColor: Color.orange.opacity(0.65)) {
                    HStack(spacing: 8) {
                        Image(systemName: waitingForTyping ? "keyboard" : "paperplane.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.orange)

                        Text(
                            waitingForTyping
                                ? "Waiting (typing)…"
                                : String(format: "Sending to %@ (%.1fs)", targetLabel, max(0, remaining))
                        )
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundColor(.white)
                        .lineLimit(1)

                        pillActionButton("Send", tint: .green) {
                            coordinator.sendConversationDraftNow()
                        }
                        pillActionButton("Hold", tint: .orange.opacity(0.45)) {
                            coordinator.holdConversationCountdown()
                        }
                        circleActionButton(systemName: "xmark", tint: .white.opacity(0.75), help: "Cancel draft") {
                            coordinator.clearConversationDraft()
                        }
                    }
                }
            }

        case .injecting:
            pillContainer(borderColor: Color.green.opacity(0.55)) {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.green)
                        .colorScheme(.dark)
                    Text("Sending to \(targetLabel)…")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(.white)
                }
            }

        case .paused, .pausedByManual:
            pillContainer(borderColor: Color.yellow.opacity(0.45)) {
                HStack(spacing: 9) {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 13))
                        .foregroundColor(.yellow)

                    Text("Paused · 📌 \(targetLabel)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white)
                        .lineLimit(1)

                    pillActionButton("Resume", tint: .green) {
                        coordinator.resumeConversation()
                    }
                    circleActionButton(systemName: "stop.fill", tint: .red.opacity(0.85), help: "Stop Live Chat") {
                        coordinator.stopConversationMode()
                    }
                }
            }

        case .targetLost(let unsentText):
            VStack(spacing: 6) {
                if !unsentText.isEmpty {
                    previewCard("Copied: \(unsentText)")
                }
                pillContainer(borderColor: Color.orange.opacity(0.65)) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                            .font(.system(size: 13))

                        Text("\(targetLabel) closed · Copied")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white)

                        pillActionButton("Re-pin", tint: .blue) {
                            coordinator.repinConversationTarget()
                        }
                        circleActionButton(systemName: "stop.fill", tint: .red.opacity(0.85), help: "Stop Live Chat") {
                            coordinator.stopConversationMode()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Idle Mini Pill (Wispr Flow Style + Pin Live Chat Trigger)

    private var idleMiniPill: some View {
        HStack(spacing: 6) {
            Button(action: { coordinator.toggleManualRecording() }) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 6, height: 6)

                    Image(systemName: "mic.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white.opacity(isHoveringIdle ? 0.98 : 0.78))

                    if isHoveringIdle {
                        Text(coordinator.settings.shortcut.displayString)
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundColor(.white.opacity(0.9))
                            .lineLimit(1)
                    } else {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.white.opacity(0.32))
                            .frame(width: 24, height: 3)
                    }
                }
            }
            .buttonStyle(.plain)
            .help("Click or press \(coordinator.settings.shortcut.displayString) to dictate")

            if isHoveringIdle {
                Divider()
                    .frame(height: 12)
                    .overlay(Color.white.opacity(0.22))

                Button(action: { coordinator.toggleConversationMode() }) {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(.green.opacity(0.95))
                }
                .buttonStyle(.plain)
                .help("Start Hands-Free Live Chat (\(coordinator.settings.conversationShortcut?.displayString ?? "Double-tap \(coordinator.settings.shortcut.displayString)"))")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(
            Capsule()
                .fill(Color(nsColor: NSColor(calibratedWhite: 0.08, alpha: isHoveringIdle ? 0.92 : 0.72)))
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(isHoveringIdle ? 0.28 : 0.16), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.28), radius: 6, x: 0, y: 2)
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.14)) {
                isHoveringIdle = hovering
            }
        }
    }

    // MARK: - Helpers

    private var statusDotColor: Color {
        if coordinator.settings.engine == .geminiLive {
            return coordinator.hasGeminiAPIKey ? .cyan : .orange
        }
        switch coordinator.engineStatus {
        case .ready: return .green
        case .starting: return .yellow
        case .error: return .orange
        case .stopped: return .gray
        }
    }

    private func pulsingDot(color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: 9, height: 9)
            .scaleEffect(pulse ? 1.25 : 0.85)
            .opacity(pulse ? 1.0 : 0.65)
            .animation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true), value: pulse)
            .onAppear { pulse = true }
            .onDisappear { pulse = false }
    }

    private func previewCard(_ text: String) -> some View {
        let display = text.count > 125 ? "…" + String(text.suffix(123)) : text
        return Text(display)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(.white.opacity(0.95))
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(maxWidth: 430)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: NSColor(calibratedWhite: 0.08, alpha: 0.93)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.32), radius: 10, x: 0, y: 4)
            )
    }

    @ViewBuilder
    private func pillContainer<Content: View>(
        borderColor: Color = Color.white.opacity(0.18),
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                Capsule()
                    .fill(Color(nsColor: NSColor(calibratedWhite: 0.08, alpha: 0.93)))
                    .overlay(
                        Capsule()
                            .strokeBorder(borderColor, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.38), radius: 14, x: 0, y: 6)
            )
    }

    private func modeBadge(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(.white.opacity(0.88))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.white.opacity(0.14)))
    }

    private func circleActionButton(
        systemName: String,
        tint: Color,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(tint)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func pillActionButton(_ title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(tint.opacity(0.75)))
        }
        .buttonStyle(.plain)
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

private struct WaveformBarsView: View {
    let levels: [Float]

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                Capsule()
                    .fill(Color.white.opacity(0.92))
                    .frame(width: 3, height: max(4, CGFloat(level) * 20))
                    .animation(.linear(duration: 0.05), value: level)
            }
        }
    }
}
