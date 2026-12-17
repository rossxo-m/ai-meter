import AppKit

/// Small vector marks that identify each provider in the menu bar and panel.
/// Claude keeps its orange spark; the others follow the label color for light and dark menus.
enum ProviderGlyph {
    static let claudeOrange = NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)

    /// Draws the mark inside `rect` in the current appearance.
    static func draw(_ provider: Provider, in rect: NSRect, alpha: CGFloat = 1) {
        let side = min(rect.width, rect.height)
        let box = NSRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        let center = NSPoint(x: box.midX, y: box.midY)
        switch provider {
        case .claude:
            // A spark of alternating long and short rays with a solid core.
            let path = NSBezierPath()
            let rays = 10
            for index in 0..<rays {
                let angle = CGFloat(index) / CGFloat(rays) * 2 * .pi + .pi / 2
                let length = side / 2 * (index.isMultiple(of: 2) ? 0.98 : 0.74)
                path.move(to: NSPoint(x: center.x + cos(angle) * side * 0.08, y: center.y + sin(angle) * side * 0.08))
                path.line(to: NSPoint(x: center.x + cos(angle) * length, y: center.y + sin(angle) * length))
            }
            path.lineWidth = max(1, side * 0.13)
            path.lineCapStyle = .round
            claudeOrange.withAlphaComponent(alpha).setStroke()
            path.stroke()
        case .codex:
            // Six interlocking petals, after the OpenAI blossom, drawn as vectors so it stays crisp.
            let path = NSBezierPath()
            let petal = side * 0.36
            for index in 0..<6 {
                let angle = CGFloat(index) * .pi / 3
                let transform = AffineTransform(rotationByRadians: angle)
                var shape = NSBezierPath(roundedRect: NSRect(x: -petal * 0.28, y: side * 0.02, width: petal * 0.56, height: petal),
                                         xRadius: petal * 0.28, yRadius: petal * 0.28)
                shape.transform(using: transform)
                shape.transform(using: AffineTransform(translationByX: center.x, byY: center.y))
                path.append(shape)
                shape = NSBezierPath()
            }
            path.lineWidth = max(0.9, side * 0.09)
            NSColor.labelColor.withAlphaComponent(alpha).setStroke()
            path.stroke()
        case .antigravity:
            // An upward arch: two legs rising to a rounded apex, in Google blue.
            let path = NSBezierPath()
            path.move(to: NSPoint(x: box.minX + side * 0.1, y: box.minY + side * 0.1))
            path.curve(to: NSPoint(x: center.x, y: box.maxY - side * 0.08),
                       controlPoint1: NSPoint(x: box.minX + side * 0.28, y: box.minY + side * 0.55),
                       controlPoint2: NSPoint(x: center.x - side * 0.14, y: box.maxY - side * 0.08))
            path.curve(to: NSPoint(x: box.maxX - side * 0.1, y: box.minY + side * 0.1),
                       controlPoint1: NSPoint(x: center.x + side * 0.14, y: box.maxY - side * 0.08),
                       controlPoint2: NSPoint(x: box.maxX - side * 0.28, y: box.minY + side * 0.55))
            path.lineWidth = max(1, side * 0.16)
            path.lineCapStyle = .round
            NSColor(srgbRed: 0.259, green: 0.522, blue: 0.957, alpha: alpha).setStroke()
            path.stroke()
        case .cursor:
            // An isometric cube: a hexagon with edges from the centre to alternate corners.
            let radius = side / 2 * 0.94
            let corners = (0..<6).map { index -> NSPoint in
                let angle = CGFloat(index) * .pi / 3 + .pi / 2
                return NSPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
            }
            let path = NSBezierPath()
            path.move(to: corners[0])
            corners.dropFirst().forEach { path.line(to: $0) }
            path.close()
            for corner in [corners[0], corners[2], corners[4]] {
                path.move(to: center)
                path.line(to: corner)
            }
            path.lineWidth = max(1, side * 0.11)
            path.lineJoinStyle = .round
            NSColor.labelColor.withAlphaComponent(alpha).setStroke()
            path.stroke()
        }
    }

    /// An appearance-aware image for SwiftUI; it redraws when the appearance changes.
    static func image(_ provider: Provider, size: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { bounds in
            draw(provider, in: bounds.insetBy(dx: size * 0.04, dy: size * 0.04))
            return true
        }
        image.accessibilityDescription = provider.name
        return image
    }
}
