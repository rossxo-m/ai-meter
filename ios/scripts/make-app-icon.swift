import AppKit
import ImageIO

// The same vector gauge as scripts/make-icon.swift, on an opaque iOS background.
// iOS applies the icon mask, so the supplied square has no transparent border.
guard CommandLine.arguments.count == 2 else {
    fatalError("Usage: swift ios/scripts/make-app-icon.swift <output.png>")
}
let output = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
let bitmap = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8,
    bytesPerRow: 1024 * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
NSColor(calibratedRed: 0.10, green: 0.13, blue: 0.16, alpha: 1).setFill()
NSBezierPath(rect: NSRect(x: 0, y: 0, width: 1024, height: 1024)).fill()
let track = NSBezierPath(ovalIn: NSRect(x: 220, y: 220, width: 584, height: 584))
track.lineWidth = 64
NSColor.white.withAlphaComponent(0.22).setStroke()
track.stroke()
let arc = NSBezierPath()
arc.appendArc(withCenter: NSPoint(x: 512, y: 512), radius: 292, startAngle: 90, endAngle: -155, clockwise: true)
arc.lineWidth = 64
arc.lineCapStyle = .round
NSColor(calibratedRed: 0.38, green: 0.90, blue: 0.73, alpha: 1).setStroke()
arc.stroke()
let needle = NSBezierPath()
needle.move(to: NSPoint(x: 512, y: 512))
needle.line(to: NSPoint(x: 635, y: 635))
needle.lineWidth = 52
needle.lineCapStyle = .round
NSColor.white.setStroke()
needle.stroke()
NSColor.white.setFill()
NSBezierPath(ovalIn: NSRect(x: 468, y: 468, width: 88, height: 88)).fill()
NSGraphicsContext.restoreGraphicsState()
let destination = CGImageDestinationCreateWithURL(output as CFURL, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(destination, bitmap.makeImage()!, nil)
precondition(CGImageDestinationFinalize(destination), "Could not write app icon")
