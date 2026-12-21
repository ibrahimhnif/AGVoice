import AGVoiceCore
import AppKit
import SwiftUI

private final class HighlightOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
public final class ScreenHighlightOverlayController {
    private var panel: HighlightOverlayPanel?
    private let store = HighlightOverlayStore()
    private var autoClearTask: Task<Void, Never>?

    public init() {}

    public func showHighlight(_ box: SkydiveHighlightBox, on displayFrame: CGRect, autoClearAfter seconds: TimeInterval = 9.0) {
        ensurePanel(frame: displayFrame)
        store.highlights.append(box)
        if store.highlights.count > 4 {
            store.highlights.removeFirst(store.highlights.count - 4)
        }
        panel?.orderFrontRegardless()

        autoClearTask?.cancel()
        autoClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.clearAll()
        }
    }

    public func clearAll() {
        autoClearTask?.cancel()
        autoClearTask = nil
        store.highlights.removeAll()
        panel?.orderOut(nil)
    }

    private func ensurePanel(frame: CGRect) {
        let targetScreen = NSScreen.screens.first(where: { abs($0.frame.origin.x - frame.origin.x) < 10 })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let screenFrame = targetScreen?.frame ?? frame

        if let panel {
            panel.setFrame(screenFrame, display: true)
            return
        }

        let newPanel = HighlightOverlayPanel(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.isFloatingPanel = true
        newPanel.level = .screenSaver
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.ignoresMouseEvents = true
        newPanel.hidesOnDeactivate = false

        let hosting = NSHostingView(rootView: ScreenHighlightOverlayView(store: store))
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: screenFrame.size)
        hosting.autoresizingMask = [.width, .height]
        newPanel.contentView = hosting

        self.panel = newPanel
    }
}

@MainActor
private final class HighlightOverlayStore: ObservableObject {
    @Published var highlights: [SkydiveHighlightBox] = []
}

private struct ScreenHighlightOverlayView: View {
    @ObservedObject var store: HighlightOverlayStore

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(store.highlights) { box in
                    let rx = CGFloat(box.x / 1000.0) * geo.size.width
                    let ry = CGFloat(box.y / 1000.0) * geo.size.height
                    let rw = max(28, CGFloat(box.width / 1000.0) * geo.size.width)
                    let rh = max(24, CGFloat(box.height / 1000.0) * geo.size.height)

                    ZStack(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(red: 0.31, green: 0.55, blue: 1.0).opacity(0.14))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Color(red: 0.35, green: 0.62, blue: 1.0), lineWidth: 2.5)
                            )
                            .shadow(color: Color(red: 0.31, green: 0.55, blue: 1.0).opacity(0.65), radius: 10)
                            .frame(width: rw, height: rh)
                            .offset(x: rx, y: ry)

                        if !box.label.isEmpty {
                            Text(box.label)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule()
                                        .fill(Color(red: 0.08, green: 0.11, blue: 0.18).opacity(0.94))
                                        .overlay(
                                            Capsule().stroke(Color(red: 0.35, green: 0.62, blue: 1.0).opacity(0.8), lineWidth: 1)
                                        )
                                )
                                .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                                .offset(
                                    x: min(max(8, rx), max(8, geo.size.width - 220)),
                                    y: max(12, ry - 32)
                                )
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
    }
}
