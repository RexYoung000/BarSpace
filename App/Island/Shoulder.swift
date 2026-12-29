import SwiftUI
import BarSpaceCore

extension IslandGeometry {
    // Only grow the drawing surface. Keep both sides symmetric, even if a
    // narrow display leaves less room than the nominal arc radius.
    var shoulderReach: CGFloat {
        guard #available(macOS 26.0, *), notched else { return 0 }
        return max(0, min(IslandOutline.maximumReach, expanded.minX - screen.minX, screen.maxX - expanded.maxX))
    }

    var expandedSurface: CGRect { expanded.insetBy(dx: -shoulderReach, dy: 0) }

    // During a resize the live frame may still be narrower than the content.
    func interactionFrame(in frame: CGRect) -> CGRect {
        guard shoulderReach > 0, frame.width > expanded.width else { return frame }
        return frame.insetBy(dx: (frame.width - expanded.width) / 2, dy: 0)
    }
}

/// Only the final clip sees this path. The single native glass surface is a
/// standard shape. The two concave arcs leave the body and hit area unchanged.
struct IslandOutline: Shape {
    static let maximumReach: CGFloat = 9
    let reach: CGFloat
    static let body = UnevenRoundedRectangle(bottomLeadingRadius: 22, bottomTrailingRadius: 22, style: .continuous)

    func path(in rect: CGRect) -> Path {
        let r = reach
        let body = rect.insetBy(dx: r, dy: 0)
        var p = Self.body.path(in: body)
        let k: CGFloat = 0.5522847498
        for (x, direction) in [(rect.minX, CGFloat(1)), (rect.maxX, CGFloat(-1))] {
            let d = r * direction
            p.move(to: CGPoint(x: x, y: rect.minY))
            p.addCurve(to: CGPoint(x: x + d, y: rect.minY + r),
                       control1: CGPoint(x: x + k * d, y: rect.minY),
                       control2: CGPoint(x: x + d, y: rect.minY + (1 - k) * r))
            p.addLine(to: CGPoint(x: x + d, y: rect.minY))
            p.closeSubpath()
        }
        return p
    }
}

/// Cover the camera to its lower edge. The fade fits in the gap between
/// the title and the first row, keeping the metric cards free of shading.
struct CameraShade: View {
    let width: CGFloat
    let height: CGFloat
    static let overscan: CGFloat = 4
    // The card starts 9 pt below the header, or 4 pt during its 5 pt entrance.
    // Stop at +3 so even the first visible animation frame has a clear gap.
    static let fadeLength: CGFloat = 3
    private var side: LinearGradient {
        LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black.opacity(0.07), location: 0.29),
            .init(color: .black.opacity(0.36), location: 0.57),
            .init(color: .black.opacity(0.85), location: 0.82),
            .init(color: .black, location: 1)
        ], startPoint: .leading, endPoint: .trailing)
    }
    var body: some View {
        HStack(spacing: 0) {
            side
            Color.black.frame(width: width + 2 * Self.overscan)
            side.scaleEffect(x: -1, y: 1)
        }
        .frame(height: height + Self.fadeLength)
        .mask {
            VStack(spacing: 0) {
                Color.black.frame(height: height)
                LinearGradient(stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black.opacity(0.81), location: 0.19),
                    .init(color: .black.opacity(0.19), location: 0.62),
                    .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
        }
        .background(alignment: .top) {
            LinearGradient(stops: [
                .init(color: .black.opacity(0.94), location: 0),
                .init(color: .black.opacity(0.45), location: 0.28),
                .init(color: .black.opacity(0.11), location: 0.66),
                .init(color: .clear, location: 1)
            ], startPoint: .top, endPoint: .bottom).frame(height: height)
        }
        .clipped()
    }
}

@available(macOS 26.0, *)
struct NotchedIslandSurface: View {
    let geometry: IslandGeometry
    let opacity: Int
    let solid: Bool

    var body: some View {
        let outline = IslandOutline(reach: geometry.shoulderReach)
        // The window is rounded to screen points. The camera need not be.
        let offset = geometry.exclusion.midX - geometry.expanded.midX
        Group {
            if solid {
                outline.fill(.black)
            } else {
                IslandOutline.body.nativeGlass(opacity: opacity)
                    .overlay(Color.black.opacity(0.61))
                    .overlay(alignment: .top) {
                        CameraShade(width: geometry.exclusion.width, height: geometry.headerHeight)
                            .padding(.horizontal, -abs(offset))
                            .offset(x: offset)
                    }
                    .clipShape(outline)
            }
        }
        .frame(width: geometry.expandedSurface.width)
        .allowsHitTesting(false)
    }
}
