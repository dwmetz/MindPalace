import AppKit

extension NSImage {
    // Sherlock Holmes pipe silhouette for the menu bar.
    // Profile view: bowl on the left (opening cut from the top via even-odd rule),
    // tapered stem extending to the right toward the mouthpiece.
    // isTemplate = true lets macOS auto-invert for dark/light menu bars.
    static func pipe(size: CGFloat = 18) -> NSImage {
        // Wider than tall so the stem has room to breathe.
        let imgW = size * 22 / 18
        let img = NSImage(size: NSSize(width: imgW, height: size))
        img.lockFocus()
        defer { img.unlockFocus() }

        let s = size / 18
        NSColor.black.setFill()

        // ── Bowl ─────────────────────────────────────────────────────────────
        NSBezierPath(roundedRect: NSRect(x: 0.5*s, y: 3.5*s, width: 7*s, height: 11*s),
                     xRadius: 3.5*s, yRadius: 3.5*s).fill()

        // ── Stem ─────────────────────────────────────────────────────────────
        // Tapered tube extending into the extra canvas width.
        let stem = NSBezierPath()
        stem.move(to: p(5.5, 7.5, s))
        stem.line(to: p(21.5, 7, s))
        stem.line(to: p(21.5, 5, s))
        stem.line(to: p(5.5, 3.5, s))
        stem.close()
        stem.fill()

        img.isTemplate = true
        return img
    }

    @MainActor static let menuBarPipe: NSImage = pipe()
}

private func p(_ x: CGFloat, _ y: CGFloat, _ s: CGFloat) -> NSPoint {
    NSPoint(x: x * s, y: y * s)
}
