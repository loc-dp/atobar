import CoreGraphics

/// Where the HUD panel sits on screen. Pure maths in AppKit screen coordinates (origin bottom-left,
/// a frame's `maxY` is its top), so it can be tested without a display.
public enum HUDPlacement {
    /// Gap kept from the screen edges by the default position only.
    public static let inset: CGFloat = 20

    /// Default: top-right of `main` (a visible frame), inset 20. A saved origin is kept when the frame
    /// lies fully inside some screen; when it overlaps screens, it is clamped into the screen it
    /// overlaps most; when it overlaps none (a display was unplugged), the default applies.
    public static func frame(savedOrigin: CGPoint?, size: CGSize, screens: [CGRect], main: CGRect) -> CGRect {
        let fallback = CGRect(
            x: main.maxX - size.width - inset,
            y: main.maxY - size.height - inset,
            width: size.width,
            height: size.height
        )
        guard let savedOrigin else { return fallback }
        let saved = CGRect(origin: savedOrigin, size: size)
        if screens.contains(where: { $0.contains(saved) }) { return saved }

        var best: (screen: CGRect, area: CGFloat)?
        for screen in screens {
            let overlap = screen.intersection(saved)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let area = overlap.width * overlap.height
            if best == nil || area > best!.area { best = (screen, area) }
        }
        guard let target = best?.screen else { return fallback }

        // A frame larger than the screen is pinned to the left and top edges.
        let x = max(target.minX, min(saved.minX, target.maxX - size.width))
        let y = min(target.maxY - size.height, max(saved.minY, target.minY))
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }
}
