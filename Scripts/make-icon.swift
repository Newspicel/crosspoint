// Draws the app icon and writes AppIcon.icns.
// Usage: swift Scripts/make-icon.swift <output.icns>
import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "AppIcon.icns")
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("Crosspoint-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func draw(size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let unit = size / 1024

    // Rounded tile with the standard macOS margin.
    let tile = NSRect(x: 100 * unit, y: 100 * unit, width: 824 * unit, height: 824 * unit)
    let shape = NSBezierPath(roundedRect: tile, xRadius: 186 * unit, yRadius: 186 * unit)
    NSGradient(colors: [NSColor(white: 0.99, alpha: 1), NSColor(white: 0.89, alpha: 1)])!.draw(in: shape, angle: -90)
    // A hairline edge, so the tile holds its shape on a white background.
    NSColor(white: 0, alpha: 0.12).setStroke()
    shape.lineWidth = 3 * unit
    shape.stroke()

    // A 4x4 pin matrix: holes, three pins, and the wires that reach them.
    let ink = NSColor(red: 0.10, green: 0.42, blue: 1.0, alpha: 1)
    let origin = NSPoint(x: 302 * unit, y: 302 * unit)
    let step = 140 * unit
    func center(_ column: Int, _ row: Int) -> NSPoint {
        NSPoint(x: origin.x + CGFloat(column) * step, y: origin.y + CGFloat(3 - row) * step)
    }
    let pins = [(0, 0), (2, 1), (3, 3)]

    for (column, row) in pins {
        let point = center(column, row)
        let wire = NSBezierPath()
        wire.move(to: NSPoint(x: tile.minX, y: point.y))
        wire.line(to: point)
        wire.line(to: NSPoint(x: point.x, y: tile.maxY))
        wire.lineWidth = 14 * unit
        wire.lineJoinStyle = .round
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        ink.withAlphaComponent(0.45).setStroke()
        wire.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }
    for row in 0..<4 {
        for column in 0..<4 {
            let point = center(column, row)
            let connected = pins.contains { $0.0 == column && $0.1 == row }
            let radius = (connected ? 50 : 15) * unit
            let dot = NSBezierPath(ovalIn: NSRect(x: point.x - radius, y: point.y - radius,
                                                  width: radius * 2, height: radius * 2))
            (connected ? ink : NSColor(white: 0, alpha: 0.22)).setFill()
            dot.fill()
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let rep = draw(size: CGFloat(points * scale))
    let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
    try rep.representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent(name))
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try process.run()
process.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
exit(process.terminationStatus)
