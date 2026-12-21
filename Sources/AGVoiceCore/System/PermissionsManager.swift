import AppKit
import ApplicationServices
import AVFoundation
import Foundation

public struct AgyAuthStatus: Equatable, Sendable {
    public let executablePath: String?
    public let isSignedIn: Bool
    public let details: String

    public init(executablePath: String?, isSignedIn: Bool, details: String) {
        self.executablePath = executablePath
        self.isSignedIn = isSignedIn
        self.details = details
    }
}

public enum MicrophonePermissionStatus: Equatable, Sendable {
    case authorized
    case notDetermined
    case denied

    public var isGranted: Bool { self == .authorized }
}

public final class PermissionsManager {
    public init() {}

    public func microphoneStatus() -> MicrophonePermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return .authorized
        case .notDetermined:
            return .notDetermined
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .denied
        }
    }

    public func requestMicrophoneAccess() async -> Bool {
        await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                cont.resume(returning: granted)
            }
        }
    }

    public func isAccessibilityGranted() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    public func promptForAccessibility() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    public func isScreenRecordingGranted() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public func requestScreenRecordingAccess() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public func checkAgyStatus(customPath: String = "") async -> AgyAuthStatus {
        guard let execPath = AgyACPClient.resolveExecutable(customPath: customPath) else {
            return AgyAuthStatus(
                executablePath: nil,
                isSignedIn: false,
                details: "agy CLI not found. Install Antigravity CLI or set its path below."
            )
        }

        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: execPath)
                proc.arguments = ["login", "--status"]

                var env = ProcessInfo.processInfo.environment
                let home = NSHomeDirectory()
                let extraPaths = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
                let current = env["PATH"] ?? ""
                env["PATH"] = (extraPaths + (current.isEmpty ? [] : [current])).joined(separator: ":")
                proc.environment = env

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let outText = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let ok = proc.terminationStatus == 0
                    let details = !outText.isEmpty ? outText : (!errText.isEmpty ? errText : (ok ? "Signed in" : "Not signed in. Run `agy login` in Terminal."))
                    cont.resume(returning: AgyAuthStatus(executablePath: execPath, isSignedIn: ok, details: details))
                } catch {
                    cont.resume(returning: AgyAuthStatus(
                        executablePath: execPath,
                        isSignedIn: false,
                        details: "Failed to run agy: \(error.localizedDescription)"
                    ))
                }
            }
        }
    }
}
