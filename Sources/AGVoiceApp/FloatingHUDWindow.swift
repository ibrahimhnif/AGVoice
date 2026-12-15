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

    private static let idleSize = NSSize(width: 122, height: 32)
    private static let activeSize = NSSize(width: 340, height: 56)
    private static let liveExpandedSize = NSSize(width: 440, height: 102)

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
        updatePanel(phase: coordinator.hudPhase, alwaysShow: coordinator.settings.alwaysShowFloatingPill)
    }

    private func observeState() {
        coordinator.$hudPhase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase in
                guard let self else { return }
                self.updatePanel(phase: phase, alwaysShow: self.coordinator.settings.alwaysShowFloatingPill)
            }
            .store(in: &cancellables)

        coordinator.settings.$alwaysShowFloatingPill
            .receive(on: DispatchQueue.main)
            .sink { [weak self] alwaysShow in
                guard let self else { return }
                self.updatePanel(phase: self.coordinator.hudPhase, alwaysShow: alwaysShow)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updatePanel(phase: self.coordinator.hudPhase, alwaysShow: self.coordinator.settings.alwaysShowFloatingPill)
            }
            .store(in: &cancellables)
    }

    private func updatePanel(phase: HUDPhase, alwaysShow: Bool) {
        let shouldShow = phase.isVisible || alwaysShow
        guard shouldShow else {
            if panel.isVisible {
                panel.orderOut(nil)
            }
            return
        }

        let targetSize: NSSize
        if phase.hasLiveText {
            targetSize = Self.liveExpandedSize
        } else if phase.isVisible {
            targetSize = Self.activeSize
        } else {
            targetSize = Self.idleSize
        }

        positionPanel(size: targetSize, followMouseScreen: phase.isVisible)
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
            switch coordinator.hudPhase {
            case .hidden:
                idleMiniPill

            case .recording(let mode, let elapsed, let levels, let liveText):
                VStack(spacing: 6) {
                    if !liveText.isEmpty {
                        liveTranscriptPreview(liveText)
                    }

                    pillContainer {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 9, height: 9)
                                .scaleEffect(pulse ? 1.25 : 0.85)
                                .opacity(pulse ? 1.0 : 0.65)
                                .animation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true), value: pulse)
                                .onAppear { pulse = true }
                                .onDisappear { pulse = false }

                            WaveformBarsView(levels: levels)
                                .frame(width: 78, height: 22)

                            Text(formatTime(elapsed))
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white)

                            modeBadge(coordinator.settings.engine == .geminiLive ? "LIVE · \(mode.shortBadge)" : mode.shortBadge)

                            Button(action: { coordinator.cancelRecording() }) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundColor(.white.opacity(0.65))
                                    .frame(width: 18, height: 18)
                                    .background(Circle().fill(Color.white.opacity(0.12)))
                            }
                            .buttonStyle(.plain)
                            .help("Cancel (Esc)")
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

                        Text(coordinator.settings.engine == .geminiLive ? "Polishing…" : "Transcribing…")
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func liveTranscriptPreview(_ text: String) -> some View {
        let display = text.count > 120 ? "…" + String(text.suffix(118)) : text
        return Text(display)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundColor(.white.opacity(0.95))
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(maxWidth: 420)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: NSColor(calibratedWhite: 0.08, alpha: 0.92)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.32), radius: 10, x: 0, y: 4)
            )
    }

    private var idleMiniPill: some View {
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
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.14)) {
                isHoveringIdle = hovering
            }
        }
        .help("Click or press \(coordinator.settings.shortcut.displayString) to dictate (\(coordinator.settings.engine.displayName))")
    }

    private var statusDotColor: Color {
        if coordinator.settings.engine == .geminiLive {
            return coordinator.hasGeminiAPIKey ? .cyan : .orange
        }
        switch coordinator.engineStatus {
        case .ready:
            return .green
        case .starting:
            return .yellow
        case .error:
            return .orange
        case .stopped:
            return .gray
        }
    }

    @ViewBuilder
    private func pillContainer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                Capsule()
                    .fill(Color(nsColor: NSColor(calibratedWhite: 0.08, alpha: 0.92)))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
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
            .background(
                Capsule()
                    .fill(Color.white.opacity(0.14))
            )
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
