import AppKit

/// One provider's ring in the menu bar strip, drawn from its `StripState`.
struct StatusRing: Equatable {
    let provider: Provider
    /// Percent left of the window drawn; nil draws a dashed track.
    let left: Double?
    /// A usable reading made here. Anything else draws its arc and number gray.
    var current = true
    /// A red stop mark at 12 o'clock: the window drawn is used up, or the login is at its limit.
    var stop = false
    var mark: StripState.Mark = .none
    var refreshing = false
    /// The read failed and nothing is known.
    var failed = false
    var resetCount: Int? = nil
    var unreadAnnouncement = false
    /// The 5-hour window's pace, drawn after the ring unless the strip shows rings only.
    var pace: SessionPace? = nil
}

extension StatusRing {
    init(_ state: StripState, resetCount: Int? = nil, unreadAnnouncement: Bool = false) {
        self.init(provider: state.provider, left: state.left, current: state.current, stop: state.stop, mark: state.mark,
                  refreshing: state.refreshing, failed: state.left == nil && state.error != nil,
                  resetCount: resetCount, unreadAnnouncement: unreadAnnouncement, pace: state.fiveHourPace)
    }
}

/// The menu bar strip: legible and monochrome (label color), except the red stop mark and a 5-hour
/// pace that is ahead of an even burn (orange). Arcs fill by what is left, so they agree with the
/// number; a used-up window is an empty track with the stop mark, never a closed ring. Older and relayed values are gray with a mark, unknown ones a dashed track.
struct StatusIndicator {
    static let glyphSize: CGFloat = 10
    static let glyphGap: CGFloat = 2
    static let ringSpacing: CGFloat = 7
    static let radius: CGFloat = 8.5
    static let stopColor = MeterHealth.critical

    /// The rings for the selected providers, as the status item shows them.
    @MainActor static func rings(_ meters: [ProviderMeter], codexUnread: Bool) -> [StatusRing] {
        meters.map { meter in
            StatusRing(StripState(meter), resetCount: meter.statusResetCount,
                       unreadAnnouncement: meter.provider == .codex && codexUnread)
        }
    }

    /// A plain ring for when no provider is selected.
    static func placeholder(appearance: NSAppearance) -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { _ in
            appearance.performAsCurrentDrawingAppearance {
                let track = NSBezierPath(ovalIn: NSRect(x: 10 - radius, y: 10 - radius, width: radius * 2, height: radius * 2))
                track.lineWidth = 1.4
                NSColor.labelColor.withAlphaComponent(0.22).setStroke()
                track.stroke()
                drawCenter("—", x: 10, alpha: 1)
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    /// Provider rings side by side, each preceded by its mark.
    static func strip(_ rings: [StatusRing], showPercentage: Bool, appearance: NSAppearance) -> NSImage {
        let widths = rings.map { glyphSize + glyphGap + ringWidth($0) + (showPercentage ? paceWidth($0) : 0) }
        let total = max(1, widths.reduce(0, +) + ringSpacing * CGFloat(max(0, rings.count - 1)))
        let image = NSImage(size: NSSize(width: total, height: 20), flipped: false) { _ in
            appearance.performAsCurrentDrawingAppearance {
                var x: CGFloat = 0
                for (ring, width) in zip(rings, widths) {
                    ProviderGlyph.draw(ring.provider, in: NSRect(x: x, y: 10 - glyphSize / 2, width: glyphSize, height: glyphSize),
                                       alpha: ring.current || (ring.left == nil && !ring.failed) ? 1 : 0.55)
                    let ringX = x + glyphSize + glyphGap
                    drawRing(ring, x: ringX, width: ringWidth(ring), showPercentage: showPercentage)
                    if showPercentage, let pace = ring.pace { drawPace(pace, x: ringX + ringWidth(ring) + paceGap) }
                    x += width + ringSpacing
                }
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    /// The glance number is percent left (100 - used), as on Windows and the iPhone. Nil when unknown.
    static func leftText(used: Double?) -> String? {
        guard let used, used.isFinite else { return nil }
        return String(Int((100 - min(100, max(0, used))).rounded()))
    }

    /// Wider when a corner carries a reset-credit dot, an announcement dot or a last-known/relayed mark.
    static func ringWidth(_ ring: StatusRing) -> CGFloat {
        ring.unreadAnnouncement || (ring.resetCount ?? 0) > 0 || ring.mark != .none ? 24 : 20
    }

    static let paceGap: CGFloat = 2
    private static let paceFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold)

    /// Room after the ring for the 5-hour pace ("+12"), nothing without one.
    static func paceWidth(_ ring: StatusRing) -> CGFloat {
        guard let pace = ring.pace else { return 0 }
        return paceGap + ceil((pace.glance as NSString).size(withAttributes: [.font: paceFont]).width)
    }

    /// Ahead of pace is orange so it reads at a glance; on or under pace stays in the label color.
    private static func drawPace(_ pace: SessionPace, x: CGFloat) {
        let color = pace.tone == .ahead ? NSColor.systemOrange : NSColor.labelColor.withAlphaComponent(0.85)
        let attributes: [NSAttributedString.Key: Any] = [.font: paceFont, .foregroundColor: color]
        let size = (pace.glance as NSString).size(withAttributes: attributes)
        (pace.glance as NSString).draw(at: NSPoint(x: x, y: (20 - size.height) / 2), withAttributes: attributes)
    }

    /// The arc's angles in degrees: from 12 o'clock clockwise by what is left. Nil once nothing is
    /// left (anything that rounds to 0% left), so a used-up window never draws a closed ring.
    static func arcAngles(left: Double?) -> (start: CGFloat, end: CGFloat)? {
        guard let left, left.isFinite, left >= 0.5 else { return nil }
        return (90, CGFloat(90 - min(100, left) * 3.6))
    }

    private static func drawRing(_ ring: StatusRing, x: CGFloat, width: CGFloat, showPercentage: Bool) {
        let left = ring.left.flatMap { $0.isFinite ? min(100, max(0, $0)) : nil }
        let centerX = x + width / 2
        let circle = NSRect(x: centerX - radius, y: 10 - radius, width: radius * 2, height: radius * 2)
        let track = NSBezierPath(ovalIn: circle)
        track.lineWidth = 1.4
        if left == nil {
            // Unknown is a dashed track, never an empty or a full one.
            track.setLineDash([1.6, 1.7], count: 2, phase: 0)
            NSColor.labelColor.withAlphaComponent(0.5).setStroke()
        } else {
            NSColor.labelColor.withAlphaComponent(ring.current ? 0.22 : 0.16).setStroke()
        }
        track.stroke()
        if let angles = arcAngles(left: left) {
            let arc = NSBezierPath()
            if angles.end <= -269.9 {
                arc.appendOval(in: circle)
            } else {
                arc.appendArc(withCenter: NSPoint(x: centerX, y: 10), radius: radius,
                              startAngle: angles.start, endAngle: angles.end, clockwise: true)
            }
            arc.lineWidth = 1.6
            arc.lineCapStyle = .round
            NSColor.labelColor.withAlphaComponent(ring.current ? 1 : 0.5).setStroke()
            arc.stroke()
        }
        if ring.stop {
            // A radial tick across the ring at 12 o'clock, where the arc starts.
            stopColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: centerX - 1.1, y: 10 + radius - 2.6, width: 2.2, height: 4.4),
                         xRadius: 1.1, yRadius: 1.1).fill()
        }
        let text: String?
        if let left {
            text = showPercentage ? String(Int(left.rounded())) : nil
        } else {
            text = ring.failed ? "!" : (ring.refreshing ? "…" : "—")
        }
        if let text { drawCenter(text, x: centerX, alpha: ring.current || left == nil ? 1 : 0.55) }
        func dot(_ color: NSColor, x: CGFloat, y: CGFloat) {
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: x, y: y, width: 3.5, height: 3.5)).fill()
        }
        if (ring.resetCount ?? 0) > 0 { dot(.systemGreen, x: x, y: 16.5) }
        if ring.unreadAnnouncement { dot(.systemOrange, x: x + width - 3.5, y: 0) }
        if ring.mark != .none { drawMark(ring.mark, at: NSPoint(x: x + 3.6, y: 3.9)) }
    }

