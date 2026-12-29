import AppKit
import BarSpaceCore
import ImageIO
import UniformTypeIdentifiers

enum ShotTool: String, CaseIterable, Codable, Sendable {
    case rect, ellipse, arrow, pen, text, mosaic, number
    var symbol: String {
        switch self {
        case .rect: "rectangle"
        case .ellipse: "oval"
        case .arrow: "arrow.up.right"
        case .pen: "pencil.tip"
        case .text: "textformat"
        case .mosaic: "checkerboard.rectangle"
        case .number: "1.circle"
        }
    }
    var sizes: [CGFloat] {
        switch self {
        case .text: [14, 20, 28, 36]
        case .number: [20, 26, 32, 40]
        case .mosaic: [5, 9, 14, 21]
        default: [2, 3, 5, 8]
        }
    }
}

enum ShotInk: String, CaseIterable, Codable, Sendable {
    case red, yellow, green, blue, white, black
    var color: NSColor {
        switch self {
        case .red: .systemRed
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .blue: .systemBlue
        case .white: .white
        case .black: .black
        }
    }
    var contrast: NSColor { self == .white || self == .yellow || self == .green ? .black : .white }
}

struct ShotStyle: Codable, Equatable, Sendable {
    var ink = ShotInk.red
    var size = 1
    var alternate = false
    var background = false
    var start = 1
}

struct ShotOptions: Codable, Equatable {
    var toShelf = false
    var styles: [String: ShotStyle] = [:]
    subscript(_ tool: ShotTool) -> ShotStyle {
        get { styles[tool.rawValue] ?? ShotStyle() }
        set { styles[tool.rawValue] = newValue }
    }
}

extension CGRect {
    static func between(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
    var anchors: [CGPoint] {
        [(minX, minY), (midX, minY), (maxX, minY), (maxX, midY), (maxX, maxY), (midX, maxY), (minX, maxY), (minX, midY)]
            .map { CGPoint(x: $0.0, y: $0.1) }
    }
    func limited(_ p: CGPoint) -> CGPoint {
        CGPoint(x: max(minX, min(maxX, p.x)), y: max(minY, min(maxY, p.y)))
    }
    func inside(_ container: CGRect) -> CGRect {
        CGRect(
            x: max(container.minX, min(container.maxX - width, minX)),
            y: max(container.minY, min(container.maxY - height, minY)), width: width, height: height)
    }
    func stretching(_ index: Int, to point: CGPoint) -> CGRect {
        let fixed = anchors[(index + 4) % 8]
        return .between(
            CGPoint(x: index % 4 == 1 ? minX : fixed.x, y: index % 4 == 3 ? minY : fixed.y),
            CGPoint(x: index % 4 == 1 ? maxX : point.x, y: index % 4 == 3 ? maxY : point.y))
    }
}

struct ShotMark: Equatable, Sendable {
    var tool: ShotTool
    var style: ShotStyle
    var a: CGPoint
    var b: CGPoint
    var path: [CGPoint] = []
    var text = ""
    var size: CGFloat { tool.sizes[max(0, min(style.size, tool.sizes.count - 1))] }
    var font: NSFont { .systemFont(ofSize: size, weight: style.alternate ? .bold : .regular) }
    var box: CGRect {
        switch tool {
        case .number: return CGRect(x: a.x - size / 2, y: a.y - size / 2, width: size, height: size)
        case .pen:
            return path.reduce(CGRect(origin: a, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
        default: return .between(a, b)
        }
    }
    var handles: [CGPoint] {
        switch tool {
        case .arrow: [a, b]
        case .number: []
        default: box.anchors
        }
    }

    func moved(_ dx: CGFloat, _ dy: CGFloat) -> Self {
        func offset(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + dx, y: p.y + dy) }
        var copy = self
        copy.a = offset(a)
        copy.b = offset(b)
        copy.path = path.map(offset)
        return copy
    }

    func resized(_ handle: Int, to point: CGPoint) -> Self {
        var copy = self
        if tool == .arrow {
            if handle == 0 { copy.a = point } else { copy.b = point }
        } else {
            let old = box
            let new = old.stretching(handle, to: point)
            guard new.width >= 3, new.height >= 3 else { return self }
            copy.a = new.origin
            copy.b = CGPoint(x: new.maxX, y: new.maxY)
            if tool == .pen {
                copy.path = path.map {
                    CGPoint(
                        x: new.minX + ($0.x - old.minX) * new.width / max(1, old.width),
                        y: new.minY + ($0.y - old.minY) * new.height / max(1, old.height))
                }
            }
        }
        return copy
    }

    private var line: NSBezierPath {
        let p = NSBezierPath()
        p.move(to: path.first ?? a)
        for point in path.dropFirst() { p.line(to: point) }
        if tool == .arrow { p.line(to: b) }
        return p
    }
    func hits(_ point: CGPoint) -> Bool {
        guard box.insetBy(dx: -6, dy: -6).contains(point) else { return false }
        switch tool {
        case .pen, .arrow:
            return line.cgPath.copy(strokingWithWidth: max(12, size + 6), lineCap: .round, lineJoin: .round, miterLimit: 1)
                .contains(point)
        case .rect, .ellipse:
            if style.alternate { return true }
            let p = tool == .rect ? NSBezierPath(rect: box) : NSBezierPath(ovalIn: box)
            return p.cgPath.copy(strokingWithWidth: max(12, size + 6), lineCap: .round, lineJoin: .round, miterLimit: 1)
                .contains(point)
        default: return true
        }
    }

    // All coordinates are in display points, top-left origin. The same paths are
    // rendered in the overlay and in a fresh, opaque bitmap for delivery.
    func draw() {
        let r = box
        style.ink.color.set()
        switch tool {
        case .rect, .ellipse:
            let p = tool == .rect ? NSBezierPath(rect: r) : NSBezierPath(ovalIn: r)
            p.lineWidth = size
            if style.alternate { p.fill() } else { p.stroke() }
        case .arrow, .pen:
            let p = line
            if tool == .arrow {
                func head(_ tip: CGPoint, from base: CGPoint) {
                    let angle = atan2(base.y - tip.y, base.x - tip.x)
                    let length = min(hypot(base.x - tip.x, base.y - tip.y) * 0.42, 8 + size * 2)
                    for theta in [angle - 0.5, angle + 0.5] {
                        p.move(to: tip)
                        p.line(to: CGPoint(x: tip.x + length * cos(theta), y: tip.y + length * sin(theta)))
                    }
                }
                head(b, from: a)
                if style.alternate { head(a, from: b) }
            }
            p.lineWidth = size
            p.lineCapStyle = .round
            p.lineJoinStyle = .round
            p.stroke()
        case .mosaic:
            // Never sample the underlying pixels. Even single-color or tiny
            // secrets cannot be inferred from block averages or alpha.
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.shouldAntialias = false
            NSColor(white: 0.29, alpha: 1).setFill()
            r.fill()
            NSColor(white: 0.45, alpha: 1).setFill()
            for row in 0..<Int(ceil(r.height / size)) {
                for col in stride(from: row % 2, to: Int(ceil(r.width / size)), by: 2) {
                    CGRect(
                        x: r.minX + CGFloat(col) * size, y: r.minY + CGFloat(row) * size,
                        width: size, height: size
                    ).intersection(r).fill()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
        case .text:
            if style.background {
                style.ink.contrast.withAlphaComponent(0.85).setFill()
                NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
            }
            (text as NSString).draw(
                with: r.insetBy(dx: 6, dy: 4), options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font, .foregroundColor: style.ink.color])
        case .number:
            NSBezierPath(ovalIn: r).fill()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size * (text.count > 2 ? 0.38 : 0.55), weight: .bold),
                .foregroundColor: style.ink.contrast,
            ]
            let s = (text as NSString).size(withAttributes: attrs)
            (text as NSString).draw(at: CGPoint(x: a.x - s.width / 2, y: a.y - s.height / 2), withAttributes: attrs)
        }
    }
}

struct ShotFrame: Sendable {
    let image: CGImage
    let size: CGSize
    var sx: CGFloat { CGFloat(image.width) / size.width }
    var sy: CGFloat { CGFloat(image.height) / size.height }
    func pixels(_ rect: CGRect) -> CGRect {
        let clipped = rect.intersection(CGRect(origin: .zero, size: size))
        guard !clipped.isEmpty else { return .zero }
        return .between(
            CGPoint(x: (clipped.minX * sx).rounded(), y: (clipped.minY * sy).rounded()),
            CGPoint(x: (clipped.maxX * sx).rounded(), y: (clipped.maxY * sy).rounded()))
    }
    func aligned(_ rect: CGRect) -> CGRect {
        pixels(rect).applying(.init(scaleX: 1 / sx, y: 1 / sy))
    }

