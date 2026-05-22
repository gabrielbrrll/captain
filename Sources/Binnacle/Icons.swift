import AppKit

/// Renders the menu-bar status icon (flat ship's wheel + optional badge) and the
/// health-tinted gauge row icons, mirroring the Python build.
enum Icons {
    // health tints (sRGB)
    static let health: [String: NSColor] = [
        "good": NSColor(srgbRed: 0.42, green: 0.62, blue: 0.43, alpha: 1),
        "warn": NSColor(srgbRed: 0.88, green: 0.63, blue: 0.28, alpha: 1),
        "crit": NSColor(srgbRed: 0.82, green: 0.30, blue: 0.25, alpha: 1),
    ]

    /// Flat ship's-wheel template image with a lower-right badge for watch/pressure.
    static func status(_ st: Status) -> NSImage {
        let px: CGFloat = 18
        let img = NSImage(size: NSSize(width: px, height: px))
        img.lockFocus()
        NSColor.black.set()
        if let helm = NSImage(systemSymbolName: "helm", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: px * 0.78, weight: .regular)) {
            let s = px * 0.88
            let isz = helm.size
            let ar = isz.height > 0 ? isz.width / isz.height : 1
            let w = ar >= 1 ? s : s * ar
            let h = ar >= 1 ? s / ar : s
            let cx = px * 0.46, cy = px * 0.54
            helm.draw(in: NSRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h))
        } else {
            // fallback if the SF Symbol is unavailable on this macOS
            let r = px * 0.34
            let p = NSBezierPath(ovalIn: NSRect(x: px * 0.46 - r, y: px * 0.54 - r,
                                                width: 2 * r, height: 2 * r))
            p.lineWidth = 1.5
            p.stroke()
        }
        switch st {
        case .pressure:
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: px * 0.5), .foregroundColor: NSColor.black]
            let b = "!" as NSString
            let bs = b.size(withAttributes: attrs)
            b.draw(at: NSPoint(x: px - bs.width, y: -px * 0.08), withAttributes: attrs)
        case .watch:
            let r = px * 0.14
            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(x: px - 2 * r, y: 0, width: 2 * r, height: 2 * r)).fill()
        case .steady:
            break
        }
        img.unlockFocus()
        img.isTemplate = true
        return img
    }

    private static var symbolCache: [String: NSImage] = [:]

    /// SF Symbol for a gauge row, tinted by health (not a template, so color shows).
    static func gauge(_ symbol: String, health key: String) -> NSImage? {
        let cacheKey = "\(symbol).\(key)"
        if let c = symbolCache[cacheKey] { return c }
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        else { return nil }
        let color = health[key] ?? .labelColor
        let cfg = NSImage.SymbolConfiguration(paletteColors: [color])
            .applying(.init(pointSize: 13, weight: .regular))
        let img = base.withSymbolConfiguration(cfg)
        img?.size = NSSize(width: 16, height: 16)
        symbolCache[cacheKey] = img
        return img
    }

    /// Plain template SF Symbol (for headers / actions).
    static func template(_ symbol: String) -> NSImage? {
        if let c = symbolCache[symbol] { return c }
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        img?.size = NSSize(width: 15, height: 15)
        img?.isTemplate = true
        symbolCache[symbol] = img
        return img
    }
}