    private static func drawCenter(_ text: String, x: CGFloat, alpha: CGFloat) {
        let fontSize: CGFloat = text.count >= 3 ? 7.2 : 9.0
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.labelColor.withAlphaComponent(alpha)
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: NSPoint(x: x - size.width / 2, y: (20 - size.height) / 2), withAttributes: attributes)
    }

    /// A small badge at the ring's lower left: a clock for a last-known value, a branch for a relayed
    /// one (the iPhone's symbols). The ring is cleared under it so the badge reads on its own.
    private static func drawMark(_ mark: StripState.Mark, at center: NSPoint) {
        let configuration = NSImage.SymbolConfiguration(pointSize: 6.5, weight: .bold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor.labelColor.withAlphaComponent(0.85)]))
        guard let name = symbolName(mark),
              let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        else { return }
        let context = NSGraphicsContext.current
        context?.saveGraphicsState()
        context?.compositingOperation = .clear
        NSBezierPath(ovalIn: NSRect(x: center.x - 4.2, y: center.y - 4.2, width: 8.4, height: 8.4)).fill()
        context?.restoreGraphicsState()
        let size = symbol.size
        symbol.draw(in: NSRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height))
    }

    static func symbolName(_ mark: StripState.Mark) -> String? {
        switch mark {
        case .none: return nil
        case .lastKnown: return "clock.arrow.circlepath"
        case .relayed: return "arrow.triangle.branch"
        }
    }
}

/// Health colors for current meters (the iPhone's palette): green, gold and red, each tuned for light
/// and dark. Older, relayed and unknown readings never use them.
enum MeterHealth {
    static let ok = dynamic(light: 0x248A3D, dark: 0x30D158)
    static let low = dynamic(light: 0x8F6A00, dark: 0xFFD60A)
    static let critical = dynamic(light: 0xD70015, dark: 0xFF453A)
    /// Small red text needs a darker light-mode shade to stay above 4.5:1.
    static let criticalText = dynamic(light: 0xAD0011, dark: 0xFF6961)

    static func color(_ level: StripState.Level?) -> NSColor {
        switch level {
        case .nearlyOut: return critical
        case .low: return low
        default: return ok
        }
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

/// AppKit can emit effectiveAppearance KVO while redrawing a status item without actually
/// changing its appearance. Recreating the image for those notifications loops on macOS 27.
struct StatusAppearanceGate {
    private(set) var lastName: NSAppearance.Name?

    mutating func changed(to name: NSAppearance.Name) -> Bool {
        guard lastName != name else { return false }
        lastName = name
        return true
    }
}
