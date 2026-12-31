import AppKit
// Copyright 2026 Alex Garcia. All rights reserved: not under the Apache License, see LICENSE-images.md. It draws the logo and the icon.
// draw_hero.swift <out.png> <light|dark> [icon] [pixels]: the round picture of the installer: the scales of a pitaya in soft light. With "icon" the same as a full square, for AppIcon.icon.
//   swift Tools/draw_hero.swift "pitayaOS Installer/Assets.xcassets/Hero.imageset/hero-light.png" light
// Drawn four times as large as it is shown, and made smaller at the end: thin lines and the edge stay smooth.
let a = CommandLine.arguments, dark = a[2] == "dark", isIcon = a.contains("icon"), pixels = a.last.flatMap(Int.init) ?? 600
let n = 2400.0, k = n / 1200, space = CGColorSpace(name: CGColorSpace.sRGB)!
func canvas(_ size: Int) -> CGContext { CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)! }
func rgb(_ h: Int, _ alpha: Double = 1) -> CGColor { CGColor(srgbRed: Double(h >> 16 & 255) / 255, green: Double(h >> 8 & 255) / 255, blue: Double(h & 255) / 255, alpha: alpha) }
func gradient(_ colors: [CGColor], _ places: [CGFloat]) -> CGGradient { CGGradient(colorsSpace: space, colors: colors as CFArray, locations: places)! }
func point(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * k, y: y * k) }
let c = canvas(Int(n)), all: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
let disc = isIcon ? CGPath(rect: CGRect(x: 0, y: 0, width: n, height: n), transform: nil) : CGPath(ellipseIn: CGRect(x: 4, y: 4, width: n - 8, height: n - 8), transform: nil)

/// Light along the inside of an edge: only the blur of a line is seen, the line itself lies outside of the picture.
func glow(_ path: CGPath, width: Double, blur: Double, _ color: CGColor) {
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: 4 * n), blur: blur * k, color: color)
    var away = CGAffineTransform(translationX: 0, y: -4 * n)
    c.addPath(path.copy(using: &away)!); c.setLineWidth(width * k); c.setStrokeColor(rgb(0)); c.strokePath()
    c.restoreGState()
}
/// Draws, and then lets it fade by a gradient of white with more or less alpha.
func faded(_ from: CGPoint, _ to: CGPoint, _ steps: [(CGFloat, Double)], _ draw: () -> Void) {
    c.beginTransparencyLayer(auxiliaryInfo: nil); draw()
    c.setBlendMode(.destinationIn); c.drawLinearGradient(gradient(steps.map { rgb(0xFFFFFF, $0.1) }, steps.map(\.0)), start: from, end: to, options: all)
    c.setBlendMode(.normal); c.endTransparencyLayer()
}
/// One scale: a leaf with a slender tip that leans to one side, and its base far below.
func scale(_ x: Double, _ tip: Double, _ w: Double, _ h: Double, _ lean: Double) -> CGPath {
    let p = CGMutablePath(); p.move(to: point(x + lean, tip))
    p.addCurve(to: point(x + w, tip - h), control1: point(x + lean + w * 0.10, tip - h * 0.34), control2: point(x + w * 1.02, tip - h * 0.42))
    p.addLine(to: point(x + w, tip - 1700)); p.addLine(to: point(x - w, tip - 1700)); p.addLine(to: point(x - w, tip - h))
    p.addCurve(to: point(x + lean, tip), control1: point(x - w * 1.02, tip - h * 0.42), control2: point(x + lean - w * 0.10, tip - h * 0.34)); p.closeSubpath(); return p
}
// x, tip, half width, height, lean, colour at the tip, below, and of the light
let scales: [(Double, Double, Double, Double, Double, Int, Int, Int)] = dark ? [
    (610, 1120, 350, 860, 40, 0x5F8F36, 0x2A0B22, 0xC6F08A), (150, 960, 370, 840, -50, 0x84204F, 0x1B0613, 0xFF9CC4), (1050, 940, 380, 840, 60, 0x7A1C49, 0x14040F, 0xFF9CC4),
    (560, 760, 410, 820, -20, 0xA3275E, 0x150410, 0xFFA9CB), (90, 470, 410, 760, -30, 0x7C1D4A, 0x10030B, 0xFF92BE), (1040, 440, 430, 760, 40, 0x8A2152, 0x0E030A, 0xFF92BE), (590, 270, 450, 640, 20, 0xA82C64, 0x12040E, 0xFFA9CB)]
    : [(610, 1120, 350, 860, 40, 0xB4E45C, 0xF0607F, 0xFFFFFF), (150, 960, 370, 840, -50, 0xFFA0BA, 0xD92258, 0xFFFFFF), (1050, 940, 380, 840, 60, 0xFF92AF, 0xC5174E, 0xFFFFFF),
       (560, 760, 410, 820, -20, 0xFF86A7, 0xBC124A, 0xFFFFFF), (90, 470, 410, 760, -30, 0xFF7DA1, 0xA80F48, 0xFFF2F6), (1040, 440, 430, 760, 40, 0xFB6E98, 0x980D49, 0xFFF2F6), (590, 270, 450, 640, 20, 0xFF8DAE, 0x930E4A, 0xFFFFFF)]

