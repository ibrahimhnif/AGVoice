import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public enum TextInjectionResult: Equatable, Sendable {
    case pasted
    case copiedOnly
}

public final class TextInjector {
    private struct PasteboardSnapshot {
        let items: [[NSPasteboard.PasteboardType: Data]]
    }

    public init() {}

    @MainActor
    public func inject(
        text: String,
        autoPaste: Bool,
        restoreClipboard: Bool
    ) -> TextInjectionResult {
        let pasteboard = NSPasteboard.general
        let snapshot = (autoPaste && restoreClipboard) ? captureSnapshot(from: pasteboard) : nil

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let injectedChangeCount = pasteboard.changeCount

        guard autoPaste, AXIsProcessTrusted() else {
            return .copiedOnly
        }

        // Brief delay so pasteboard updates settle before synthetic Cmd+V hits the frontmost app.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            Self.sendCommandV()

            if let snapshot {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                    guard pasteboard.changeCount == injectedChangeCount else { return }
                    Self.restore(snapshot, to: pasteboard)
                }
            }
        }

        return .pasted
    }

    @MainActor
    public func copyToClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Synthesizes a global macOS keyboard shortcut (requires Accessibility permission).
    @MainActor
    @discardableResult
    public func sendShortcut(_ shortcut: HotkeyShortcut) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let source = CGEventSource(stateID: .combinedSessionState)
        let keyCode = CGKeyCode(shortcut.keyCode)
        let flags = shortcut.modifiers

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return false
        }

        keyDown.flags = flags
        keyUp.flags = flags
        keyDown.post(tap: .cgAnnotatedSessionEventTap)
        keyUp.post(tap: .cgAnnotatedSessionEventTap)
        return true
    }

    private func captureSnapshot(from pasteboard: NSPasteboard) -> PasteboardSnapshot? {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else {
            return nil
        }

        var captured: [[NSPasteboard.PasteboardType: Data]] = []
        for item in items {
            var typeMap: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    typeMap[type] = data
                }
            }
            if !typeMap.isEmpty {
                captured.append(typeMap)
            }
        }
        return captured.isEmpty ? nil : PasteboardSnapshot(items: captured)
    }

    private static func restore(_ snapshot: PasteboardSnapshot, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        var restoredItems: [NSPasteboardItem] = []
        for entry in snapshot.items {
            let item = NSPasteboardItem()
            for (type, data) in entry {
                item.setData(data, forType: type)
            }
            restoredItems.append(item)
        }
        if !restoredItems.isEmpty {
            pasteboard.writeObjects(restoredItems)
        }
    }

    private static func sendCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let vKeyCode: CGKeyCode = 9 // kVK_ANSI_V

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false) else {
            return
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cgAnnotatedSessionEventTap)
        keyUp.post(tap: .cgAnnotatedSessionEventTap)
    }
}
