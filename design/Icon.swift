// Puzzle Cat is the single master for the application and the studio layouts.
import AppKit

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("使用 Scripts/icon 生成图标。\n".utf8))
    exit(64)
}
let artworkURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("PuzzleCat.png")
guard let artwork = NSImage(contentsOf: artworkURL), artwork.isValid,
      let bitmap = artwork.representations.first, bitmap.pixelsWide == bitmap.pixelsHigh,
      bitmap.pixelsWide >= 1024 else {
    FileHandle.standardError.write(Data("缺少有效的正方形图标母版 design/PuzzleCat.png（至少 1024 px）。\n".utf8))
    exit(65)
}

func color(_ rgb: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
        blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

// Keep the inset, continuous corners and highlight of the approved macOS tile.
func square(_ inset: CGFloat, _ radius: CGFloat) -> NSBezierPath {
    let path = NSBezierPath()
    let d = inset, n = 1024 - d, r = radius, k = r * 0.665
    func arc(_ x: CGFloat, _ y: CGFloat, _ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat) {
        path.curve(to: .init(x: x, y: y), controlPoint1: .init(x: x1, y: y1), controlPoint2: .init(x: x2, y: y2))
    }
    path.move(to: .init(x: d + r, y: d))
    path.line(to: .init(x: n - r, y: d))
    arc(n, d + r, n - r + k, d, n, d + r - k)
    path.line(to: .init(x: n, y: n - r))
    arc(n - r, n, n, n - r + k, n - r + k, n)
    path.line(to: .init(x: d + r, y: n))
    arc(d, n - r, d + r - k, n, d, n - r + k)
    path.line(to: .init(x: d, y: d + r))
    arc(d + r, d, d, d + r - k, d + r - k, d)
    path.close()
    return path
}

func icon(pixels: Int) throws -> Data {
    let factor = CGFloat(pixels) / 1024
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4,
                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw CocoaError(.fileWriteUnknown) }
    ctx.translateBy(x: 0, y: CGFloat(pixels))
    ctx.scaleBy(x: factor, y: -factor)
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
    let mask = square(92, 230)
    NSGraphicsContext.saveGraphicsState()
    ctx.setShadow(offset: CGSize(width: 0, height: -13 * factor), blur: 22 * factor, color: color(0x241526, 0.2).cgColor)
    color(0x231E26).setFill()
    mask.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.saveGraphicsState()
    mask.addClip()
    artwork.draw(in: mask.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                 hints: [.interpolation: NSImageInterpolation.high])
    NSGraphicsContext.restoreGraphicsState()
    let highlight = square(95, 227)
    color(0xFFFFFF, 0.22).setStroke()
    highlight.lineWidth = 5
    highlight.stroke()
    color(0x412004, 0.15).setStroke()
    mask.lineWidth = 1
    mask.stroke()
    NSGraphicsContext.restoreGraphicsState()
    guard let image = ctx.makeImage(),
          let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    else { throw CocoaError(.fileWriteUnknown) }
    return data
}

let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let name = "icon_\(points)x\(points)" + (factor == 2 ? "@2x" : "") + ".png"
        try icon(pixels: points * factor).write(to: output.appendingPathComponent(name), options: .atomic)
    }
}
