import AppKit
import Foundation

/// Generates a flat, desaturated slate-blue Liquid Glass macOS icon for TSarm.
@main struct IconGenerator {
    static func main() throws {
        let size = 1024
        let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)

        let squircleRect = NSRect(x: 40, y: 40, width: 944, height: 944)
        let squircle = NSBezierPath(roundedRect: squircleRect, xRadius: 214, yRadius: 214)

        // Subtle flat desaturated TS slate-blue backdrop (low saturation, calm Liquid Glass feel).
        let baseGrad = NSGradient(colors: [
            NSColor(srgbRed: 0.36, green: 0.49, blue: 0.64, alpha: 1.0), // calm slate sky-blue top
            NSColor(srgbRed: 0.25, green: 0.36, blue: 0.50, alpha: 1.0), // muted TS slate-blue bottom
        ])!
        baseGrad.draw(in: squircle, angle: -90)

        // Clip all glass layers to the squircle.
        NSGraphicsContext.saveGraphicsState()
        squircle.addClip()

        // Soft diffused Liquid Glass ambient glow near top-center (very flat, no heavy 3D gloss).
        let topGlow = NSGradient(colors: [
            NSColor(white: 1.0, alpha: 0.19),
            NSColor(white: 1.0, alpha: 0.04),
            NSColor(white: 1.0, alpha: 0.0),
        ])!
        topGlow.draw(
            in: NSBezierPath(ovalIn: NSRect(x: -40, y: 490, width: 1104, height: 620)),
            relativeCenterPosition: NSPoint(x: 0.0, y: 0.15)
        )

        // Frosted inner glass tile (subtle concentric card giving Liquid Glass depth while staying flat).
        let innerRect = NSRect(x: 132, y: 132, width: 760, height: 760)
        let innerTile = NSBezierPath(roundedRect: innerRect, xRadius: 170, yRadius: 170)
        NSColor(white: 1.0, alpha: 0.09).setFill()
        innerTile.fill()
        NSColor(white: 1.0, alpha: 0.22).setStroke()
        innerTile.lineWidth = 3.5
        innerTile.stroke()

        // Subtle bottom-left cool bounce light.
        let bounce = NSGradient(colors: [
            NSColor(srgbRed: 0.56, green: 0.72, blue: 0.86, alpha: 0.14),
            NSColor(srgbRed: 0.56, green: 0.72, blue: 0.86, alpha: 0.0),
        ])!
        bounce.draw(
            in: NSBezierPath(ovalIn: NSRect(x: 120, y: -120, width: 820, height: 480)),
            relativeCenterPosition: .zero
        )

        // Crisp flat white-frosted TS glyph with very gentle drop separation.
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -8)
        shadow.shadowBlurRadius = 18
        shadow.shadowColor = NSColor(srgbRed: 0.10, green: 0.17, blue: 0.26, alpha: 0.24)
        shadow.set()
        QuietSpeakIcon.draw(
            in: NSRect(x: 232, y: 236, width: 560, height: 560),
            color: NSColor(white: 0.99, alpha: 0.96)
        )
        NSGraphicsContext.restoreGraphicsState()

        // Outer glass specular rim (1-pass Liquid Glass edge highlight).
        let rim = NSBezierPath(roundedRect: squircleRect.insetBy(dx: 3, dy: 3), xRadius: 211, yRadius: 211)
        let rimGrad = NSGradient(colors: [
            NSColor(white: 1.0, alpha: 0.48),
            NSColor(white: 1.0, alpha: 0.12),
            NSColor(white: 1.0, alpha: 0.22),
        ])!
        NSGraphicsContext.saveGraphicsState()
        let strokedPath = rim.cgPath.copy(
            strokingWithWidth: 6,
            lineCap: .butt,
            lineJoin: .miter,
            miterLimit: 10
        )
        context.addPath(strokedPath)
        context.clip()
        rimGrad.draw(in: squircleRect, angle: -90)
        NSGraphicsContext.restoreGraphicsState()

        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.restoreGraphicsState()

        let bitmap = NSBitmapImageRep(cgImage: context.makeImage()!)
        try bitmap.representation(using: .png, properties: [:])!.write(
            to: URL(fileURLWithPath: CommandLine.arguments[1]))
    }
}
