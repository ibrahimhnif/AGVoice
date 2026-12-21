import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public enum DesktopActionError: LocalizedError, Sendable {
    case accessibilityRequired
    case blockedShortcut(String)
    case invalidHotkey(String)

    public var errorDescription: String? {
        switch self {
        case .accessibilityRequired:
            return "Accessibility permission is required for Agent click/type actions."
        case .blockedShortcut(let combo):
            return "Blocked potentially destructive shortcut: \(combo)."
        case .invalidHotkey(let combo):
            return "Unsupported key combination: \(combo)."
        }
    }
}

/// Executes guarded macOS pointer & keyboard actions from normalized 0...1000 screen coordinates.
public final class DesktopActionExecutor {
    public init() {}

    /// Converts normalized (0...1000, 0...1000) top-left coordinates to global CGEvent display coordinates.
    public static func normalizedToDisplayPoint(x: Double, y: Double, displayFrame: CGRect) -> CGPoint {
        let clampedX = max(0, min(1000, x)) / 1000.0
        let clampedY = max(0, min(1000, y)) / 1000.0
        return CGPoint(
            x: displayFrame.origin.x + displayFrame.width * clampedX,
            y: displayFrame.origin.y + displayFrame.height * clampedY
        )
    }

    public static func isBlockedHotkey(_ keys: [String]) -> Bool {
        let norm = Set(keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let hasCmd = norm.contains("cmd") || norm.contains("command") || norm.contains("meta")
        if hasCmd && norm.contains("q") { return true }
        if hasCmd && (norm.contains("opt") || norm.contains("option") || norm.contains("alt")) && norm.contains("esc") {
            return true
        }
        return false
    }

    @MainActor
    public func openURL(_ rawURL: String) throws {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: normalized),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            throw DesktopActionError.invalidHotkey("Invalid URL: \(rawURL)")
        }
        NSWorkspace.shared.open(url)
    }

    @MainActor
    public func focusApp(_ appName: String) throws -> String {
        let query = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else {
            throw DesktopActionError.invalidHotkey("Empty app name")
        }

        // 1. Try already-running apps first (fast, exact/substring match)
        if let running = NSWorkspace.shared.runningApplications.first(where: { app in
            let name = (app.localizedName ?? "").lowercased()
            let bundle = (app.bundleIdentifier ?? "").lowercased()
            return name == query || name.contains(query) || bundle.contains(query)
        }) {
            running.activate(options: [.activateAllWindows])
            return running.localizedName ?? appName
        }

        // 2. Try launching via /usr/bin/open -a
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", appName]
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw DesktopActionError.invalidHotkey("Could not open app: \(appName)")
        }
        return appName
    }

    @MainActor
    public func click(x: Double, y: Double, doubleClick: Bool, rightClick: Bool = false, displayFrame: CGRect) throws {
        guard AXIsProcessTrusted() else { throw DesktopActionError.accessibilityRequired }
        let pt = Self.normalizedToDisplayPoint(x: x, y: y, displayFrame: displayFrame)
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }

        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(30_000)

        if rightClick {
            CGEvent(mouseEventSource: src, mouseType: .rightMouseDown, mouseCursorPosition: pt, mouseButton: .right)?
                .post(tap: .cghidEventTap)
            usleep(25_000)
            CGEvent(mouseEventSource: src, mouseType: .rightMouseUp, mouseCursorPosition: pt, mouseButton: .right)?
                .post(tap: .cghidEventTap)
            return
        }

        let clicks = doubleClick ? 2 : 1
        for clickIndex in 1...clicks {
            let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)
            let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)
            down?.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            up?.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            down?.post(tap: .cghidEventTap)
            usleep(25_000)
            up?.post(tap: .cghidEventTap)
            if clickIndex < clicks { usleep(45_000) }
        }
    }

    @MainActor
    public func typeText(_ text: String, clearExisting: Bool = false, pressEnter: Bool) async throws {
        guard AXIsProcessTrusted() else { throw DesktopActionError.accessibilityRequired }
        if clearExisting {
            try pressHotkey(["cmd", "a"])
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        let pasteboard = NSPasteboard.general
        let previousText = pasteboard.string(forType: .string)

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let injectedChange = pasteboard.changeCount

        try pressHotkey(["cmd", "v"])
        try? await Task.sleep(nanoseconds: 120_000_000)

        if pressEnter {
            try pressHotkey(["enter"])
        }

        try? await Task.sleep(nanoseconds: 280_000_000)
        if pasteboard.changeCount == injectedChange, let previousText {
            pasteboard.clearContents()
            pasteboard.setString(previousText, forType: .string)
        }
    }

    @MainActor
    public func pressHotkey(_ keys: [String]) throws {
        guard AXIsProcessTrusted() else { throw DesktopActionError.accessibilityRequired }
        let joined = keys.joined(separator: "+")
        if Self.isBlockedHotkey(keys) {
            throw DesktopActionError.blockedShortcut(joined)
        }

        var flags: CGEventFlags = []
        var keyCode: CGKeyCode?

        for raw in keys {
            let k = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch k {
            case "cmd", "command", "meta": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default:
                keyCode = Self.keyCodeForName(k)
            }
        }

        guard let code = keyCode else {
            throw DesktopActionError.invalidHotkey(joined)
        }

        guard let src = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) else {
            return
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        usleep(18_000)
        up.post(tap: .cghidEventTap)
    }

    @MainActor
    public func drag(fromX: Double, fromY: Double, toX: Double, toY: Double, displayFrame: CGRect) throws {
        guard AXIsProcessTrusted() else { throw DesktopActionError.accessibilityRequired }
        let start = Self.normalizedToDisplayPoint(x: fromX, y: fromY, displayFrame: displayFrame)
        let end = Self.normalizedToDisplayPoint(x: toX, y: toY, displayFrame: displayFrame)
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }

        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(25_000)

        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(30_000)

        let steps = 10
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let p = CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)?
                .post(tap: .cghidEventTap)
            usleep(16_000)
        }

        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }

    @MainActor
    public func scroll(x: Double, y: Double, deltaY: Int, displayFrame: CGRect) throws {
        guard AXIsProcessTrusted() else { throw DesktopActionError.accessibilityRequired }
        let pt = Self.normalizedToDisplayPoint(x: x, y: y, displayFrame: displayFrame)
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }

        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(20_000)

        let clampedDelta = Int32(max(-30, min(30, deltaY)))
        if let scrollEv = CGEvent(
            scrollWheelEvent2Source: src,
            units: .line,
            wheelCount: 1,
            wheel1: clampedDelta,
            wheel2: 0,
            wheel3: 0
        ) {
            scrollEv.post(tap: .cghidEventTap)
        }
    }

    public static func keyCodeForName(_ key: String) -> CGKeyCode? {
        switch key {
        case "a": return 0
        case "s": return 1
        case "d": return 2
        case "f": return 3
        case "h": return 4
        case "g": return 5
        case "z": return 6
        case "x": return 7
        case "c": return 8
        case "v": return 9
        case "b": return 11
        case "q": return 12
        case "w": return 13
        case "e": return 14
        case "r": return 15
        case "y": return 16
        case "t": return 17
        case "1": return 18
        case "2": return 19
        case "3": return 20
        case "4": return 21
        case "6": return 22
        case "5": return 23
        case "9": return 25
        case "7": return 26
        case "8": return 28
        case "0": return 29
        case "o": return 31
        case "u": return 32
        case "i": return 34
        case "p": return 35
        case "l": return 37
        case "j": return 38
        case "k": return 40
        case "n": return 45
        case "m": return 46
        case "return", "enter": return 36
        case "tab": return 48
        case "space": return 49
        case "backspace", "delete": return 51
        case "esc", "escape": return 53
        case "left": return 123
        case "right": return 124
        case "down": return 125
        case "up": return 126
        case "minus", "-": return 27
        case "equal", "=": return 24
        case "comma", ",": return 43
        case "period", ".": return 47
        case "slash", "/": return 44
        case "bracketleft", "[": return 33
        case "bracketright", "]": return 30
        default: return nil
        }
    }
}
