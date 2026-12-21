import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public struct CapturedScreenSnapshot: Sendable {
    public let jpegData: Data
    public let displayFrame: CGRect
    public let activeAppName: String
    public let uiContextSummary: String
    public let fingerprint: ScreenFrameFingerprint

    public init(
        jpegData: Data,
        displayFrame: CGRect,
        activeAppName: String,
        uiContextSummary: String,
        fingerprint: ScreenFrameFingerprint
    ) {
        self.jpegData = jpegData
        self.displayFrame = displayFrame
        self.activeAppName = activeAppName
        self.uiContextSummary = uiContextSummary
        self.fingerprint = fingerprint
    }
}

public enum ConditionalCaptureOutcome: Sendable {
    case captured(CapturedScreenSnapshot)
    case unchanged(ScreenFrameFingerprint)
}

public enum ScreenCaptureError: LocalizedError, Sendable {
    case permissionDenied
    case noDisplayAvailable
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission required for Skydive. Enable it in Settings → Setup & Engine."
        case .noDisplayAvailable:
            return "No active macOS display found to capture."
        case .encodingFailed:
            return "Failed to encode compressed screen JPEG."
        }
    }
}

/// Captures a single on-demand downscaled JPEG screenshot + lightweight AX UI element summary.
/// Never runs continuous video streaming — keeping Gemini Live vision costs minimal.
public final class ScreenCaptureHelper {
    public init() {}

    public func captureActiveDisplay(
        maxDimension: Int = 1024,
        jpegQuality: CGFloat = 0.65
    ) async throws -> CapturedScreenSnapshot {
        switch try await captureConditional(
            previousFingerprint: nil,
            maxDimension: maxDimension,
            jpegQuality: jpegQuality,
            includeAXSummary: true
        ) {
        case .captured(let snap):
            return snap
        case .unchanged:
            throw ScreenCaptureError.encodingFailed
        }
    }

