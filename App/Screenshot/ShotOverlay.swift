import AppKit

extension ShotCanvas {
    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        func paint(_ image: CGImage, in r: CGRect) {
            c.saveGState()
            c.translateBy(x: r.minX, y: r.maxY)
            c.scaleBy(x: 1, y: -1)
            c.interpolationQuality = .none
            c.draw(image, in: CGRect(origin: .zero, size: r.size))
            c.restoreGState()
        }
        paint(source.image, in: bounds)
        let mask = NSBezierPath(rect: bounds)
        mask.windingRule = .evenOdd
        if let r = selection ?? highlight { mask.appendRect(r) }
        NSColor.black.withAlphaComponent(0.42).setFill()
        mask.fill()
        if let r = selection ?? highlight, !r.isEmpty {
            c.saveGState()
            c.clip(to: r)
            for (i, mark) in marks.enumerated() where edit?.index != i { mark.draw() }
            c.restoreGState()
            NSColor.systemBlue.setStroke()
            let edge = NSBezierPath(rect: r)
            edge.lineWidth = 1.5
            edge.stroke()
            func dots(_ points: [CGPoint], radius: CGFloat) {
                for p in points {
                    let dot = NSBezierPath(
                        ovalIn: CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
                    NSColor.white.setFill()
                    dot.fill()
                    NSColor.systemBlue.setStroke()
                    dot.stroke()
                }
            }
            if selection != nil {
                dots(r.anchors, radius: 5)
                if let selected, edit == nil, drag == nil { dots(marks[selected].handles, radius: 3.5) }
            }
            let px = source.pixels(r)
            label("\(Int(px.width)) × \(Int(px.height))", at: CGPoint(x: r.minX, y: r.minY < 31 ? r.minY + 8 : r.minY - 30))
        }
        if choosing, let p = pointer {
            let x = min(source.image.width - 1, max(0, Int(p.x * source.sx)))
            let y = min(source.image.height - 1, max(0, Int(p.y * source.sy)))
            let rect = CGRect(
                x: p.x + 174 < bounds.width ? p.x + 18 : p.x - 166,
                y: p.y + 145 < bounds.height ? p.y + 18 : p.y - 138, width: 148, height: 120
            ).inside(bounds)
            let sample = CGRect(x: x - 9, y: y - 5, width: 19, height: 11)
            let valid = sample.intersection(CGRect(x: 0, y: 0, width: source.image.width, height: source.image.height))
            guard let patch = source.image.cropping(to: valid) else { return }
            NSColor.black.withAlphaComponent(0.86).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
            let target = CGRect(
                x: rect.midX - 66.5 + (valid.minX - sample.minX) * 7, y: rect.minY + 7 + (valid.minY - sample.minY) * 7,
                width: valid.width * 7, height: valid.height * 7)
            paint(patch, in: target)
            NSColor.systemBlue.setStroke()
            NSBezierPath(rect: CGRect(x: rect.midX - 3.5, y: rect.minY + 42, width: 7, height: 7)).stroke()
            let color = NSBitmapImageRep(cgImage: patch).colorAt(x: x - Int(valid.minX), y: y - Int(valid.minY))?
                .usingColorSpace(.sRGB)
            let hex =
                color.map {
                    String(
                        format: "#%02X%02X%02X", Int($0.redComponent * 255), Int($0.greenComponent * 255),
                        Int($0.blueComponent * 255))
                } ?? ""
            label("\(x),\(y) \(hex)", at: CGPoint(x: rect.minX + 2, y: rect.maxY - 30), background: false)
        }
    }
    private func label(_ text: String, at point: CGPoint, background: Bool = true) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let r = CGRect(origin: point, size: CGSize(width: size.width + 16, height: size.height + 8)).inside(bounds)
        if background {
            NSColor.black.withAlphaComponent(0.75).setFill()
            NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
        }
        (text as NSString).draw(at: CGPoint(x: r.minX + 8, y: r.minY + 4), withAttributes: attributes)
    }
}
