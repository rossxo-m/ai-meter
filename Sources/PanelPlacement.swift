import Foundation
import CoreGraphics

enum PanelPlacement {
    /// AppKit screen coordinates are measured in points, with Y increasing upward.
    /// Recompute the whole frame after a size change so the top stays at the anchor.
    static func frame(anchor: NSRect, size: NSSize, screen: NSRect) -> NSRect {
        let values = [anchor.minX, anchor.minY, anchor.width, anchor.height,
                      size.width, size.height, screen.minX, screen.minY,
                      screen.width, screen.height, screen.maxX, screen.maxY]
        guard values.allSatisfy({ $0.isFinite }), screen.width > 0, screen.height > 0,
              anchor.width >= 0, anchor.height >= 0 else { return .zero }

        // Preserve usable space if a synthetic or transitional screen is narrower
        // than the two cosmetic margins. Real displays keep an 8-point inset.
        let inset: CGFloat = screen.width > 16 ? 8 : 0
        let width = min(max(0, size.width), screen.width - 2 * inset)
        let below = max(0, anchor.minY - screen.minY)
        let above = max(0, screen.maxY - anchor.maxY)
        let useAbove = size.height > below && above > below
        let top = useAbove ? screen.maxY : min(max(anchor.minY, screen.minY), screen.maxY)
        let height = min(max(0, size.height), useAbove ? above : below)
        let x = min(max(anchor.midX - width / 2, screen.minX + inset),
                    screen.maxX - inset - width)
        return NSRect(x: x, y: useAbove ? min(max(anchor.maxY, screen.minY), screen.maxY - height) : top - height, width: width, height: height)
    }
}

/// Modes never change the user's permanent Show pill preference.
enum DockVisibilityMode: String, CaseIterable, Identifiable {
    case always, visibleAIWindows, attachToAIWindow
    var id: String { rawValue }
    var title: String {
        switch self {
        case .always: return "Always visible"
        case .visibleAIWindows: return "When an AI app window is visible"
        case .attachToAIWindow: return "Attach to a visible AI app window"
        }
    }
}

enum DockPlacement {
    struct Screen: Equatable {
        let id: String
        let visible: CGRect
    }
    /// Stable display ID wins. A disconnected display falls back without overwriting its saved position.
    static func screen(_ screens: [Screen], savedID: String?, point: CGPoint? = nil, targetFrame: CGRect? = nil) -> Screen? {
        if let targetFrame {
            let overlapping = screens.map { screen -> (Screen, CGFloat) in
                let overlap = screen.visible.intersection(targetFrame)
                return (screen, overlap.isNull ? 0 : overlap.width * overlap.height)
            }.filter { $0.1 > 0 }
            if let largest = overlapping.max(by: { $0.1 < $1.1 }) { return largest.0 }
        }
        if let point, let underPointer = screens.first(where: { $0.visible.contains(point) }) { return underPointer }
        return screens.first { $0.id == savedID } ?? screens.first
    }
    static func frame(size: CGSize, visible: CGRect, relative: CGPoint, locked: Bool) -> CGRect {
        guard [size.width, size.height, visible.minX, visible.minY, visible.width, visible.height].allSatisfy({ $0.isFinite }),
              visible.width > 0, visible.height > 0 else { return .zero }
        let inset: CGFloat = min(8, max(0, min(visible.width, visible.height) / 4))
        let bounds = visible.insetBy(dx: inset, dy: inset)
        let width = min(max(1, ceil(size.width)), max(1, bounds.width))
        let height = min(max(1, ceil(size.height)), max(1, bounds.height))
        let rx = relative.x.isFinite ? min(1, max(0, relative.x)) : 0.5
        let ry = relative.y.isFinite ? min(1, max(0, relative.y)) : 1
        return CGRect(x: bounds.minX + rx * max(0, bounds.width - width),
                      y: locked ? bounds.maxY - height : bounds.minY + ry * max(0, bounds.height - height),
                      width: width, height: height)
    }
    static func relative(frame: CGRect, visible: CGRect) -> CGPoint {
        let inset: CGFloat = min(8, max(0, min(visible.width, visible.height) / 4))
        let bounds = visible.insetBy(dx: inset, dy: inset)
        return CGPoint(x: min(1, max(0, (frame.minX - bounds.minX) / max(1, bounds.width - frame.width))),
                       y: min(1, max(0, (frame.minY - bounds.minY) / max(1, bounds.height - frame.height))))
    }
}