c.addPath(disc); c.clip()
c.drawLinearGradient(gradient(dark ? [rgb(0x3E1238), rgb(0x0E030D)] : [rgb(0xFFE0E8), rgb(0xF0456F)], [0, 1]), start: point(200, 1200), end: point(1000, 200), options: all)
for (x, tip, w, h, lean, top, bottom, light) in scales {
    let p = scale(x, tip, w, h, lean), high = point(x + lean, tip), low = point(x, tip - h * 0.95)
    c.saveGState(); c.setShadow(offset: CGSize(width: 0, height: 10 * k), blur: 90 * k, color: rgb(dark ? 0 : 0x5A0026, dark ? 0.85 : 0.42)); c.addPath(p); c.setFillColor(rgb(bottom)); c.fillPath(); c.restoreGState()
    c.saveGState(); c.addPath(p); c.clip()
    c.drawLinearGradient(gradient([rgb(top), rgb(bottom)], [0, 1]), start: high, end: low, options: all)
    // Wide and soft, then narrow, then a fine line: brightest a little below the tip, and gone towards the base
    faded(high, low, [(0, 0.75), (0.25, 1), (0.7, 0.35), (1, 0.05)]) {
        glow(p, width: 60, blur: 150, rgb(light, dark ? 0.30 : 0.42))
        glow(p, width: 14, blur: 34, rgb(light, dark ? 0.42 : 0.55))
        glow(p, width: 7, blur: 5, rgb(light, dark ? 0.80 : 0.92))
    }
    c.restoreGState()
}
if !isIcon {
    // The edge as of a glass ball: no line, but light that comes from above and is thrown back from below, and hardly any at the sides
    if dark { c.drawRadialGradient(gradient([rgb(0, 0), rgb(0, 0), rgb(0x05000A, 0.45)], [0, 0.86, 1]), startCenter: point(600, 600), startRadius: 0, endCenter: point(600, 600), endRadius: 598 * k, options: []) }
    faded(point(520, 1200), point(680, 0), [(0, 1), (0.16, 0.5), (0.42, 0.08), (0.62, 0.08), (0.86, 0.5), (1, 1)]) {
        glow(disc, width: 10, blur: 40, rgb(dark ? 0xFFC4DE : 0xFFFFFF, dark ? 0.38 : 0.55))
        glow(disc, width: 9, blur: 9, rgb(0xFFFFFF, dark ? 0.62 : 0.95))
    }
}
let small = canvas(pixels); small.interpolationQuality = .high
// In halves: one step from 2400 would leave out pixels
var image = c.makeImage()!, size = Int(n)
while size / 2 >= pixels { size /= 2; let half = canvas(size); half.interpolationQuality = .high; half.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size)); image = half.makeImage()! }
small.draw(image, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
try! NSBitmapImageRep(cgImage: small.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(filePath: a[1]))
