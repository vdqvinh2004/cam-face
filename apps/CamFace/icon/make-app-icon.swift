// Draws the cam-face app icon: a whole orange (cam) with the Face ID mark on its peel. It shares the Cam Group look
// with CamLid: the same peel, leaf, cream tile in Light and night tile with stars in Dark (copied from CamLid's
// scripts/make-app-icon.swift). Writes AppIcon.icon, an Icon Composer icon; build.sh compiles it with actool.
// Usage: swift apps/CamFace/icon/make-app-icon.swift apps/CamFace/icon
import AppKit

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}
func cg(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor { color(hex, alpha).cgColor }
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

// MARK: - Tiles

let nightColors: [UInt32] = [0x2D3D80, 0x0B1029]   // Icon Composer gradients take exactly two colours
let creamColors: [UInt32] = [0xFFF8EC, 0xFDE9CC]

func stars(scale: CGFloat = 1) {
    for (x, y, r, a) in [(220.0, 820.0, 5.0, 0.55), (330, 870, 3.5, 0.4), (760, 860, 4.5, 0.5), (850, 760, 3, 0.35),
                         (600, 890, 3, 0.3), (170, 700, 3, 0.3), (880, 880, 3.5, 0.4)] {
        color(0xFFFFFF, CGFloat(a)).setFill()
        let r = r * scale
        NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: r * 2, height: r * 2)).fill()
    }
}

// MARK: - The orange

/// Peel: lit from the top left, with a few dimples and a highlight.
func peel(_ ctx: CGContext, cx: CGFloat, cy: CGFloat, r: CGFloat) {
    let g = CGGradient(colorsSpace: sRGB, colors: [cg(0xFFC864), cg(0xFF9A1F), cg(0xF07A0A), cg(0xC9520A)] as CFArray,
                       locations: [0, 0.35, 0.75, 1])!
    ctx.drawRadialGradient(g, startCenter: CGPoint(x: cx - r * 0.35, y: cy + r * 0.35), startRadius: 0,
                           endCenter: CGPoint(x: cx, y: cy), endRadius: r, options: [])
    var seed: UInt64 = 7   // fixed, so every run draws the same dimples
    func rnd() -> CGFloat { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return CGFloat(seed >> 33) / CGFloat(1 << 31) }
    for _ in 0..<160 {
        let a = rnd() * .pi * 2, d = sqrt(rnd()) * r * 0.95
        let x = cx + cos(a) * d, y = cy + sin(a) * d, s = 3 + rnd() * 3
        color(0x8A3A00, 0.10).setFill()
        NSBezierPath(ovalIn: NSRect(x: x - s / 2, y: y - s / 2, width: s, height: s)).fill()
    }
    let highlight = CGPoint(x: cx - r * 0.42, y: cy + r * 0.42)
    let hl = CGGradient(colorsSpace: sRGB, colors: [cg(0xFFFFFF, 0.55), cg(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(hl, startCenter: highlight, startRadius: 0, endCenter: highlight, endRadius: r * 0.38, options: [])
}

func leaf(_ ctx: CGContext, at p: CGPoint, length: CGFloat, angle: CGFloat) {
    ctx.saveGState()
    ctx.translateBy(x: p.x, y: p.y); ctx.rotate(by: angle)
    color(0x5B3A1A).setFill()
    NSBezierPath(roundedRect: NSRect(x: -length * 0.06, y: -length * 0.05, width: length * 0.12, height: length * 0.22),
                 xRadius: length * 0.05, yRadius: length * 0.05).fill()
    let blade = NSBezierPath()
    blade.move(to: NSPoint(x: 0, y: length * 0.12))
    blade.curve(to: NSPoint(x: length, y: length * 0.42), controlPoint1: NSPoint(x: length * 0.25, y: length * 0.62),
                controlPoint2: NSPoint(x: length * 0.7, y: length * 0.7))
    blade.curve(to: NSPoint(x: 0, y: length * 0.12), controlPoint1: NSPoint(x: length * 0.72, y: length * 0.12),
                controlPoint2: NSPoint(x: length * 0.3, y: -length * 0.06))
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 10, color: cg(0x000000, 0.25))
    color(0x2E8B3A).setFill(); blade.fill()
    ctx.restoreGState()
    ctx.saveGState(); blade.addClip()
    NSGradient(colors: [color(0x7BD35A), color(0x2E8B3A)])!.draw(in: blade, angle: -60)
    ctx.restoreGState()
    let rib = NSBezierPath(); rib.move(to: NSPoint(x: length * 0.04, y: length * 0.14))
    rib.curve(to: NSPoint(x: length * 0.92, y: length * 0.41), controlPoint1: NSPoint(x: length * 0.4, y: length * 0.38),
              controlPoint2: NSPoint(x: length * 0.7, y: length * 0.42))
    color(0xD8F5C0, 0.7).setStroke(); rib.lineWidth = length * 0.025; rib.stroke()
    ctx.restoreGState()
}

/// The Face ID mark, drawn on the peel in cream: four corner brackets, eyes, nose and a smile.
func faceMark(cx: CGFloat, cy: CGFloat, half: CGFloat) {
    let s = half / 250   // the mark is designed on a 500 pt square
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: cx + x * s, y: cy + y * s) }
    let path = NSBezierPath()
    for (sx, sy) in [(-1.0, 1.0), (1.0, 1.0), (1.0, -1.0), (-1.0, -1.0)] as [(CGFloat, CGFloat)] {
        path.move(to: p(250 * sx, 130 * sy))
        path.line(to: p(250 * sx, 190 * sy))
        path.curve(to: p(190 * sx, 250 * sy), controlPoint1: p(250 * sx, 223 * sy), controlPoint2: p(223 * sx, 250 * sy))
        path.line(to: p(130 * sx, 250 * sy))
    }
    for x in [-100.0, 100.0] as [CGFloat] { path.move(to: p(x, 80)); path.line(to: p(x, 40)) }   // eyes
    path.move(to: p(0, 80)); path.line(to: p(0, -40)); path.line(to: p(-30, -40))               // nose
    path.move(to: p(-90, -110)); path.curve(to: p(90, -110), controlPoint1: p(-40, -160), controlPoint2: p(40, -160))
    path.lineWidth = 44 * s
    path.lineCapStyle = .round; path.lineJoinStyle = .round
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 8, color: cg(0x8A3A00, 0.35))
    color(0xFFF6E6, 0.96).setStroke(); path.stroke()
    ctx.restoreGState()
}