/// Exact app identity and on-screen standard-window metadata only. No titles or pixels are read.
enum AIControlWindows {
    static let bundleIDs: Set<String> = ["com.openai.codex", "com.openai.chat", "com.anthropic.claudefordesktop",
                                         "com.todesktop.230313mzl4w4u92", "com.google.antigravity"]
    struct Candidate: Equatable {
        let id: Int
        let pid: Int32
        let bundleID: String
        let frame: CGRect
        let layer: Int
        let alpha: Double
        let onScreen: Bool
    }
    /// Retain the same target until it disappears; prefer the active AI app when switching apps.
    static func select(_ candidates: [Candidate], frontmostPID: Int32?, previousID: Int?, screens: [CGRect] = []) -> Candidate? {
        // Quartz supplies front-to-back order. Completely covered windows should not keep the pill alive.
        var covers: [CGRect] = []
        var eligible: [Candidate] = []
        for candidate in candidates.prefix(512) where candidate.onScreen && candidate.layer == 0 {
            let valid = [candidate.frame.minX, candidate.frame.minY, candidate.frame.width, candidate.frame.height]
                .allSatisfy { $0.isFinite }
            guard valid, candidate.frame.width > 0, candidate.frame.height > 0 else { continue }
            let areas = screens.isEmpty ? [candidate.frame] : screens.map { candidate.frame.intersection($0) }
                .filter { !$0.isNull && !$0.isEmpty }
            if bundleIDs.contains(candidate.bundleID), candidate.alpha > 0,
               candidate.frame.width >= 160, candidate.frame.height >= 100,
               areas.contains(where: { hasUncoveredArea($0, coveredBy: covers) }) { eligible.append(candidate) }
            // Alpha describes the whole window, not per-pixel transparency. Treat only near-opaque
            // normal windows as covers; missing opacity remains unknown rather than proof of cover.
            if candidate.alpha >= 0.99 { covers.append(candidate.frame) }
        }
        if let active = eligible.first(where: { $0.pid == frontmostPID }) { return active }
        return eligible.first { $0.id == previousID } ?? eligible.first
    }

    /// Subtract a union of higher windows as disjoint rectangles; no content or screen capture.
    /// If unusual geometry exceeds the work budget, retain visibility rather than claiming full cover.
    static func hasUncoveredArea(_ frame: CGRect, coveredBy covers: [CGRect]) -> Bool {
        var fragments = [frame]
        for cover in covers {
            var remaining: [CGRect] = []
            for fragment in fragments {
                let overlap = fragment.intersection(cover)
                if overlap.isNull || overlap.isEmpty { remaining.append(fragment); continue }
                let pieces = [
                    CGRect(x: fragment.minX, y: fragment.minY, width: fragment.width, height: overlap.minY - fragment.minY),
                    CGRect(x: fragment.minX, y: overlap.maxY, width: fragment.width, height: fragment.maxY - overlap.maxY),
                    CGRect(x: fragment.minX, y: overlap.minY, width: overlap.minX - fragment.minX, height: overlap.height),
                    CGRect(x: overlap.maxX, y: overlap.minY, width: fragment.maxX - overlap.maxX, height: overlap.height)
                ]
                remaining += pieces.filter { $0.width > 0 && $0.height > 0 }
                if remaining.count > 128 { return true }
            }
            fragments = remaining
            if fragments.isEmpty { return false }
        }
        return !fragments.isEmpty
    }
}

/// Only fill missing defaults. Existing explicit visibility choices survive upgrades.
enum DockDisplayPreferences {
    static func resolve(dock: Bool?, menu: Bool?) -> (dock: Bool, menu: Bool) {
        let pill = dock ?? (menu == false)
        return (pill, (menu ?? true) || !pill)
    }
}
