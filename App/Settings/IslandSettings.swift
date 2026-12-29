import SwiftUI
import BarSpaceCore

struct IslandSettings: View {
    let model: AppModel
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(spacing: 6) {
            let config = model.prefs.island
            ZStack(alignment: .top) {
                LinearGradient(colors: [Color(red: 0.12, green: 0.20, blue: 0.31),
                                        Color(red: 0.26, green: 0.35, blue: 0.47)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                let left = preview(config.left)
                let right = preview(config.right)
                let size = IslandGeometry(screen: CGRect(x: 0, y: 0, width: 1200, height: 800),
                    topInset: model.islandHasNotch ? 32 : 0,
                    leading: CGRect(x: 0, y: 768, width: 512, height: 32),
                    trailing: CGRect(x: 688, y: 768, width: 512, height: 32),
                    showLeft: left != nil, showRight: right != nil, showMetrics: true)
                IslandWings(model: model, left: left, right: right, geometry: size)
                    .frame(width: size.compact.width, height: size.compact.height)
                Text(model.islandInfo)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.85)).padding(.top, 46)
            }
            .frame(height: 78).clipShape(RoundedRectangle(cornerRadius: 11))
        }
        Group {
            SettingSection(L10n.text("Settings.island.collapsed"), note: L10n.text("Settings.island.collapsedNote")) {
                wing(L10n.text("Settings.island.left"), \.island.left)
                Divider()
                wing(L10n.text("Settings.island.right"), \.island.right)
            }
            SettingSection(L10n.text("Settings.island.interaction")) {
                SwitchLine(L10n.text("Settings.island.hover"), note: L10n.text("Settings.island.hoverNote"), value: model.binding(\.island.hover))
                Divider()
                SwitchLine(L10n.text("Settings.island.haptic"), value: model.binding(\.island.feedback))
                Divider()
                SwitchLine(L10n.text("Settings.island.noNotch"), note: L10n.text("Settings.island.noNotchNote"),
                           value: model.binding(\.island.allowWithoutNotch))
            }
            SettingSection(L10n.text("Settings.island.expanded"), note: L10n.text("Settings.island.expandedNote")) {
                if #available(macOS 26.0, *), model.islandHasNotch {
                    let title = L10n.text("Settings.island.fade")
                    SettingLine(title, note: L10n.text(reduceTransparency ? "Settings.island.fadeDisabled" : "Settings.island.fadeNote")) {
                        Picker(title, selection: model.binding(\.islandFadeDepth)) {
                            ForEach(Preferences.islandFadeDepthRange, id: \.self) { depth in
                                Text(L10n.format("Settings.island.fadeValue", depth)).tag(depth)
                            }
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 232)
                        .accessibilityLabel(title)
                        .disabled(reduceTransparency)
                    }
                    Divider()
                }
                ForEach(model.prefs.island.order) { id in
                    if id != model.prefs.island.order.first { Divider() }
                    HStack(spacing: 10) {
                        Image(systemName: id.symbol).foregroundStyle(id.tint).frame(width: 20)
                        Text(id.title)
                        if !model.prefs.isEnabled(id) { Text(L10n.text("Settings.disabled")).font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        let i = model.prefs.island.order.firstIndex(of: id) ?? 0
                        SmallIcon(L10n.format("Settings.moveUp", id.title), "chevron.up", size: 11, disabled: i == 0) { swap(id, -1) }
                        SmallIcon(L10n.format("Settings.moveDown", id.title), "chevron.down", size: 11,
                                  disabled: i == model.prefs.island.order.count - 1) { swap(id, 1) }
                        Toggle(L10n.format("Settings.show", id.title), isOn: model.shown(id, .island))
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                            .accessibilityLabel(L10n.format("Settings.island.show", id.title))
                    }.frame(height: 39).disabled(!model.prefs.isEnabled(id))
                }
                ForEach(PluginCatalog.all.filter { $0.kind == .action && $0.entry(at: .island) != nil }) { item in
                    Divider()
                    SwitchLine(L10n.format("Shelf.island", item.title), value: model.shown(item.id, .island))
                        .disabled(!model.prefs.isEnabled(item.id))
                }
            }
            SettingSection(L10n.text("Settings.island.alerts"), note: L10n.text("Settings.island.alertsNote")) {
                if model.prefs.isShown(.battery, at: .island) {
                    SwitchLine(L10n.text("Settings.island.power"), value: model.binding(\.island.onPowerChange))
                    Divider()
                    SwitchLine(L10n.text("Settings.island.limit"), value: model.binding(\.island.onChargeLimit))
                    Divider()
                }
                if model.prefs.isShown(.wechat, at: .island) {
                    SwitchLine(L10n.text("Settings.island.success"), value: model.binding(\.island.onCopySuccess))
                    Divider()
                    SwitchLine(L10n.text("Settings.island.failure"), value: model.binding(\.island.onCopyFailure))
                } else {
                    JumpRow(text: L10n.text("Settings.island.wechat"), symbol: PluginID.wechat.symbol) { model.page = .plugin(.wechat) }
                        .padding(.vertical, 6)
                }
            }
        }.disabled(!model.prefs.island.enabled)
    }

    private func preview(_ value: IslandContent?) -> IslandContent? {
        guard let value, model.prefs.isShown(value.plugin, at: .island), model.prefs.island.enabled else { return nil }
        return value
    }

    private func wing(_ label: String, _ key: WritableKeyPath<Preferences, IslandContent?>) -> some View {
        let value = model.prefs[keyPath: key]
        let visible = model.prefs.islandItems
        let hidden = value.map { !visible.contains($0.plugin) } ?? false
        return SettingLine(label, note: hidden ? L10n.text("Settings.island.unavailable") : nil) {
            Picker(L10n.format("Settings.itemAt", label), selection: Binding(get: { value?.plugin }, set: { selected in
                model.change { $0[keyPath: key] = selected.map { IslandContent($0) } }
            })) {
                Text(L10n.text("Settings.island.blank")).tag(PluginID?.none)
                if hidden, let value { Text(L10n.format("Settings.island.hidden", value.plugin.title)).tag(Optional(value.plugin)) }
                ForEach(visible) { id in Text(id.title).tag(Optional(id)) }
            }.labelsHidden().frame(width: 147)
            if let value {
                Picker(L10n.format("Settings.readingAt", label), selection: Binding(get: { value.field }, set: { field in
                    model.change { $0[keyPath: key] = IslandContent(value.plugin, field: field) }
                })) {
                    ForEach(value.plugin.manifest.fields) { field in Text(field.title).tag(field) }
                }.labelsHidden().frame(width: 159)
            }
        }
    }
    private func swap(_ id: PluginID, _ change: Int) {
        model.change { prefs in
            guard let i = prefs.island.order.firstIndex(of: id),
                  prefs.island.order.indices.contains(i + change) else { return }
            prefs.island.order.swapAt(i, i + change)
        }
    }
}