    func png(_ selection: CGRect, marks: [ShotMark]) throws -> Data {
        let crop = pixels(selection)
        guard !crop.isEmpty, let part = image.cropping(to: crop),
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let c = CGContext(
                data: nil, width: part.width, height: part.height, bitsPerComponent: 8,
                bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw ShotFailure.export }
        c.draw(part, in: CGRect(origin: .zero, size: crop.size))
        c.translateBy(x: -crop.minX, y: crop.maxY)
        c.scaleBy(x: sx, y: -sy)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
        for mark in marks { mark.draw() }
        NSGraphicsContext.restoreGraphicsState()
        try Task.checkCancellation()
        let data = NSMutableData()
        guard let flat = c.makeImage(),
            let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw ShotFailure.export }
        CGImageDestinationAddImage(dest, flat, nil)
        guard CGImageDestinationFinalize(dest) else { throw ShotFailure.export }
        return try Self.strippedPNG(data as Data)
    }

    // ImageIO can insert eXIf even when given a new bitmap and no properties.
    // Keep image and color chunks only. This input is always our own RGB PNG.
    private static func strippedPNG(_ data: Data) throws -> Data {
        let keep = ["IHDR", "IDAT", "IEND", "sRGB", "gAMA", "cHRM", "iCCP"]
        var result = Data(data.prefix(8))
        var offset = 8
        while offset + 12 <= data.count {
            let length = data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            let end = offset + 12 + length
            guard end <= data.count else { throw ShotFailure.export }
            let type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
            if keep.contains(type) { result.append(data[offset..<end]) }
            if type == "IEND" { return result }
            offset = end
        }
        throw ShotFailure.export
    }
}

enum ShotFailure: String, LocalizedError {
    case failed, export, permission, clipboardChanged, timedOut
    var errorDescription: String? { L10n.text("Capture.\(rawValue)") }
}
