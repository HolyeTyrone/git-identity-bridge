import Foundation
import AppKit

// A native vector drawing rasterized at each macOS icon size; no external assets.
let taskRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let taskIconset = taskRoot.appendingPathComponent("build/AppIcon.iconset")
try FileManager.default.createDirectory(at: taskIconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let factor = CGFloat(pixels) / 1024
        NSGraphicsContext.current!.cgContext.scaleBy(x: factor, y: factor)
        let background = NSBezierPath(roundedRect: NSRect(x: 52, y: 52, width: 920, height: 920), xRadius: 215, yRadius: 215)
        NSGradient(starting: NSColor(srgbRed: 0.08, green: 0.22, blue: 0.36, alpha: 1), ending: NSColor(srgbRed: 0.08, green: 0.46, blue: 0.56, alpha: 1))!.draw(in: background, angle: 60)
        let path = NSBezierPath(); path.move(to: NSPoint(x: 315, y: 300)); path.line(to: NSPoint(x: 315, y: 724)); path.move(to: NSPoint(x: 315, y: 420)); path.curve(to: NSPoint(x: 709, y: 620), controlPoint1: NSPoint(x: 315, y: 620), controlPoint2: NSPoint(x: 709, y: 420)); path.line(to: NSPoint(x: 709, y: 724)); path.lineWidth = 68; path.lineCapStyle = .round
        NSColor(srgbRed: 0.74, green: 0.96, blue: 0.9, alpha: 1).setStroke(); path.stroke()
        for (x, y) in [(315, 300), (315, 724), (709, 724)] {
            NSColor.white.setFill(); NSBezierPath(ovalIn: NSRect(x: CGFloat(x - 88), y: CGFloat(y - 88), width: 176, height: 176)).fill()
            NSColor(srgbRed: 0.17, green: 0.63, blue: 0.64, alpha: 1).setFill(); NSBezierPath(ovalIn: NSRect(x: CGFloat(x - 39), y: CGFloat(y - 39), width: 78, height: 78)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        try bitmap.representation(using: .png, properties: [:])!.write(to: taskIconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
let taskProcess = Process(); taskProcess.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil"); taskProcess.arguments = ["-c", "icns", taskIconset.path, "-o", taskRoot.appendingPathComponent("App/Resources/AppIcon.icns").path]
try taskProcess.run(); taskProcess.waitUntilExit()
guard taskProcess.terminationStatus == 0 else { fatalError("iconutil failed") }
