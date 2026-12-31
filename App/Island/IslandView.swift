import SwiftUI
import BarSpaceCore

enum IslandPhase: Equatable {
    case resting, open, pinned, notice(IslandNotice), screenshot
    var isOpen: Bool { self == .open || self == .pinned }
}

/// The drawing window stays passive. Only the live, interactive rows have
/// separate native buttons. Previews and menu avoidance keep the spoken values.
struct IslandWings: View {
    let model: AppModel
    let left: [IslandContent]
    let right: [IslandContent]
    let geometry: IslandGeometry
    var hasNativeButtons = false

    var body: some View {
        HStack(spacing: 0) {
            side(left, width: geometry.left)
            if geometry.notched {
                Color.clear.frame(width: geometry.exclusion.width)
            } else {
                Capsule().fill(.white.opacity(0.65)).frame(width: 22, height: 3)
                    .frame(width: geometry.exclusion.width)
            }
            side(right, width: geometry.right)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, geometry.compactReach)
        .background(.black, in: IslandOutline(reach: geometry.compactReach, bottomRadius: 11))
        .environment(\.colorScheme, .dark)
        .allowsHitTesting(false)
        .accessibilityHidden(hasNativeButtons)
    }

    private func side(_ items: [IslandContent], width: CGFloat) -> some View {
        Group {
            if items.count >= 2 {
                VStack(alignment: .leading, spacing: geometry.compact.height >= 30 ? 2 : 0) {
                    reading(items[0], width: width, paired: true)
                    reading(items[1], width: width, paired: true)
                }
                .padding(.horizontal, 4)
            } else if let item = items.first {
                reading(item, width: width, paired: false)
            } else {
                Color.clear
            }
        }
        .frame(width: width).clipped()
    }

    private func reading(_ item: IslandContent, width: CGFloat, paired: Bool) -> some View {
        let art = IslandWingArt(item, prefs: model.prefs, readings: model.readings, history: model.history)
        let minimum: CGFloat = item.unit == .full ? 0.5 : (paired || width > 32 ? 0.85 : 0.57)
        return Group {
            if let value = art.value {
                if paired {
                    HStack(spacing: 3) {
                        mark(art.graphic, in: .row)
                        number(value, size: 10)
                            .frame(minWidth: 28, alignment: .trailing)
                    }
                    .frame(height: 12)
                } else if geometry.notched {
                    stacked(art.graphic, value: value, width: width)
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 3) {
                            mark(art.graphic, in: .horizontal)
                            number(value, size: 11)
                        }
                        .padding(.horizontal, 3).fixedSize()
                        stacked(art.graphic, value: value, width: width)
                    }.frame(width: width)
                }
            } else {
                mark(art.graphic, in: paired ? .row : .standalone)
                    .frame(height: paired ? 12 : 20)
            }
        }
        .minimumScaleFactor(minimum)
        .foregroundStyle(item.plugin.tint)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(art.accessibilityLabel)
        .accessibilityValue(art.accessibilityValue)
    }

    private func number(_ value: String, size: CGFloat) -> some View {
        Text(value)
            .font(.system(size: size, weight: .semibold, design: .rounded))
            .foregroundStyle(.white).monospacedDigit().lineLimit(1)
    }

    private func stacked(_ graphic: IslandWingArt.Graphic, value: String, width: CGFloat) -> some View {
        VStack(spacing: 1) {
            mark(graphic, in: .stacked)
            number(value, size: 9.5)
        }
        .padding(.horizontal, 2).frame(width: width)
    }

    private enum MarkLayout { case row, horizontal, stacked, standalone }

    @ViewBuilder private func mark(_ graphic: IslandWingArt.Graphic, in layout: MarkLayout) -> some View {
        switch graphic {
        case .symbol(let name):
            let points: CGFloat = layout == .standalone ? 15 : layout == .horizontal ? 10 : 9
            Image(systemName: name)
                .font(.system(size: points, weight: layout == .horizontal ? .medium : .semibold))
                .frame(width: layout == .row ? 13 : nil, height: layout == .stacked ? 11 : nil)
        case .text(let text):
            Text(text).font(.system(size: layout == .row ? 8 : 9.5, weight: .semibold))
                .lineLimit(1).fixedSize()
        case .drawing(let image):
            let size: CGFloat = switch layout {
            case .row: 12
            case .horizontal: 18
            case .stacked: min(18, geometry.compact.height - 14)
            case .standalone: 20
            }
            Image(nsImage: image).renderingMode(.template).resizable().interpolation(.high)
                .frame(width: size * image.size.width / image.size.height, height: size)
        case .hidden:
            EmptyView()
        }
    }
}

