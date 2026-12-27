import AppKit
import CoreGraphics
import Foundation

public enum MenuBarDoorIconState: Sendable, Equatable, CaseIterable {
    /// Hold the Door (active): solid ajar door leaf with 1pt frame seam and hollow doorknob.
    case active
    /// Disabled (all tools off): solid closed door leaf with 1pt frame seam and hollow doorknob.
    case disabled
    /// Safety alert: solid ajar door leaf with cutout exclamation badge at bottom-right.
    case alert
    /// Daemon disconnected: closed door at reduced opacity.
    case disconnected
}

public enum MenuBarDoorIcon {
    /// Logical icon size in points (20×20 pt matches WeChat / Dropbox visual height in macOS menu bar).
    public static let canvasSize = NSSize(width: 20, height: 20)

    /// Returns a crisp vector template `NSImage` for the given state.
    public static func image(for state: MenuBarDoorIconState) -> NSImage {
        let image = NSImage(size: canvasSize, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else {
                return false
            }
            draw(state: state, in: ctx)
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func draw(state: MenuBarDoorIconState, in ctx: CGContext) {
        let opacity: CGFloat = (state == .disconnected) ? 0.42 : 1.0
        ctx.saveGState()
        defer { ctx.restoreGState() }

        ctx.setAlpha(opacity)
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        defer { ctx.endTransparencyLayer() }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 1))

        // Outer rounded door frame: outer bounds x=2.3..17.7 (15.4pt), y=1.2..18.8 (17.6pt), r=2.5, stroke=1.40.
        // Inset by half stroke width so the stroke occupies the exact outer/inner bounds.
        let strokeWidth: CGFloat = 1.40
        let frameRect = CGRect(x: 2.3, y: 1.2, width: 15.4, height: 17.6)
            .insetBy(dx: strokeWidth / 2, dy: strokeWidth / 2)
        let framePath = NSBezierPath(roundedRect: frameRect, xRadius: 2.5 - strokeWidth / 2, yRadius: 2.5 - strokeWidth / 2)
        framePath.lineWidth = strokeWidth
        framePath.stroke()

        switch state {
        case .active:
            drawAjarDoorLeaf(in: ctx)
        case .disabled, .disconnected:
            drawClosedDoorLeaf(in: ctx)
        case .alert:
            drawAjarDoorLeaf(in: ctx)
            drawAlertBadge(in: ctx)
        }
    }

    private static func drawAjarDoorLeaf(in ctx: CGContext) {
        let leaf = NSBezierPath()
        // Rounded trapezoid matching Hodor AppIcon ajar door proportions with ~1pt seam around frame.
        leaf.move(to: NSPoint(x: 4.65, y: 4.35))
        leaf.curve(to: NSPoint(x: 5.55, y: 3.60), controlPoint1: NSPoint(x: 4.65, y: 3.45), controlPoint2: NSPoint(x: 4.65, y: 3.45))
        leaf.line(to: NSPoint(x: 11.80, y: 4.62))
        leaf.curve(to: NSPoint(x: 12.65, y: 5.62), controlPoint1: NSPoint(x: 12.65, y: 4.76), controlPoint2: NSPoint(x: 12.65, y: 4.76))
        leaf.line(to: NSPoint(x: 12.65, y: 14.38))
        leaf.curve(to: NSPoint(x: 11.80, y: 15.38), controlPoint1: NSPoint(x: 12.65, y: 15.24), controlPoint2: NSPoint(x: 12.65, y: 15.24))
        leaf.line(to: NSPoint(x: 5.55, y: 16.40))
        leaf.curve(to: NSPoint(x: 4.65, y: 15.65), controlPoint1: NSPoint(x: 4.65, y: 16.55), controlPoint2: NSPoint(x: 4.65, y: 16.55))
        leaf.close()
        leaf.fill()

        // Punched-out circular doorknob.
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.fillEllipse(in: CGRect(x: 10.65 - 1.15, y: 10.0 - 1.15, width: 2.30, height: 2.30))
        ctx.restoreGState()
    }

    private static func drawClosedDoorLeaf(in ctx: CGContext) {
        let leafRect = CGRect(x: 4.65, y: 3.55, width: 10.70, height: 12.90)
        let leaf = NSBezierPath(roundedRect: leafRect, xRadius: 1.05, yRadius: 1.05)
        leaf.fill()

        // Punched-out circular doorknob on right side.
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.fillEllipse(in: CGRect(x: 13.15 - 1.15, y: 10.0 - 1.15, width: 2.30, height: 2.30))
        ctx.restoreGState()
    }

    private static func drawAlertBadge(in ctx: CGContext) {
        let center = CGPoint(x: 16.0, y: 15.8)

        // Clear circular moat behind badge.
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.fillEllipse(in: CGRect(x: center.x - 4.0, y: center.y - 4.0, width: 8.0, height: 8.0))
        ctx.restoreGState()

        // Solid badge circle.
        ctx.fillEllipse(in: CGRect(x: center.x - 3.15, y: center.y - 3.15, width: 6.30, height: 6.30))

        // Punched-out exclamation mark.
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        let bar = NSBezierPath(roundedRect: CGRect(x: 15.44, y: 13.65, width: 1.12, height: 2.50), xRadius: 0.56, yRadius: 0.56)
        bar.fill()
        ctx.fillEllipse(in: CGRect(x: 16.0 - 0.60, y: 17.30 - 0.60, width: 1.20, height: 1.20))
        ctx.restoreGState()
    }
}
