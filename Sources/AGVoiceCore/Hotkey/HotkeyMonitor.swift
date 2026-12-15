import CoreGraphics
import Foundation

public final class HotkeyMonitor {
    public var onAction: ((HotkeyStateMachine.Action) -> Void)?

    public var shortcut: HotkeyShortcut {
        didSet {
            lock.lock()
            _shortcut = shortcut
            activeShortcutKeyDown = false
            soloModifierChordingCancelled = false
            lock.unlock()
        }
    }

    public var holdThresholdSeconds: TimeInterval {
        didSet {
            lock.lock()
            stateMachine.holdThresholdSeconds = holdThresholdSeconds
            lock.unlock()
        }
    }

    /// When true (e.g. recording a new shortcut in Settings), global capture passes events through.
    public var isSuspended: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isSuspended
        }
        set {
            lock.lock()
            _isSuspended = newValue
            if newValue {
                activeShortcutKeyDown = false
                soloModifierChordingCancelled = false
                stateMachine.reset()
            }
            lock.unlock()
        }
    }

    private let lock = NSLock()
    private var _shortcut: HotkeyShortcut
    private var _isSuspended = false
    private var stateMachine: HotkeyStateMachine
    private var activeShortcutKeyDown = false
    private var soloModifierChordingCancelled = false

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    public init(shortcut: HotkeyShortcut = .defaultShortcut, holdThresholdSeconds: TimeInterval = 0.30) {
        self.shortcut = shortcut
        self._shortcut = shortcut
        self.holdThresholdSeconds = holdThresholdSeconds
        self.stateMachine = HotkeyStateMachine(holdThresholdSeconds: holdThresholdSeconds)
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        eventTap != nil
    }

    @discardableResult
    public func start() -> Bool {
        guard eventTap == nil else { return true }

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
                return monitor.handleCGEvent(type: type, event: event)
            },
            userInfo: userInfo
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    public func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        runLoopSource = nil
        eventTap = nil

        lock.lock()
        activeShortcutKeyDown = false
        soloModifierChordingCancelled = false
        stateMachine.reset()
        lock.unlock()
    }

    public func resetState() {
        lock.lock()
        activeShortcutKeyDown = false
        soloModifierChordingCancelled = false
        stateMachine.reset()
        lock.unlock()
    }

    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        lock.lock()
        if _isSuspended {
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }

        let currentShortcut = _shortcut
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        // Use hardware HID timestamp (nanoseconds) so Main Thread audio engine startup never skews tap/hold/double-tap timing!
        let eventTime = Date(timeIntervalSinceReferenceDate: TimeInterval(event.timestamp) / 1_000_000_000.0)
        var action: HotkeyStateMachine.Action = .none
        var suppress = false

        if currentShortcut.isSoloModifier {
            switch type {
            case .flagsChanged:
                if !activeShortcutKeyDown && currentShortcut.matchesSoloModifierDown(keyCode: keyCode, flags: flags) {
                    activeShortcutKeyDown = true
                    soloModifierChordingCancelled = false
                    action = stateMachine.handle(.shortcutDown(eventTime))
                    if action == .toggleConversationMode {
                        activeShortcutKeyDown = false
                    }
                } else if activeShortcutKeyDown {
                    if currentShortcut.matchesSoloModifierUp(keyCode: keyCode, flags: flags) {
                        activeShortcutKeyDown = false
                        if !soloModifierChordingCancelled {
                            action = stateMachine.handle(.shortcutUp(eventTime))
                        }
                        soloModifierChordingCancelled = false
                    } else if let soloFlag = currentShortcut.soloModifierFlag {
                        let otherMods = flags.intersection(HotkeyShortcut.relevantModifierMask).subtracting(soloFlag)
                        if !otherMods.isEmpty && !soloModifierChordingCancelled {
                            // User combined the solo modifier with another modifier (e.g. Right Ctrl + Cmd).
                            soloModifierChordingCancelled = true
                            action = stateMachine.handle(.escapePressed)
                        }
                    }
                }

            case .keyDown:
                if keyCode == 53 && stateMachine.isRecording {
                    activeShortcutKeyDown = false
                    soloModifierChordingCancelled = false
                    action = stateMachine.handle(.escapePressed)
                    suppress = true
                } else if activeShortcutKeyDown && !soloModifierChordingCancelled {
                    // User pressed a chord like Right Ctrl + C; cancel accidental dictation and pass key through.
                    soloModifierChordingCancelled = true
                    action = stateMachine.handle(.escapePressed)
                }

            default:
                break
            }
        } else {
            switch type {
            case .keyDown:
                if keyCode == 53 && stateMachine.isRecording {
                    activeShortcutKeyDown = false
                    action = stateMachine.handle(.escapePressed)
                    suppress = true
                } else if currentShortcut.matches(keyCode: keyCode, flags: flags) {
                    activeShortcutKeyDown = true
                    action = stateMachine.handle(.shortcutDown(eventTime))
                    if action == .toggleConversationMode {
                        activeShortcutKeyDown = false
                    }
                    suppress = true
                }

            case .keyUp:
                if activeShortcutKeyDown && keyCode == currentShortcut.keyCode {
                    activeShortcutKeyDown = false
                    action = stateMachine.handle(.shortcutUp(eventTime))
                    suppress = true
                }

            case .flagsChanged:
                if activeShortcutKeyDown {
                    let normalized = flags.intersection(HotkeyShortcut.relevantModifierMask)
                    if !normalized.contains(currentShortcut.modifiers) {
                        activeShortcutKeyDown = false
                        action = stateMachine.handle(.shortcutUp(eventTime))
                    }
                }

            default:
                break
            }
        }

        lock.unlock()

        if action != .none {
            let callback = onAction
            DispatchQueue.main.async {
                callback?(action)
            }
        }

        return suppress ? nil : Unmanaged.passUnretained(event)
    }
}
