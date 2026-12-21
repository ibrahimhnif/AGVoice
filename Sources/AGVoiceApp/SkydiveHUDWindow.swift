import AGVoiceCore
import AppKit
import Combine
import SwiftUI

private final class SkydiveHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
public final class SkydiveHUDController {
    private let panel: SkydiveHUDPanel
    private let skydive: SkydiveCoordinator
    private let getLiveModels: () -> [ACPModelInfo]
    private var cancellables: Set<AnyCancellable> = []

    private static let hudSize = NSSize(width: 470, height: 86)

    public init(skydive: SkydiveCoordinator, getLiveModels: @escaping () -> [ACPModelInfo]) {
        self.skydive = skydive
        self.getLiveModels = getLiveModels

        let panel = SkydiveHUDPanel(
            contentRect: NSRect(origin: .zero, size: Self.hudSize),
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
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true

        let hosting = NSHostingView(rootView: SkydiveHUDView(skydive: skydive, getLiveModels: getLiveModels))
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: Self.hudSize)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        self.panel = panel
        observeState()
    }

    private func observeState() {
        skydive.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newState in
                guard let self else { return }
                if newState.isVisible {
                    self.positionTopCenter()
                    self.panel.orderFrontRegardless()
                } else {
                    self.panel.orderOut(nil)
                }
            }
            .store(in: &cancellables)
    }

    private func positionTopCenter() {
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLoc) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let x = visible.midX - Self.hudSize.width / 2
        let y = visible.maxY - Self.hudSize.height - 14
        panel.setFrame(NSRect(x: x, y: y, width: Self.hudSize.width, height: Self.hudSize.height), display: true)
    }
}

private struct SkydiveHUDView: View {
    @ObservedObject var skydive: SkydiveCoordinator
    let getLiveModels: () -> [ACPModelInfo]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)

                Text(statusTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)

                // Coach -> Agent -> Auto quick cycle
                Button {
                    let next = skydive.settings.skydiveMode.nextMode
                    skydive.switchMode(to: next, discoveredLiveModels: getLiveModels())
                } label: {
                    Text(skydive.settings.skydiveMode.shortBadge)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(modeBadgeColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(modeBadgeColor.opacity(0.16))
                        )
                }
                .buttonStyle(.plain)
                .help("Cycle mode: Coach (highlight) → Agent (interactive) → Auto (full autopilot + smart diff screen stream)")

                Spacer(minLength: 4)

                // Live cost & frame budget meter
                Text(skydive.costStats.formattedBadge)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundColor(Color.white.opacity(0.70))

                if skydive.state == .sleeping || isError {
                    Button("Wake") {
                        skydive.wakeFromSleep(discoveredLiveModels: getLiveModels())
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.blue))
                } else {
                    if skydive.state == .speaking {
                        Button {
                            skydive.interruptAssistant()
                        } label: {
                            Image(systemName: "hand.raised.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.orange)
                        }
                        .buttonStyle(.plain)
                        .help("Interrupt assistant speech")
                    }

                    Button {
                        skydive.sendManualSnapshot()
                    } label: {
                        Image(systemName: "camera.viewfinder")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white.opacity(0.88))
                    }
                    .buttonStyle(.plain)
                    .help("Send 1 fresh compressed screenshot now")

                    Button {
                        skydive.toggleMute()
                    } label: {
                        Image(systemName: skydive.isMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(skydive.isMuted ? .orange : .white.opacity(0.88))
                    }
                    .buttonStyle(.plain)
                    .help(skydive.isMuted ? "Unmute microphone" : "Mute microphone")
                }

                Button {
                    skydive.stopSession()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundColor(.white.opacity(0.75))
                }
                .buttonStyle(.plain)
                .help("Stop Skydive (Esc)")
            }

            Text(subtitleLine)
                .font(.system(size: 11.5))
                .foregroundColor(subtitleColor)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 470, height: 86)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(red: 0.08, green: 0.10, blue: 0.15).opacity(0.94))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(statusColor.opacity(0.55), lineWidth: 1.2)
                )
                .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
        )
    }

    private var modeBadgeColor: Color {
        switch skydive.settings.skydiveMode {
        case .coach: return Color(red: 0.58, green: 0.78, blue: 1.0)
        case .agent: return .orange
        case .autopilot: return Color(red: 1.0, green: 0.38, blue: 0.52)
        }
    }

    private var isError: Bool {
        if case .error = skydive.state { return true }
        return false
    }

    private var statusColor: Color {
        switch skydive.state {
        case .inactive: return .gray
        case .connecting: return .blue
        case .listening: return skydive.isMuted ? .orange : .green
        case .speaking: return Color(red: 0.35, green: 0.62, blue: 1.0)
        case .working: return .orange
        case .sleeping: return .gray
        case .error: return .red
        }
    }

    private var statusTitle: String {
        switch skydive.state {
        case .inactive: return "Skydive"
        case .connecting: return "Skydive · Connecting…"
        case .listening: return skydive.isMuted ? "Skydive · Muted" : "Skydive · Listening"
        case .speaking: return "Skydive · Speaking"
        case .working(let action): return "Skydive · \(action)"
        case .sleeping: return "Skydive · Sleeping (Rp 0)"
        case .error: return "Skydive · Error"
        }
    }

    private var subtitleLine: String {
        switch skydive.state {
        case .error(let msg):
            return msg
        case .sleeping:
            return "Auto-slept to save Gemini API tokens. Click Wake to resume or Esc to close."
        default:
            if !skydive.lastAssistantTranscript.isEmpty {
                return skydive.lastAssistantTranscript
            }
            if !skydive.lastUserTranscript.isEmpty {
                return "You: \(skydive.lastUserTranscript)"
            }
            return "Speak naturally · On-demand vision (0 FPS idle) · Press Esc anytime to stop"
        }
    }

    private var subtitleColor: Color {
        if case .error = skydive.state {
            return Color(red: 1.0, green: 0.65, blue: 0.65)
        }
        return Color.white.opacity(0.78)
    }
}