/// The whole orange on a transparent canvas, drawn for an 824 pt tile centred in 1024 (the canvas is scaled to fill it).
func orange(_ ctx: CGContext) {
    let cx: CGFloat = 512, cy: CGFloat = 470, r: CGFloat = 275
    ctx.saveGState()
    color(0x000000, 0.22).setFill()
    ctx.setShadow(offset: .zero, blur: 30, color: cg(0x000000, 0.3))
    NSBezierPath(ovalIn: NSRect(x: cx - r * 0.8, y: cy - r - 30, width: r * 1.6, height: 56)).fill()
    ctx.restoreGState()
    ctx.saveGState()
    NSBezierPath(ovalIn: NSRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)).addClip()
    peel(ctx, cx: cx, cy: cy, r: r)
    ctx.restoreGState()
    faceMark(cx: cx, cy: cy - 10, half: 150)
    leaf(ctx, at: CGPoint(x: cx - 6, y: cy + r - 8), length: 150, angle: 0.25)
}

/// Icon Composer's canvas is the whole 1024 square: the artwork, drawn for an 824 pt tile, is scaled to fill it.
func fillComposerCanvas(_ ctx: CGContext) {
    let s: CGFloat = 1024 / 824
    ctx.translateBy(x: 512, y: 512); ctx.scaleBy(x: s, y: s); ctx.translateBy(x: -512, y: -512)
}

// MARK: - Output

func image(_ pixels: Int, _ draw: @escaping (CGContext) -> Void) -> NSImage {
    let size = CGFloat(pixels)
    return NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.scaleBy(x: size / 1024, y: size / 1024)
        draw(ctx); return true
    }
}

func png(_ image: NSImage, pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let root = URL(fileURLWithPath: CommandLine.arguments[1])

// The Icon Composer icon, for macOS 26 and later: the tile is the icon's fill, which changes with the appearance.
// Each specialization list starts with the default value: a lone "dark" entry beside a plain key is ignored (ictool, 2026-12-04).
let composer = root.appendingPathComponent("AppIcon.icon")
let assets = composer.appendingPathComponent("Assets")
try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
try png(image(1024) { fillComposerCanvas($0); orange($0) }, pixels: 1024).write(to: assets.appendingPathComponent("orange.png"))
try png(image(1024) { fillComposerCanvas($0); stars(scale: 0.8) }, pixels: 1024).write(to: assets.appendingPathComponent("stars.png"))
func composerColor(_ hex: UInt32) -> String {
    String(format: "extended-srgb:%.5f,%.5f,%.5f,1.00000", Double(hex >> 16 & 0xFF) / 255, Double(hex >> 8 & 0xFF) / 255,
           Double(hex & 0xFF) / 255)
}
func gradient(_ colors: [UInt32]) -> String {   // Icon Composer takes exactly two colours, top to bottom
    "{ \"linear-gradient\" : [ \"\(composerColor(colors.first!))\", \"\(composerColor(colors.last!))\" ] }"
}
let json = """
{
  "fill-specializations" : [
    { "value" : \(gradient(creamColors)) },
    { "appearance" : "dark", "value" : \(gradient(nightColors)) }
  ],
  "groups" : [
    {
      "layers" : [
        {
          "name" : "Orange",
          "image-name" : "orange.png",
          "glass" : false
        },
        {
          "name" : "Stars",
          "image-name" : "stars.png",
          "hidden-specializations" : [ { "value" : true }, { "appearance" : "dark", "value" : false } ],
          "glass" : false
        }
      ]
    }
  ],
  "supported-platforms" : {
    "squares" : [ "macOS" ]
  }
}

"""
try json.write(to: composer.appendingPathComponent("icon.json"), atomically: true, encoding: .utf8)

