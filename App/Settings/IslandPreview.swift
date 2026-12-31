import SwiftUI
import BarSpaceCore

struct IslandPreview: View {
    let model: AppModel
    @Binding var zoom: Double
    @State private var activeColumn: PreviewReference?

    static func geometry(for model: AppModel, fitting width: CGFloat? = nil) -> IslandGeometry {
        // At 2× in a narrow window only shorten the empty camera gap. The
        // readings, rounded corners and button bounds still scale together.
        var camera: CGFloat = 176
        if model.islandHasNotch, let width {
            let natural = geometry(for: model)
            let fixed = natural.compactSurface.width - natural.exclusion.width
            camera = min(camera, max(50, floor(width - fixed)))
        }
        return IslandGeometry(screen: CGRect(x: 0, y: 0, width: 1200, height: 800),
            topInset: model.islandHasNotch ? 32 : 0,
            leading: CGRect(x: 0, y: 768, width: 600 - camera / 2, height: 32),
            trailing: CGRect(x: 600 + camera / 2, y: 768, width: 600 - camera / 2, height: 32),
            leftCount: model.prefs.islandReadings(\.leftReadings).count,
            rightCount: model.prefs.islandReadings(\.rightReadings).count, showMetrics: true)
    }

    var body: some View {
        let left = model.prefs.islandReadings(\.leftReadings)
        let right = model.prefs.islandReadings(\.rightReadings)
        let plan = Self.geometry(for: model)
        let emptyNotch = plan.notched && left.isEmpty && right.isEmpty
        let surface = emptyNotch ? plan.trigger : plan.compactSurface
        let height = surface.height * zoom
        VStack(spacing: 0) {
            GeometryReader { proxy in
                let fitted = Self.geometry(for: model, fitting: proxy.size.width / zoom)
                let fittedSurface = emptyNotch ? fitted.trigger : fitted.compactSurface
                let width = fittedSurface.width * zoom
                // Centre the camera if there is room. Never scroll into a
                // synthetic empty wing when the two sides differ in width.
                let room = max(0, (proxy.size.width - width) / 2)
                let shift = min(room, max(-room, (plan.right - plan.left) * zoom / 2))
                ScrollView(.horizontal, showsIndicators: width > proxy.size.width) {
                    Group {
                        if emptyNotch {
                            UnevenRoundedRectangle(bottomLeadingRadius: IslandView.compactNotchRadius,
                                                   bottomTrailingRadius: IslandView.compactNotchRadius)
                                .fill(.black)
                        } else {
                            IslandWings(model: model, left: left, right: right, geometry: fitted, hasNativeButtons: true)
                        }
                    }
                    .frame(width: fittedSurface.width, height: fittedSurface.height)
                    .scaleEffect(zoom, anchor: .topLeading)
                    .frame(width: width, height: height, alignment: .topLeading)
                    .overlay {
                        HStack(spacing: 0) {
                            if !left.isEmpty {
                                IslandPreviewColumn(model: model, items: left, width: plan.left * zoom,
                                                    height: height, activeColumn: $activeColumn)
                            }
                            Spacer(minLength: 0)
                            if !right.isEmpty {
                                IslandPreviewColumn(model: model, items: right, width: plan.right * zoom,
                                                    height: height, activeColumn: $activeColumn)
                            }
                        }
                        .padding(.horizontal, plan.compactReach * zoom)
                    }
                    .offset(x: shift)
                    .frame(minWidth: proxy.size.width, alignment: .top)
                }
                .defaultScrollAnchor(.top)
                .scrollDisabled(width <= proxy.size.width)
            }
            .frame(height: max(59, height + 16)).padding(.horizontal, 12)

            SettingsPreviewHeader(title: L10n.text("Settings.island.preview"),
                                  width: emptyNotch ? plan.trigger.width : plan.compact.width, zoom: $zoom) {
                Text(model.islandInfo)
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                    .lineLimit(2).layoutPriority(-1)
            }
            .padding(.horizontal, 15).padding(.bottom, 9)
        }
        .settingsPreviewBackground()
        .onChange(of: model.panel) { _, route in
            if route == nil { activeColumn = nil }
        }
    }
}

/// Track the clicked column, not just the plugin. Both sides may show the
/// same plugin, even with different fields and different column widths.
private struct IslandPreviewColumn: View {
    let model: AppModel
    let items: [IslandContent]
    let width: CGFloat
    let height: CGFloat
    @Binding var activeColumn: PreviewReference?
    @State private var marker = PreviewReference()

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                let art = IslandWingArt(item, prefs: model.prefs, readings: model.readings, history: model.history)
                Button {
                    let route = PanelRoute.detail(item.plugin)
                    if let origin = marker.anchor(x: 0, width: width) {
                        activeColumn = marker
                        model.actions?.showPreview(route, from: origin)
                    } else { model.reveal(route) }
                } label: {
                    Color.clear.frame(width: width, height: height / CGFloat(items.count))
                        .contentShape(Rectangle())
                }
                .buttonStyle(QuietPress())
                .help(L10n.format("Settings.menu.open", L10n.format("Settings.menu.details", item.plugin.title)))
                .accessibilityLabel(L10n.format("Settings.menu.previewOpen", art.accessibilityLabel))
                .accessibilityValue(art.accessibilityValue)
            }
        }
        .background(PreviewMarker(reference: marker).allowsHitTesting(false))
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { _ in
            guard activeColumn === marker, let route = model.panel,
                  items.contains(where: { $0.plugin == route.plugin }) else { return }
            DispatchQueue.main.async {
                guard activeColumn === marker, let anchor = marker.anchor(x: 0, width: width) else { return }
                model.actions?.movePreview(route, to: anchor)
            }
        }
    }
}