@MainActor @Observable final class IslandPresentation {
    var geometry: IslandGeometry?
    var phase = IslandPhase.resting
    var left: [IslandContent] = []
    var right: [IslandContent] = []
    var savedThumbnail: CGImage?
    var savedID: UUID?
    var visible = false
    var dropActive = false
    var shelfGroup: ShelfGroup?
    var acceptsNotice: Bool { !dropActive && !phase.isOpen }
    func panelFrame(for model: AppModel) -> CGRect? {
        guard let plan = geometry else { return nil }
        if dropActive && !phase.isOpen {
            let height = plan.headerHeight + 60
            return CGRect(x: plan.expanded.minX, y: plan.expanded.maxY - height,
                          width: plan.expanded.width, height: height)
        }
        switch phase {
        case .resting: return plan.trigger
        case .open, .pinned: return plan.expandedFrame(shelf: IslandShelfLayout(model, selection: shelfGroup))
        case .notice, .screenshot: return plan.message
        }
    }

    func beginFileOffer() {
        // Replacing a short-lived notice must not leave its expiry attached to the drop.
        if !phase.isOpen {
            phase = .resting
            savedThumbnail = nil
            savedID = nil
        }
        dropActive = true
    }
    @ObservationIgnored var pinShelf: (() -> Void)?
    @ObservationIgnored var resizeShelf: (() -> Void)?
    @ObservationIgnored var trigger: (() -> Void)?
    @ObservationIgnored var dismiss: (() -> Void)?
    @ObservationIgnored var jump: ((PanelRoute) -> Void)?
    @ObservationIgnored private(set) var wingAnchor: CGRect?

    func openReading(_ id: PluginID, column: CGRect) {
        wingAnchor = column
        defer { wingAnchor = nil }
        jump?(.detail(id))
    }
}

extension IslandGeometry {
    func expandedFrame(shelf: IslandShelfLayout) -> CGRect {
        var frame = expandedSurface
        frame.origin.y -= shelf.height
        frame.size.height += shelf.height
        return frame
    }
}

/// Leave the full camera mask clear even when the localized name is wide.
struct IslandHeaderTitle: View {
    let name: String
    let geometry: IslandGeometry

    var body: some View {
        let label = Label(name, systemImage: "rectangle.grid.1x2.fill")
        Group {
            if geometry.notched {
                let space = geometry.exclusion.minX - geometry.expanded.minX
                    - IslandHeaderTitle.inset - CameraShade.overscan
                ViewThatFits(in: .horizontal) {
                    label.fixedSize()
                    Text(name).lineLimit(1).minimumScaleFactor(0.75)
                }
                .padding(.horizontal, 4)
                .frame(maxWidth: max(0, space), alignment: .leading)
            } else {
                label.padding(.horizontal, 4)
            }
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.white.opacity(0.83))
        .frame(minHeight: 23)
    }

    static let inset: CGFloat = 13
}

enum IslandMetricLayout {
    static let rowHeight: CGFloat = 86
    static let cardHeight: CGFloat = 68
    static let topInset = (rowHeight - cardHeight) / 2
}

struct IslandView: View {
    static let compactNotchRadius: CGFloat = 12
    static var expandLabel: String { L10n.format("UI.island.expand", L10n.text("App.name")) }

