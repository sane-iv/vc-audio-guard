// Renders the VC Audio Guard icon: a microphone inside a shield on a dark
// rounded square. Usage: swift make-icons.swift <iconset-dir> <extension-icons-dir>
import AppKit

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: make-icons.swift <iconset-dir> <extension-icons-dir>\n".utf8))
    exit(64)
}
let iconset = URL(fileURLWithPath: arguments[1])
let extensionIcons = URL(fileURLWithPath: arguments[2])

func symbol(_ name: String, size: CGFloat, color: NSColor, weight: NSFont.Weight = .semibold) -> NSImage {
    let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(config)!
}

func render(_ pixels: Int, rounded: Bool) -> Data {
    let size = CGFloat(pixels)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = rounded ? size * 0.1 : 0
    let tile = NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
    let path = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
    NSColor(calibratedRed: 0.11, green: 0.13, blue: 0.16, alpha: 1).setFill()
    path.fill()
    let shield = symbol("shield.fill", size: tile.width * 0.52, color: NSColor(calibratedRed: 0.19, green: 0.82, blue: 0.35, alpha: 1))
    let shieldRect = NSRect(x: tile.midX - shield.size.width / 2, y: tile.midY - shield.size.height / 2,
                            width: shield.size.width, height: shield.size.height)
    shield.draw(in: shieldRect)
    let mic = symbol("mic.fill", size: tile.width * 0.26, color: NSColor(calibratedRed: 0.11, green: 0.13, blue: 0.16, alpha: 1), weight: .bold)
    let micRect = NSRect(x: tile.midX - mic.size.width / 2, y: shieldRect.midY - mic.size.height / 2 + tile.width * 0.02,
                         width: mic.size.width, height: mic.size.height)
    mic.draw(in: micRect)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: extensionIcons, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try render(base, rounded: true).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try render(base * 2, rounded: true).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
for pixels in [16, 32, 48, 128] {
    try render(pixels, rounded: false).write(to: extensionIcons.appendingPathComponent("icon\(pixels).png"))
}
print("icons written")
