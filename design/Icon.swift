// 栏猫 · BarSpace. The production icon generates all ten macOS variants without studio assets.
import AppKit

private let white: UInt32 = 0xFFFFFF
typealias Box = NSRect
func color(_ rgb: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
        blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}
var cg: CGContext { NSGraphicsContext.current!.cgContext }
func group(_ drawing: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    drawing()
    NSGraphicsContext.restoreGraphicsState()
}

func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat = 0) -> NSBezierPath {
    let frame = Box(x: x, y: y, width: w, height: h)
    return NSBezierPath(roundedRect: frame, xRadius: r, yRadius: r)
}
func oval(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSBezierPath {
    NSBezierPath(ovalIn: Box(x: x, y: y, width: w, height: h))
}
func fill(_ p: NSBezierPath, _ v: UInt32, _ alpha: CGFloat = 1) {
    color(v, alpha).setFill()
    p.fill()
}
func stroke(_ p: NSBezierPath, _ v: UInt32, _ width: CGFloat, _ alpha: CGFloat = 1) {
    color(v, alpha).setStroke()
    p.lineWidth = width
    p.lineCapStyle = .round
    p.lineJoinStyle = .round
    p.stroke()
}
func line(
    _ x: CGFloat, _ y: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ v: UInt32, _ width: CGFloat, _ a: CGFloat = 1
) {
    let p = NSBezierPath()
    p.move(to: .init(x: x, y: y))
    p.line(to: .init(x: x2, y: y2))
    stroke(p, v, width, a)
}
extension NSBezierPath {
    func m(_ x: CGFloat, _ y: CGFloat) { move(to: CGPoint(x: x, y: y)) }
    func l(_ x: CGFloat, _ y: CGFloat) { line(to: CGPoint(x: x, y: y)) }
    func c(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ x: CGFloat, _ y: CGFloat) {
        curve(to: .init(x: x, y: y), controlPoint1: .init(x: x1, y: y1), controlPoint2: .init(x: x2, y: y2))
    }
}
func gradient(_ p: NSBezierPath, _ colors: [UInt32], _ angle: CGFloat = 90) {
    NSGradient(colors: colors.map { color($0) })!.draw(in: p, angle: angle)
}
func halo(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ v: UInt32, _ a: CGFloat) {
    let g = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        colors: [color(v, a).cgColor, color(v, 0).cgColor] as CFArray, locations: nil)!
    cg.drawRadialGradient(
        g, startCenter: .init(x: x, y: y), startRadius: 0, endCenter: .init(x: x, y: y),
        endRadius: radius, options: [])
}
func shadow(_ blur: CGFloat, _ offset: CGFloat, _ ink: UInt32, _ alpha: CGFloat, _ code: () -> Void) {
    group {
        let k = abs(cg.ctm.a)
        cg.setShadow(
            offset: CGSize(width: 0, height: -offset * k), blur: blur * k, color: color(ink, alpha).cgColor)
        code()
    }
}

func square(_ d: CGFloat, _ r: CGFloat) -> NSBezierPath {
    // Curvature-continuous corners, with room around each tile at iconset sizes.
    let p = NSBezierPath()
    let n = 1024 - d
    let k = r * 0.665
    p.m(d + r, d)
    p.l(n - r, d)
    p.c(n - r + k, d, n, d + r - k, n, d + r)
    p.l(n, n - r)
    p.c(n, n - r + k, n - r + k, n, n - r, n)
    p.l(d + r, n)
    p.c(d + r - k, n, d, n - r + k, d, n - r)
    p.l(d, d + r)
    p.c(d, d + r - k, d + r - k, d, d + r, d)
    p.close()
    return p
}
func iconBase(_ colors: [UInt32], _ glow: UInt32, _ small: Bool, _ angle: CGFloat = 70) {
    let tile = square(92, 230)
    if !small { shadow(22, 13, 0x0B1126, 0.28) { fill(tile, 0x14203A) } }
    gradient(tile, colors, angle)
    if !small {
        group {
            tile.addClip()
            halo(210, 120, 670, glow, 0.32)
        }
        stroke(square(97, 225), 0xFFFFFF, 6, 0.24)
        stroke(square(92, 230), 0x111931, 2.2, 0.13)
    }
}

