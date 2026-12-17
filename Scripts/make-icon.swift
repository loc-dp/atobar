// Draws the AtoBar app icon and writes Bundle/AppIcon.icns.
//
//   swift Scripts/make-icon.swift
//
// Ato Lab family style (see ~/atodeck/assets/brand): a dark #171918 tile with a light
// #FAFBF9 mark and a brass #9A6B2F electron. Where AtoDeck threads its orbit through a
// chevron A, AtoBar threads it through three rising stat bars. Every crossing leaves a
// small gap, as in the AtoDeck Orbit mark.
import AppKit
import Foundation

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let iconset = root.appendingPathComponent("dist/AppIcon.iconset", isDirectory: true)
let output = root.appendingPathComponent("Bundle/AppIcon.icns")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

func drawIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.scaleBy(x: s / 1024, y: s / 1024)

    let tile = color(0x171918)
    let ink = color(0xFAFBF9)
    let brass = color(0x9A6B2F)

    // macOS icon grid: 824pt body centered in 1024 with a soft drop shadow.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: color(0x000000, 0.35))
    ctx.addPath(squircle)
    ctx.setFillColor(tile)
    ctx.fillPath()
    ctx.restoreGState()

    // Barely-there top light so the tile is not flat black in the Dock.
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()
    let sheen = CGGradient(colorsSpace: space, colors: [color(0x2A2D2B), color(0x171918)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 520), options: [.drawsAfterEndLocation])
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: body.insetBy(dx: 3, dy: 3), cornerWidth: 182, cornerHeight: 182, transform: nil))
    ctx.setStrokeColor(color(0xFFFFFF, 0.10))
    ctx.setLineWidth(6)
    ctx.strokePath()
    ctx.restoreGState()

    // The mark is laid out in a 100-unit box with y pointing down, like the AtoDeck SVG.
    let small = size <= 64
    let unit: CGFloat = 5.9
    ctx.saveGState()
    ctx.translateBy(x: 512, y: 512)
    ctx.scaleBy(x: unit, y: -unit)
    ctx.translateBy(x: -50, y: -55)

    let gap: CGFloat = small ? 3.2 : 2.4
    let orbitWidth: CGFloat = small ? 9 : 7
    let orbitCenter = CGPoint(x: 50, y: 56)
    let rx: CGFloat = 46, ry: CGFloat = 14
    let tilt = -14 * CGFloat.pi / 180

    func orbitPath(from t0: CGFloat, to t1: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let steps = 120
        for i in 0...steps {
            let t = t0 + (t1 - t0) * CGFloat(i) / CGFloat(steps)
            let x = rx * cos(t), y = ry * sin(t)
            let p = CGPoint(x: orbitCenter.x + x * cos(tilt) - y * sin(tilt),
                            y: orbitCenter.y + x * sin(tilt) + y * cos(tilt))
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        if abs(t1 - t0 - 2 * CGFloat.pi) < 0.001 { path.closeSubpath() }
        return path
    }
    // The mark is drawn in its own layer so gaps can be erased to the tile underneath.
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    func stroke(_ path: CGPath, width: CGFloat, erase: Bool = false) {
        ctx.setBlendMode(erase ? .clear : .normal)
        ctx.addPath(path)
        ctx.setStrokeColor(ink)
        ctx.setLineWidth(width)
        ctx.setLineCap(.butt)
        ctx.strokePath()
        ctx.setBlendMode(.normal)
    }

    // In y-down space, sin(t) > 0 is the lower half: the part of the orbit in front.
    let front = orbitPath(from: 0, to: CGFloat.pi)

    // 1. The orbit, behind the bars; its front half is drawn again in step 3.
    // Drawn as the whole ring so the two halves meet without a seam.
    stroke(orbitPath(from: 0, to: 2 * CGFloat.pi), width: orbitWidth)

    // 2. Three rising bars, each cut free of the back orbit by a tile-colored margin.
    let barWidth: CGFloat = 15
    let barGap: CGFloat = 7.5
    let baseline: CGFloat = 88
    let tops: [CGFloat] = [60, 41, 20]
    let firstX = 50 - (barWidth * 3 + barGap * 2) / 2
    for (i, top) in tops.enumerated() {
        let rect = CGRect(x: firstX + CGFloat(i) * (barWidth + barGap), y: top, width: barWidth, height: baseline - top)
        let outer = rect.insetBy(dx: -gap, dy: -gap)
        ctx.setBlendMode(.clear)
        ctx.addPath(CGPath(roundedRect: outer, cornerWidth: 4 + gap, cornerHeight: 4 + gap, transform: nil))
        ctx.fillPath()
        ctx.setBlendMode(.normal)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil))
        ctx.setFillColor(ink)
        ctx.fillPath()
    }

    // 3. Front half of the orbit over the bars, with the same margin.
    // The margin stops short of the ends so no seam shows where front meets back.
    stroke(orbitPath(from: 0.35, to: CGFloat.pi - 0.35), width: orbitWidth + gap * 2, erase: true)
    stroke(front, width: orbitWidth)

    // 4. Brass electron floating above the left end of the orbit.
    let r: CGFloat = small ? 7 : 5.4
    let electron = CGPoint(x: 13, y: 42)
    ctx.setFillColor(brass)
    ctx.fillEllipse(in: CGRect(x: electron.x - r, y: electron.y - r, width: r * 2, height: r * 2))
    ctx.endTransparencyLayer()
    ctx.restoreGState()

    let image = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: image)
    return rep.representation(using: .png, properties: [:])!
}

let sizes: [(name: String, px: Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024)
]
for entry in sizes {
    try drawIcon(size: entry.px).write(to: iconset.appendingPathComponent("\(entry.name).png"))
}

let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try task.run()
task.waitUntilExit()
guard task.terminationStatus == 0 else {
    FileHandle.standardError.write("iconutil failed\n".data(using: .utf8)!)
    exit(1)
}
print("wrote \(output.path)")