    /// Smart change-detected screen capture: skips JPEG encoding & AX traversal when the
    /// 16x16 perceptual grid hasn't changed meaningfully from `previousFingerprint`.
    public func captureConditional(
        previousFingerprint: ScreenFrameFingerprint?,
        maxDimension: Int = 1024,
        jpegQuality: CGFloat = 0.65,
        includeAXSummary: Bool = false
    ) async throws -> ConditionalCaptureOutcome {
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenCaptureError.permissionDenied
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let (activeScreenFrame, frontBundleId) = await MainActor.run {
            let mouseLoc = NSEvent.mouseLocation
            let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLoc) }) ?? NSScreen.main ?? NSScreen.screens.first
            let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            return (frame, NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        }

        let targetDisplay = content.displays.first(where: { display in
            abs(display.frame.origin.x - activeScreenFrame.origin.x) < 10
        }) ?? content.displays.first

        guard let display = targetDisplay else {
            throw ScreenCaptureError.noDisplayAvailable
        }

        // Exclude AGVoice's own HUD / highlight overlay from the screenshot
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == ownPID }
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

        let srcW = CGFloat(display.width)
        let srcH = CGFloat(display.height)
        let clampedMax = CGFloat(max(512, min(1600, maxDimension)))
        let scale = min(1.0, clampedMax / max(srcW, srcH))
        let outW = max(1, Int((srcW * scale).rounded()))
        let outH = max(1, Int((srcH * scale).rounded()))

        let config = SCStreamConfiguration()
        config.width = outW
        config.height = outH
        config.scalesToFit = true
        config.showsCursor = true

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let fp = ScreenDiffDetector.fingerprint(cgImage: cgImage, appBundleId: frontBundleId)

        if let previousFingerprint {
            let diff = ScreenDiffDetector.compare(previous: previousFingerprint, current: fp)
            if !diff.isSignificant {
                return .unchanged(fp)
            }
        }

        guard let jpegData = encodeJPEG(cgImage: cgImage, quality: jpegQuality) else {
            throw ScreenCaptureError.encodingFailed
        }

        let (appName, uiSummary): (String, String)
        if includeAXSummary {
            (appName, uiSummary) = await MainActor.run {
                extractCompactAXSummary(displayFrame: display.frame)
            }
        } else {
            appName = await MainActor.run {
                NSWorkspace.shared.frontmostApplication?.localizedName ?? "App"
            }
            uiSummary = "Active app: \(appName)"
        }

        return .captured(
            CapturedScreenSnapshot(
                jpegData: jpegData,
                displayFrame: display.frame,
                activeAppName: appName,
                uiContextSummary: uiSummary,
                fingerprint: fp
            )
        )
    }

    private func encodeJPEG(cgImage: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return data as Data
    }

    @MainActor
    private func extractCompactAXSummary(displayFrame: CGRect) -> (String, String) {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            return ("Unknown", "Active app: Unknown")
        }
        let appName = frontApp.localizedName ?? "App"
        guard AXIsProcessTrusted() else {
            return (appName, "Active app: \(appName) (Accessibility not granted for UI tree)")
        }

        let appEl = AXUIElementCreateApplication(frontApp.processIdentifier)
        var winRef: CFTypeRef?
        let hasWin = AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success

        var lines: [String] = ["Active app: \(appName)"]
        if hasWin, let win = winRef {
            let winEl = win as! AXUIElement
            if let title = axString(winEl, kAXTitleAttribute as CFString), !title.isEmpty {
                lines.append("Window: \(title)")
            }

            var collected: [String] = []
            collectInteractiveControls(
                element: winEl,
                displayFrame: displayFrame,
                depth: 0,
                maxDepth: 8,
                limit: 28,
                out: &collected
            )
            if !collected.isEmpty {
                lines.append("Visible UI controls (normalized 0-1000 x,y,w,h):")
                lines.append(contentsOf: collected)
            }
        }
        return (appName, lines.joined(separator: "\n"))
    }

    private func collectInteractiveControls(
        element: AXUIElement,
        displayFrame: CGRect,
        depth: Int,
        maxDepth: Int,
        limit: Int,
        out: inout [String]
    ) {
        guard depth <= maxDepth, out.count < limit else { return }

        let role = axString(element, kAXRoleAttribute as CFString) ?? ""
        let interestingRoles: Set<String> = [
            "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
            "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXTabButton",
            "AXLink", "AXMenuButton"
        ]

        if interestingRoles.contains(role), let frame = axFrame(element), frame.width > 4, frame.height > 4 {
            let label = [
                axString(element, kAXTitleAttribute as CFString),
                axString(element, kAXDescriptionAttribute as CFString),
                axString(element, kAXPlaceholderValueAttribute as CFString)
            ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first(where: { !$0.isEmpty }) ?? ""

            if !label.isEmpty || role == "AXTextField" || role == "AXTextArea" {
                let nx = Int(((frame.origin.x - displayFrame.origin.x) / max(1, displayFrame.width) * 1000).rounded())
                let ny = Int(((frame.origin.y - displayFrame.origin.y) / max(1, displayFrame.height) * 1000).rounded())
                let nw = Int((frame.width / max(1, displayFrame.width) * 1000).rounded())
                let nh = Int((frame.height / max(1, displayFrame.height) * 1000).rounded())
                if nx >= 0, ny >= 0, nx <= 1000, ny <= 1000 {
                    let shortLabel = label.count > 36 ? String(label.prefix(34)) + "…" : label
                    out.append("- \(role.replacingOccurrences(of: "AX", with: "")) \"\(shortLabel)\" [\(nx),\(ny),\(nw),\(nh)]")
                }
            }
        }

        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children.prefix(30) {
                if out.count >= limit { break }
                collectInteractiveControls(
                    element: child,
                    displayFrame: displayFrame,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    limit: limit,
                    out: &out
                )
            }
        }
    }

    private func axString(_ element: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &ref) == .success else { return nil }
        return ref as? String
    }

    private func axFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }
}