func kitten(_ small: Bool) {
    iconBase([0xFFE97A, 0xFFBF2E, 0xFF8736], 0xFFF7D6, small, 76)
    group {
        square(94, 227).addClip()
        let head = NSBezierPath()
        head.m(186, 533)
        head.c(191, 475, 201, 442, 236, 390)
        head.c(230, 335, 220, 226, 256, 206)
        head.c(285, 190, 354, 248, 397, 279)
        head.c(470, 252, 549, 252, 618, 274)
        head.c(681, 218, 739, 194, 759, 210)
        head.c(788, 230, 784, 330, 778, 389)
        head.c(825, 460, 849, 558, 818, 644)
        head.c(778, 756, 643, 793, 501, 791)
        head.c(312, 790, 163, 707, 186, 533)
        head.close()
        if !small { shadow(25, 17, 0xC35312, 0.45) { fill(head, 0x271D20) } }
        gradient(head, [0x3C3440, 0x161520, 0x100E17], 68)
        if !small { stroke(head, 0x4B4145, 4, 0.8) }
        for i in 0..<2 {
            let x: CGFloat = i == 0 ? 303 : 551
            let z: CGFloat = i == 0 ? 49 : 17
            let eye = oval(x, 393, 165, 188)
            gradient(eye, [0xFFFFFF, 0xFFF0C7], 88)
            fill(oval(x + z, 465, 93, 113), 0x14121C)
            if !small { fill(oval(x + z + 15, 477, 24, 24), white) }
        }
        let nose = NSBezierPath()
        nose.m(478, 578)
        nose.c(475, 550, 548, 550, 545, 578)
        nose.c(543, 608, 519, 619, 512, 619)
        nose.c(503, 619, 481, 606, 478, 578)
        gradient(nose, [0xFF9F49, 0xFF511F])
        let rail = rect(97, 676, 830, 270, 0)
        gradient(rail, [0x2757FF, 0x1029C7], 76)
        fill(rect(95, 671, 834, 12), 0x9BB9FF)
        fill(rect(398, 676, 228, 79, 38), 0x0D1022)
        fill(rect(398, 675, 228, 37), 0x0D1022)
        for x in [CGFloat(220), CGFloat(630)] {
            let paw = rect(x, 617, 173, 149, 73)
            if !small { shadow(13, 12, 0x060E49, 0.42) { fill(paw, 0x151323) } }
            gradient(paw, [0x373240, 0x161420], 73)
            if !small {
                line(x + 65, 728, x + 65, 761, 0x12101A, 9)
                line(x + 110, 728, x + 110, 759, 0x12101A, 9)
            }
        }
    }
}

func icon(pixels: Int) throws -> Data {
    let width = pixels
    let height = pixels
    let factor = CGFloat(pixels) / 1024
    let s = CGColorSpace(name: CGColorSpace.sRGB)!
    guard
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: s, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw CocoaError(.fileWriteUnknown) }
    ctx.translateBy(x: 0, y: CGFloat(height))
    ctx.scaleBy(x: factor, y: -factor)
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
    // At 16 and 32 pixels the catchlights and paw lines obscure the silhouette.
    kitten(pixels <= 32)
    NSGraphicsContext.restoreGraphicsState()
    guard let image = ctx.makeImage(),
        let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    else { throw CocoaError(.fileWriteUnknown) }
    return data
}

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("使用 Scripts/icon 生成图标。\n".utf8))
    exit(64)
}
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let name = "icon_\(points)x\(points)" + (factor == 2 ? "@2x" : "") + ".png"
        try icon(pixels: points * factor).write(to: output.appendingPathComponent(name))
    }
}
