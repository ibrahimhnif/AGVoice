#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/AGVoice.app"
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"

UNIVERSAL=false
MAKE_DMG=false
MAKE_ZIP=false
INSTALL_APP=false
VERSION="1.0.0"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --universal)
            UNIVERSAL=true
            shift
            ;;
        --dmg)
            MAKE_DMG=true
            shift
            ;;
        --zip)
            MAKE_ZIP=true
            shift
            ;;
        --install)
            INSTALL_APP=true
            shift
            ;;
        --version)
            VERSION="${2#v}"
            shift 2
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

cd "$ROOT_DIR"

BUILD_ARGS=(-c release)
ARCH_LABEL="$(uname -m)"
if [[ "$UNIVERSAL" == true ]]; then
    BUILD_ARGS+=(--arch arm64 --arch x86_64)
    ARCH_LABEL="universal"
fi

echo "==> Building AGVoice (${ARCH_LABEL}, v${VERSION})..."
swift build "${BUILD_ARGS[@]}"

BIN_PATH="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)/AGVoice"
if [[ ! -f "$BIN_PATH" ]]; then
    echo "Error: release binary not found at $BIN_PATH" >&2
    exit 1
fi

echo "==> Generating AppIcon.icns..."
rm -rf "$APP_BUNDLE" "$ICONSET_DIR"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources" "$ICONSET_DIR"

swift - "$ICONSET_DIR" <<'SWIFT'
import AppKit
import Foundation

let iconsetPath = CommandLine.arguments[1]
let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (filename, px) in sizes {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fatalError("Failed to allocate bitmap rep")
    }
    rep.size = NSSize(width: px, height: px)

    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("Failed to create graphics context")
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx

    let rect = NSRect(x: 0, y: 0, width: px, height: px)
    let inset = CGFloat(px) * 0.04
    let corner = CGFloat(px) * 0.22
    let path = NSBezierPath(roundedRect: rect.insetBy(dx: inset, dy: inset), xRadius: corner, yRadius: corner)

    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.09, green: 0.13, blue: 0.28, alpha: 1.0),
        NSColor(calibratedRed: 0.16, green: 0.36, blue: 0.88, alpha: 1.0),
        NSColor(calibratedRed: 0.36, green: 0.62, blue: 0.98, alpha: 1.0)
    ])!
    gradient.draw(in: path, angle: -45)

    // Draw clean geometric microphone icon (headless-safe on CI without WindowServer)
    let fpx = CGFloat(px)
    let cx = fpx * 0.5
    NSColor.white.setFill()
    NSColor.white.setStroke()

    // Mic capsule
    let capW = fpx * 0.22
    let capH = fpx * 0.36
    let capRect = NSRect(x: cx - capW / 2, y: fpx * 0.40, width: capW, height: capH)
    NSBezierPath(roundedRect: capRect, xRadius: capW / 2, yRadius: capW / 2).fill()

    // U-shaped cradle arc
    let arcPath = NSBezierPath()
    let arcRadius = fpx * 0.20
    let arcCenterY = fpx * 0.50
    arcPath.appendArc(
        withCenter: NSPoint(x: cx, y: arcCenterY),
        radius: arcRadius,
        startAngle: 180,
        endAngle: 360,
        clockwise: false
    )
    arcPath.lineWidth = max(1.5, fpx * 0.055)
    arcPath.lineCapStyle = .round
    arcPath.stroke()

    // Stand stem
    let stemPath = NSBezierPath()
    stemPath.move(to: NSPoint(x: cx, y: arcCenterY - arcRadius))
    stemPath.line(to: NSPoint(x: cx, y: fpx * 0.20))
    stemPath.lineWidth = max(1.5, fpx * 0.055)
    stemPath.lineCapStyle = .round
    stemPath.stroke()

    // Base bar
    let basePath = NSBezierPath()
    basePath.move(to: NSPoint(x: cx - fpx * 0.14, y: fpx * 0.20))
    basePath.line(to: NSPoint(x: cx + fpx * 0.14, y: fpx * 0.20))
    basePath.lineWidth = max(1.5, fpx * 0.055)
    basePath.lineCapStyle = .round
    basePath.stroke()

    NSGraphicsContext.restoreGraphicsState()

    guard let png = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG")
    }
    let outURL = URL(fileURLWithPath: iconsetPath).appendingPathComponent(filename)
    try png.write(to: outURL)
}
SWIFT

iconutil -c icns "$ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET_DIR"

echo "==> Assembling AGVoice.app..."
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/AGVoice"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP_BUNDLE/Contents/Info.plist"
chmod +x "$APP_BUNDLE/Contents/MacOS/AGVoice"

echo "==> Signing AGVoice.app (ad-hoc, stable bundle ID)..."
codesign --force --deep --sign - --identifier com.agvoice.app "$APP_BUNDLE"
codesign --verify --verbose "$APP_BUNDLE"

echo "==> Built: $APP_BUNDLE"

ARTIFACT_PREFIX="AGVoice-v${VERSION}-macOS-${ARCH_LABEL}"

if [[ "$MAKE_ZIP" == true ]]; then
    ZIP_PATH="$BUILD_DIR/${ARTIFACT_PREFIX}.zip"
    rm -f "$ZIP_PATH"
    echo "==> Packaging ZIP: $ZIP_PATH"
    ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"
fi

if [[ "$MAKE_DMG" == true ]]; then
    DMG_STAGE="$BUILD_DIR/dmg-stage"
    DMG_PATH="$BUILD_DIR/${ARTIFACT_PREFIX}.dmg"
    rm -rf "$DMG_STAGE" "$DMG_PATH"
    mkdir -p "$DMG_STAGE"
    cp -R "$APP_BUNDLE" "$DMG_STAGE/AGVoice.app"
    ln -s /Applications "$DMG_STAGE/Applications"
    echo "==> Packaging DMG: $DMG_PATH"
    hdiutil create \
        -volname "AGVoice v${VERSION}" \
        -srcfolder "$DMG_STAGE" \
        -ov \
        -format UDZO \
        "$DMG_PATH"
    rm -rf "$DMG_STAGE"
fi

if [[ "$INSTALL_APP" == true ]]; then
    echo "==> Installing to /Applications/AGVoice.app..."
    rm -rf /Applications/AGVoice.app
    cp -R "$APP_BUNDLE" /Applications/AGVoice.app
    echo "==> Installed: /Applications/AGVoice.app"
fi
