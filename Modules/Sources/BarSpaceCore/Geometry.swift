import CoreGraphics
import Foundation

/// All frames are in points with a top-left origin. The same frames drive rendering and hit testing.
public struct MenuGeometry: Equatable, Sendable {
    public struct Cell: Equatable, Sendable {
        public let column: MenuColumn
        public let frame: CGRect

        public func rect(of id: PluginID?) -> CGRect {
            guard case .pair(let pair) = column, let id, pair.contains(id) else { return frame }
            let half = frame.height / 2
            return CGRect(x: frame.minX, y: id == pair.top ? frame.minY : frame.midY, width: frame.width, height: half)
        }
        public func plugin(at y: CGFloat) -> PluginID? {
            switch column {
            case .pair(let pair): y < frame.midY ? pair.top : pair.bottom
            case .single(let id): id
            case .fallback, .community: nil
            }
        }
    }
    public let cells: [Cell]
    public let size: CGSize
    public let minimumWidth: CGFloat

    public init(columns: [MenuColumn], widths: [CGFloat], height: CGFloat = 22, gap: CGFloat = 3,
                extra: CGFloat = 0, edgeInset: CGFloat = 0) {
        let widths = columns.indices.map { i in
            widths.indices.contains(i) && widths[i].isFinite ? max(12, ceil(widths[i])) : 20
        }
        let spacing = gap.isFinite ? min(9, max(1, gap)) : 3
        let space = spacing * CGFloat(max(0, columns.count - 1))
        let inset = edgeInset.isFinite && !columns.isEmpty ? min(10, max(0, edgeInset)) : 0
        let minimum = widths.reduce(0, +) + space + 2 * inset
        let room = extra.isFinite ? min(144, max(0, extra)) : 0
        minimumWidth = minimum
        let perColumn = room / CGFloat(max(1, columns.count))
        var x: CGFloat = inset
        var result: [Cell] = []
        for (i, column) in columns.enumerated() {
            let next = x + widths[i] + perColumn
            result.append(Cell(column: column, frame: CGRect(x: x.rounded(), y: 0,
                                   width: next.rounded() - x.rounded(), height: height)))
            x = next + spacing
        }
        cells = result
        size = CGSize(width: (minimum + room).rounded(), height: height)
    }

    /// Divide the space between columns equally; a click near an icon should not be lost.
    public func hit(_ point: CGPoint) -> Cell? {
        guard !cells.isEmpty, point.x >= 0, point.x < size.width,
              point.y >= 0, point.y < size.height else { return nil }
        for i in 1..<cells.count {
            if point.x < (cells[i - 1].frame.maxX + cells[i].frame.minX) / 2 { return cells[i - 1] }
        }
        return cells.last
    }
    public func cell(for plugin: PluginID?) -> Cell? {
        guard let plugin else { return nil }
        return cells.first { $0.column.members.contains(plugin) }
    }
}

/// In global, bottom-left AppKit coordinates. The pointer is part of the panel itself.
public struct PopoverPlacement: Equatable, Sendable {
    public let frame: CGRect
    public let arrowX: CGFloat
    public init(anchor: CGRect, panel: CGSize, visible: CGRect, margin: CGFloat = 6, gap: CGFloat = 3) {
        let width = min(panel.width, max(0, visible.width - 2 * margin))
        let x = max(visible.minX + margin, min(anchor.midX - width / 2, visible.maxX - margin - width))
        let ceiling = anchor.minY - gap
        let height = min(panel.height, max(0, ceiling - visible.minY - margin))
        frame = CGRect(x: x.rounded(), y: (ceiling - height).rounded(.down), width: width, height: height)
        let border = min(16, width / 2)
        arrowX = min(width - border, max(border, anchor.midX - frame.minX))
    }
}
