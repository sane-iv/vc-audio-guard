// Draws the DMG window background (660 × 440 pt) at 1x and 2x.
// usage: swift Scripts/make-dmg-background.swift <out-dir> <version>
import AppKit

let args = CommandLine.arguments
let outDir = URL(fileURLWithPath: args.count > 1 ? args[1] : ".")
let version = args.count > 2 ? args[2] : ""
let size = NSSize(width: 660, height: 440)

func draw(scale: CGFloat) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let bounds = NSRect(origin: .zero, size: size)

    // Calm, flat background with a slightly darker band for the supporting files.
    NSColor(calibratedWhite: 0.975, alpha: 1).setFill()
    bounds.fill()
    NSColor(calibratedWhite: 0.93, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: size.width, height: 170).fill()
    NSColor(calibratedWhite: 0.86, alpha: 1).setFill()
    NSRect(x: 0, y: 170, width: size.width, height: 1).fill()

    func text(_ string: String, at point: NSPoint, size: CGFloat, weight: NSFont.Weight, color: NSColor, center: Bool = true) {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color]
        let measured = (string as NSString).size(withAttributes: attributes)
        let origin = center ? NSPoint(x: point.x - measured.width / 2, y: point.y) : point
        (string as NSString).draw(at: origin, withAttributes: attributes)
    }

    text("VC Audio Guard", at: NSPoint(x: size.width / 2, y: 384), size: 20, weight: .semibold, color: NSColor(calibratedWhite: 0.12, alpha: 1))
    text("Drag the app to Applications to install\(version.isEmpty ? "" : " · version \(version)")",
         at: NSPoint(x: size.width / 2, y: 362), size: 12, weight: .regular, color: NSColor(calibratedWhite: 0.42, alpha: 1))

    // Arrow between the app (x 180) and Applications (x 480) icons, at icon centre height (y 240).
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 262, y: 240))
    arrow.line(to: NSPoint(x: 392, y: 240))
    arrow.lineWidth = 2.5
    arrow.lineCapStyle = .round
    NSColor(calibratedWhite: 0.62, alpha: 1).setStroke()
    arrow.stroke()
    let head = NSBezierPath()
    head.move(to: NSPoint(x: 382, y: 250))
    head.line(to: NSPoint(x: 396, y: 240))
    head.line(to: NSPoint(x: 382, y: 230))
    head.lineWidth = 2.5
    head.lineCapStyle = .round
    head.lineJoinStyle = .round
    head.stroke()

    text("Then open the app. Browser extension setup, help and the uninstaller are below.",
         at: NSPoint(x: size.width / 2, y: 142), size: 11.5, weight: .regular, color: NSColor(calibratedWhite: 0.40, alpha: 1))

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
try draw(scale: 1).write(to: outDir.appendingPathComponent("background.png"))
try draw(scale: 2).write(to: outDir.appendingPathComponent("background@2x.png"))
print("background written to \(outDir.path)")