    let model: AppModel
    let state: IslandPresentation
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if let geometry = state.geometry {
            let expanded = state.phase.isOpen
            let contentOffset: CGFloat = state.visible ? 0 : -5
            let radius: CGFloat = expanded ? 22 : geometry.notched ? Self.compactNotchRadius : 10
            let shape = UnevenRoundedRectangle(bottomLeadingRadius: radius, bottomTrailingRadius: radius,
                                                style: .continuous)
            ZStack(alignment: .top) {
                if #available(macOS 26.0, *), expanded, geometry.notched {
                    NotchedIslandSurface(geometry: geometry, opacity: model.prefs.islandOpacity,
                                         frost: model.prefs.islandFrost, solid: reduceTransparency,
                                         fadeDepth: model.prefs.islandFadeDepth, contentOffset: contentOffset)
                } else if #available(macOS 26.0, *), expanded, !reduceTransparency {
                    if model.prefs.islandFrost > 0 {
                        FrostBackground(outline: .island(reach: 0), strength: model.prefs.islandFrost)
                            .allowsHitTesting(false)
                    }
                    shape.islandGlass(opacity: model.prefs.islandOpacity)
                } else {
                    shape.fill(.black)
                }
                if state.dropActive {
                    Label(L10n.text("Shelf.release"), systemImage: "tray.and.arrow.down.fill")
                        .padding(.top, geometry.headerHeight)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .foregroundStyle(.mint)
                } else if expanded {
                    let shelf = IslandShelfLayout(model, selection: state.shelfGroup)
                    VStack(spacing: 0) {
                        controls(geometry)
                        if !model.prefs.islandItems.isEmpty { metrics.frame(height: IslandMetricLayout.rowHeight) }
                        if shelf.enabled {
                            ShelfView(model: model, island: state)
                        } else {
                            IslandShortcuts(model: model, state: state)
                        }
                    }
                    .frame(width: geometry.expanded.width)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: shelf.height) {
                        // Resize outside SwiftUI's update, using the latest store and presentation.
                        Task { @MainActor in state.resizeShelf?() }
                    }
                    .opacity(state.visible ? 1 : 0)
                    .offset(y: contentOffset)
                } else if state.phase == .screenshot {
                    Button { state.dismiss?() } label: {
                        HStack(spacing: 9) {
                            if let image = state.savedThumbnail, let id = state.savedID,
                               model.shelf.items.contains(where: { $0.id == id && $0.isPinned }) {
                                Image(decorative: image, scale: 1).resizable().scaledToFit()
                                    .frame(width: 36, height: 28).clipShape(RoundedRectangle(cornerRadius: 4))
                            } else {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.mint)
                            }
                            Text(L10n.text("Shelf.screenshot.saved")).font(.system(size: 13.5, weight: .medium))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.text("Shelf.screenshot.saved"))
                    .padding(.top, geometry.notched ? geometry.headerHeight : 0)
                    .padding(.bottom, 4)
                } else if case .notice(let info) = state.phase {
                    Button { state.dismiss?() } label: {
                        HStack(spacing: 9) {
                            Image(systemName: info.symbol)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(info == .copyFailed ? .orange : .mint)
                            Text(info.title).font(.system(size: 13.5, weight: .medium)).monospacedDigit()
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .padding(.top, geometry.notched ? geometry.headerHeight : 0)
                        .padding(.bottom, 4)
                } else {
                    Button { state.trigger?() } label: {
                        HStack(spacing: 0) {
                            if geometry.notched {
                                Color.clear.frame(width: geometry.exclusion.width)
                            } else {
                                Capsule().fill(.white.opacity(0.65)).frame(width: 22, height: 3)
                                    .frame(width: geometry.exclusion.width)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel(Self.expandLabel)
                }
            }
            .foregroundStyle(.white).environment(\.colorScheme, .dark)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .clipped()
        }
    }

    private func controls(_ geometry: IslandGeometry) -> some View {
        HStack(spacing: 0) {
            Button { state.trigger?() } label: {
                IslandHeaderTitle(name: L10n.text("App.name"), geometry: geometry)
            }.buttonStyle(QuietPress()).accessibilityLabel(L10n.format("UI.island.togglePin", L10n.text("App.name")))
            Spacer()
            HStack(spacing: 2) {
                SmallIcon(state.phase == .pinned ? L10n.text("UI.island.unpin") : L10n.text("UI.island.pin"),
                          state.phase == .pinned ? "pin.fill" : "pin", size: 11) { state.trigger?() }
                SmallIcon(L10n.text("UI.island.collapse"), "xmark", size: 11) { state.dismiss?() }
            }.foregroundStyle(.white.opacity(0.78))
        }
        .padding(.horizontal, IslandHeaderTitle.inset)
        .frame(height: geometry.headerHeight)
    }

    private var metrics: some View {
        HStack(spacing: 4) {
            ForEach(model.prefs.islandItems) { id in
                Button { state.jump?(.detail(id)) } label: {
                    VStack(spacing: 5) {
                        HStack(spacing: 4) {
                            Image(systemName: id.symbol).foregroundStyle(id.tint)
                                .font(.system(size: 10.5, weight: .medium))
                            Text(id == .disk ? L10n.text("UI.island.free") : id.title).font(.system(size: 10.5)).lineLimit(1)
                                .foregroundStyle(.white.opacity(0.76))
                        }
                        let field: Field = id == .disk ? .diskFree : id.primary
                        Text((id == .network ? "↓" : "") + model.readings.string(field, mode: .compact))
                            .font(.system(size: 16, weight: .semibold, design: .rounded)).monospacedDigit()
                            .lineLimit(1).minimumScaleFactor(0.65)
                        if id == .network {
                            Text("↑" + model.readings.string(.upload, mode: .compact))
                                .font(.system(size: 10.5, weight: .medium, design: .rounded)).monospacedDigit()
                                .foregroundStyle(.white.opacity(0.65)).frame(height: 12)
                        } else {
                            FillMeter(fraction: model.readings.fraction(id == .disk ? .diskRemaining : id.primary), tint: id.tint)
                                .frame(maxWidth: 48).frame(height: 12)
                        }
                    }.frame(maxWidth: .infinity, minHeight: IslandMetricLayout.cardHeight)
                        .padding(.horizontal, 1)
                        .background(Color.white.opacity(0.068), in: RoundedRectangle(cornerRadius: 10))
                        .contentShape(Rectangle())
                }.buttonStyle(QuietPress())
                    .accessibilityLabel(L10n.format("UI.island.details", id.title))
                    .accessibilityValue(id.islandReading(model.readings))
            }
        }.padding(.horizontal, 13)
    }
}

extension PluginID {
    func islandReading(_ readings: Readings) -> String {
        if self != .network { return readings.string(self == .disk ? .diskFree : primary) }
        return [Field.download, .upload].map { $0.title + " " + readings.string($0) }
            .joined(separator: L10n.text("UI.accessibility.itemSeparator"))
    }
}

struct IslandShortcuts: View {
    let model: AppModel
    let state: IslandPresentation
    var capture: (() -> Void)?

    var body: some View {
        HStack(spacing: 4) {
            if let capture {
                tool(L10n.text(model.shelf.recording == nil ? "Shelf.title" : "Shelf.capture"),
                     symbol: model.shelf.recording == nil ? "clipboard" : "plus.circle.fill", action: capture)
                    .help(L10n.text(model.shelf.recording == nil ? "Shelf.remember" : "Shelf.drag"))
                if let recording = model.shelf.recording {
                    SmallIcon(L10n.text(recording ? "Shelf.pause" : "Shelf.resume"),
                              recording ? "pause.circle" : "play.circle", size: 14) {
                        guard model.prefs.action(.shelf, at: .island) == .shelf else { return }
                        state.pinShelf?()
                        model.shelf.chooseRecording(!recording)
                    }
                    .foregroundStyle(recording ? Color.mint : Color.secondary)
                }
            }
            if model.prefs.action(.wipe, at: .island) == .chooseDuration {
                tool(L10n.text("UI.island.wipe"), symbol: PluginID.wipe.symbol) {
                    guard model.prefs.action(.wipe, at: .island) == .chooseDuration else { return }
                    state.jump?(.detail(.wipe))
                }
                .accessibilityLabel(L10n.text("UI.island.chooseDuration"))
                .help(L10n.text("UI.island.chooseDuration"))
            }
            if model.prefs.action(.awake, at: .island) == .keepAwake {
                let running = model.awake.running
                let retry = model.awake.state == .releasing
                let hint = model.awakeActionHint
                tool(retry ? L10n.text("Awake.retryStop") :
                        (running ? L10n.text("Awake.stopShort") : L10n.text("Awake.short")),
                     symbol: running ? "stop.circle.fill" : model.awake.state.symbol) {
                    guard model.prefs.action(.awake, at: .island) == .keepAwake else { return }
                    model.openTool(.awake, at: .island)
                    if model.awake.issue != nil { state.jump?(.detail(.awake)) }
                }
                .foregroundStyle(retry ? Color.orange : (running ? Color.mint : Color.white.opacity(0.86)))
                .disabled(model.awake.requestingDisplaySleep && !model.awake.needsStop)
                .accessibilityLabel(hint).help(hint)
            }
            Spacer(minLength: 0)
            SmallIcon(L10n.text("UI.island.settings"), "gearshape", size: 13) { model.go(.island) }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white.opacity(0.86))
        .padding(.horizontal, 13)
        .frame(height: 46)
    }

    private func tool(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).accessibilityHidden(true)
                Text(title).lineLimit(1).allowsTightening(true).minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 5).frame(height: 28)
        }.buttonStyle(QuietPress())
    }
}
