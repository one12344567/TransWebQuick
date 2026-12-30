import AppKit
import CoreGraphics

enum SpotIcon {
    static func menuImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let col = NSColor.black.cgColor
            let pA = CGPath(roundedRect: CGRect(x: 2.2, y: 2.2, width: 11.3, height: 11.3), cornerWidth: 2.3, cornerHeight: 2.3, transform: nil)
            let pB = CGPath(roundedRect: CGRect(x: 6.5, y: 6.5, width: 11.3, height: 11.3), cornerWidth: 2.3, cornerHeight: 2.3, transform: nil)
            ctx.saveGState()
            ctx.setStrokeColor(col)
            ctx.setLineWidth(1.5)
            ctx.addPath(pA)
            ctx.strokePath()
            ctx.addPath(pB)
            ctx.strokePath()
            ctx.addPath(pA)
            ctx.clip()
            ctx.addPath(pB)
            ctx.clip()
            let m = CGMutablePath()
            m.addRect(CGRect(x: 6.5, y: 6.5, width: 7.0, height: 7.0))
            m.addPath(CGPath(roundedRect: CGRect(x: 7.8, y: 8.2, width: 4.4, height: 1.35), cornerWidth: 0.4, cornerHeight: 0.4, transform: nil))
            m.addPath(CGPath(roundedRect: CGRect(x: 7.8, y: 10.6, width: 3.3, height: 1.35), cornerWidth: 0.4, cornerHeight: 0.4, transform: nil))
            ctx.addPath(m)
            ctx.setFillColor(col)
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "SpotTrans"
        return image
    }
}
