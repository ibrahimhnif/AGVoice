import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct PinnedTarget: @unchecked Sendable {
    public let appPID: pid_t
    public let appName: String
    public let bundleIdentifier: String?
    public let windowElement: AXUIElement?
    public let inputElement: AXUIElement?
    public let pinnedAt: Date

    public init(
        appPID: pid_t,
        appName: String,
        bundleIdentifier: String?,
        windowElement: AXUIElement?,
        inputElement: AXUIElement?,
        pinnedAt: Date = Date()
    ) {
        self.appPID = appPID
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.windowElement = windowElement
        self.inputElement = inputElement
        self.pinnedAt = pinnedAt
    }
}

public enum TargetInjectionOutcome: Equatable, Sendable {
    case sent
    case copiedOnly
    case targetLostCopied
}

public final class PinnedTargetManager {
    private struct PasteboardSnapshot {
        let items: [[NSPasteboard.PasteboardType: Data]]
    }

    public init() {}

    @MainActor
    public func captureCurrentTarget() -> PinnedTarget? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            return nil
        }

        // Don't pin AGVoice itself
        if let ownBundle = Bundle.main.bundleIdentifier, frontApp.bundleIdentifier == ownBundle {
            return nil
        }

        let pid = frontApp.processIdentifier
        let appName = frontApp.localizedName ?? "App"

        var windowEl: AXUIElement?
        var focusedEl: AXUIElement?

        if AXIsProcessTrusted() {
            let appElement = AXUIElementCreateApplication(pid)

            var focusedWinRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWinRef) == .success,
               let win = focusedWinRef {
                windowEl = (win as! AXUIElement)
            }

            var focusedUIRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedUIRef) == .success,
               let ui = focusedUIRef {
                focusedEl = (ui as! AXUIElement)
            }
        }

        return PinnedTarget(
            appPID: pid,
            appName: appName,
            bundleIdentifier: frontApp.bundleIdentifier,
            windowElement: windowEl,
            inputElement: focusedEl
        )
    }

    public func isTargetAlive(_ target: PinnedTarget) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: target.appPID) else {
            return false
        }
        return !app.isTerminated
    }

    public func isUserActivelyTyping(within seconds: TimeInterval = 1.0) -> Bool {
        let elapsed = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        return elapsed < seconds
    }

    @MainActor
    public func quickBounceInject(
        text: String,
        into target: PinnedTarget,
        pressEnter: Bool,
        restoreClipboard: Bool
    ) async -> TargetInjectionOutcome {
        let pasteboard = NSPasteboard.general
        let snapshot = restoreClipboard ? captureSnapshot(from: pasteboard) : nil

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let injectedChangeCount = pasteboard.changeCount

        guard isTargetAlive(target), let targetApp = NSRunningApplication(processIdentifier: target.appPID) else {
            return .targetLostCopied
        }

        guard AXIsProcessTrusted() else {
            return .copiedOnly
        }

        let previousApp = NSWorkspace.shared.frontmostApplication
        let needsBounce = (previousApp?.processIdentifier != target.appPID)

        if needsBounce {
            targetApp.activate(options: [])
            if let win = target.windowElement {
                AXUIElementPerformAction(win, kAXRaiseAction as CFString)
            }
            if let input = target.inputElement {
                AXUIElementSetAttributeValue(input, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            try? await Task.sleep(nanoseconds: 130_000_000) // 130ms for focus settle
        } else {
            // Even when already in the target app, refocus the pinned textbox if we have it
            if let input = target.inputElement {
                AXUIElementSetAttributeValue(input, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }

        Self.sendCommandV()

        if pressEnter {
            try? await Task.sleep(nanoseconds: 95_000_000)
            Self.sendReturnKey()
        }

        if needsBounce, let previousApp, !previousApp.isTerminated {
            try? await Task.sleep(nanoseconds: 110_000_000)
            previousApp.activate(options: [])
        }

        if let snapshot {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
                guard pasteboard.changeCount == injectedChangeCount else { return }
                Self.restore(snapshot, to: pasteboard)
            }
        }

        return .sent
    }

    private func captureSnapshot(from pasteboard: NSPasteboard) -> PasteboardSnapshot? {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else { return nil }
        var captured: [[NSPasteboard.PasteboardType: Data]] = []
        for item in items {
            var map: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    map[type] = data
                }
            }
            if !map.isEmpty { captured.append(map) }
        }
        return captured.isEmpty ? nil : PasteboardSnapshot(items: captured)
    }

    private static func restore(_ snapshot: PasteboardSnapshot, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let items: [NSPasteboardItem] = snapshot.items.map { entry in
            let item = NSPasteboardItem()
            for (type, data) in entry {
                item.setData(data, forType: type)
            }
            return item
        }
        if !items.isEmpty {
            pasteboard.writeObjects(items)
        }
    }

    private static func sendCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else {
            return
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cgAnnotatedSessionEventTap)
        up.post(tap: .cgAnnotatedSessionEventTap)
    }

    private static func sendReturnKey() {
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) else {
            return
        }
        down.post(tap: .cgAnnotatedSessionEventTap)
        up.post(tap: .cgAnnotatedSessionEventTap)
    }
}
