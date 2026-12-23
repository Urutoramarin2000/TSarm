import AppKit

/// Flat modern TeamSpeak-inspired headset/orb mark for TSarm (Liquid Glass icon & menu bar template).
enum QuietSpeakIcon {
    static func draw(in bounds: NSRect, color: NSColor) {
        let w = bounds.width
        let h = bounds.height
        let ox = bounds.minX
        let oy = bounds.minY

        func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: ox + x * w, y: oy + y * h)
        }

        color.setFill()
        color.setStroke()

        // Outer subtle concentric speech/voice wave ring (classic TS orb echo, flat geometry).
        let outerRing = NSBezierPath()
        outerRing.appendArc(
            withCenter: pt(0.50, 0.50),
            radius: w * 0.34,
            startAngle: 38,
            endAngle: 322,
            clockwise: false
        )
        outerRing.lineWidth = w * 0.085
        outerRing.lineCapStyle = .round
        outerRing.stroke()

        // Left earcup pill (minimal flat TS headset silhouette).
        let earLeft = NSBezierPath(
            roundedRect: NSRect(x: ox + w * 0.10, y: oy + h * 0.34, width: w * 0.13, height: h * 0.30),
            xRadius: w * 0.065,
            yRadius: w * 0.065
        )
        earLeft.fill()

        // Right earcup pill.
        let earRight = NSBezierPath(
            roundedRect: NSRect(x: ox + w * 0.77, y: oy + h * 0.34, width: w * 0.13, height: h * 0.30),
            xRadius: w * 0.065,
            yRadius: w * 0.065
        )
        earRight.fill()

        // Inner voice core orb (clean flat circle inspired by TS's blue speaking orb).
        let core = NSBezierPath(
            ovalIn: NSRect(x: ox + w * 0.36, y: oy + h * 0.36, width: w * 0.28, height: h * 0.28)
        )
        core.fill()

        // Minimal boom mic arc sweeping from the left earcup toward the chin.
        let mic = NSBezierPath()
        mic.move(to: pt(0.18, 0.34))
        mic.curve(to: pt(0.46, 0.16), controlPoint1: pt(0.20, 0.20), controlPoint2: pt(0.32, 0.16))
        mic.lineWidth = w * 0.062
        mic.lineCapStyle = .round
        mic.stroke()

        // Mic tip capsule.
        let tip = NSBezierPath(
            roundedRect: NSRect(x: ox + w * 0.43, y: oy + h * 0.125, width: w * 0.12, height: h * 0.072),
            xRadius: w * 0.036,
            yRadius: w * 0.036
        )
        tip.fill()
    }

    static let template = image(size: 18)
    static let homepage = image(size: 56)

    private static func image(size: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            draw(in: rect.insetBy(dx: size / 20, dy: size / 20), color: .black)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "TSarm"
        return image
    }
}
