import SwiftUI
import BarSpaceCore
import BarSpaceTransfer

enum PluginFilter: String, CaseIterable, Identifiable {
    case all, active, disabled, setup
    var title: String {
        switch self {
        case .all: L10n.text("Settings.filter.all")
        case .active: L10n.text("Settings.filter.active")
        case .disabled: L10n.text("Settings.disabled")
        case .setup: L10n.text("Settings.filter.setup")
        }
    }
    var id: Self { self }
    func includes(_ state: PluginStatus) -> Bool {
        switch self {
        case .all: return true
        case .active: return state != .off
        case .disabled: return state == .off
        case .setup: return state.explanation != nil
        }
    }
}

struct PluginList: View {
    let model: AppModel
    @Binding var query: String
    @Binding var filter: PluginFilter

    private var matching: [PluginManifest] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return PluginCatalog.all.filter {
            filter.includes(model.status($0.id)) && (key.isEmpty || $0.searchText.localizedStandardContains(key))
        }
    }
    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Picker(L10n.text("Settings.filter.label"), selection: $filter) {
                    ForEach(PluginFilter.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 325)
                Spacer()
                Text(L10n.format("Settings.plugins.count", matching.count)).font(.system(size: 12)).foregroundStyle(.secondary)
            }.padding(.horizontal, 25)
            SettingsScroll {
                if matching.isEmpty {
                    ContentUnavailableView {
                        Label(L10n.text("Settings.plugins.noMatch"), systemImage: "magnifyingglass")
                    } actions: {
                        Button(L10n.text("Settings.plugins.showAll")) { query = ""; filter = .all }
                    }.frame(minHeight: 290)
                } else {
                    ForEach(PluginOrigin.allCases) { category in
                        let group = matching.filter { $0.origin == category }
                        if !group.isEmpty {
                            SettingSection(category.title) {
                                ForEach(group) { item in
                                    if item.id != group.first?.id { Divider() }
                                    PluginRow(model: model, item: item)
                                }
                            }
                        }
                    }
                    Hint(L10n.text("Settings.plugins.disableNote"))
                }
            }
        }
    }
}

private struct PluginRow: View {
    let model: AppModel
    let item: PluginManifest

    var body: some View {
        let id = item.id, state = model.status(id)
        HStack(spacing: 10) {
            Button { model.page = .plugin(id) } label: {
                HStack(spacing: 12) {
                    PluginGlyph(id: id, side: 33)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(item.title).font(.system(size: 13, weight: .medium))
                            if id == .awake && model.awake.needsStop {
                                Text(model.awake.state.label).font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(model.awake.running ? Color.accentColor : Color.orange)
                            } else if state.explanation != nil || state == .off {
                                Text(state.label).font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(state == .off ? Color.secondary : Color(nsColor: .systemOrange))
                            }
                        }
                        Text(item.subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    ForEach(item.locations) { place in
                        let on = model.prefs.isShown(id, at: place)
                        let title = on ? L10n.format("Settings.plugins.visible", place.title)
                            : L10n.format("Settings.plugins.hidden", place.title)
                        Image(systemName: place.symbol).frame(width: 16)
                            .font(.system(size: 12)).foregroundStyle(on ? Color.accentColor : Color.secondary.opacity(0.4))
                            .help(title)
                            .accessibilityLabel(title)
                    }
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary).padding(.leading, 1)
                }
                .padding(.horizontal, 5).frame(minHeight: 54)
                .contentShape(Rectangle())
            }.buttonStyle(QuietPress()).accessibilityLabel(L10n.format("Settings.plugins.settingsStatus", item.title,
                id == .awake && model.awake.needsStop ? model.awake.state.label : state.label))
                .help(state.explanation ?? L10n.format("Settings.plugins.configure", item.title))
            Divider().frame(height: 19)
            Toggle(L10n.format("Settings.plugins.enableNamed", id.title), isOn: model.enabled(id)).labelsHidden().toggleStyle(.switch)
                .controlSize(.small).accessibilityLabel(L10n.format("Settings.plugins.enableNamed", id.title))
        }.padding(.vertical, 2)
    }
}

extension BarSpaceCore.Location {
    var symbol: String {
        switch self {
        case .menu: "menubar.rectangle"
        case .overview: "square.grid.2x2"
        case .island: "rectangle.topthird.inset.filled"
        case .shortcuts: "bolt"
        case .sharing: "square.and.arrow.up"
        }
    }
}

struct PluginDetail: View {
    let model: AppModel
    let id: PluginID
    private var enabled: Bool { model.prefs.isEnabled(id) }
    private var places: [BarSpaceCore.Location] { id.manifest.locations.filter { $0 != .sharing } }

    var body: some View {
        SettingSection {
            HStack(spacing: 13) {
                PluginGlyph(id: id, side: 40)
                VStack(alignment: .leading, spacing: 4) {
                    Text(id.manifest.subtitle).font(.system(size: 13.5, weight: .medium))
                    let state = model.status(id)
                    Text((state.explanation.map { L10n.format("Settings.plugins.statusNote", state.label, $0) }) ??
                         (state == .off ? L10n.text("Settings.plugins.off") : state.label))
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Toggle(L10n.text("Settings.plugins.enable"), isOn: model.enabled(id)).toggleStyle(.switch).controlSize(.small)
                    .accessibilityLabel(L10n.format("Settings.plugins.enableNamed", id.title))
            }.padding(.vertical, 8)
        }
        if id == .network {
            SettingSection {
                SwitchLine(L10n.text("UI.usage.background"), note: L10n.text("UI.usage.backgroundNote"),
                           value: Binding(get: { model.backgroundRequested },
                                          set: { _ = model.setBackgroundUsage($0) }))
                    .disabled(!model.backgroundRequested && (!enabled || model.recoveryRequired))
                if model.backgroundStatus == .requiresApproval {
                    Button(L10n.text("UI.usage.approval")) { model.openBackgroundSettings() }
                        .padding(.bottom, 8)
                }
                Divider()
                NetworkUsageView(model: model, details: true).padding(.vertical, 8)
            }
        }
        if id == .wechat { WeChatSettings(model: model) }
        if id == .wipe { WipeSettings(model: model) }
        if id == .awake {
            if enabled {
                SettingSection(L10n.text("Awake.session"), note: L10n.text("Awake.scope")) {
                    AwakeControls(model: model).padding(.vertical, 10)
                }
                SettingSection(L10n.text("Settings.plugins.locations")) {
                    ForEach(places) { place in
                        if place != places.first { Divider() }
                        SwitchLine(place.title, value: model.shown(id, place))
                    }
                }
            } else {
                Hint(L10n.text("Awake.offDetail"), icon: "info.circle")
            }
        }
        if id == .shelf {
            SettingSection(L10n.text("Shelf.locations"), note: L10n.text("Shelf.privacy")) {
                ForEach(places) { place in
                    if place != places.first { Divider() }
                    SwitchLine(place.title, value: model.shown(id, place))
                }
            }.disabled(!enabled)
            if enabled {
                SettingSection(L10n.text("Shelf.storage")) { ShelfView(model: model).padding(.vertical, 6) }
            }
        }
        if id.isMetric {
            SettingSection(L10n.text("Settings.plugins.locations")) {
                HStack(spacing: 24) {
                    ForEach(places) { location in
                        Toggle(location.title, isOn: model.shown(id, location)).toggleStyle(.checkbox)
                    }
                }.padding(.vertical, 10).disabled(!enabled)
                Divider()
                JumpRow(text: L10n.text("Settings.plugins.menuStyle"), symbol: "menubar.rectangle",
                        detail: model.prefs.paired(id) ? L10n.text("Settings.plugins.paired") : L10n.text("Settings.plugins.standalone")) {
                    model.go(.menu, edit: id)
                }.padding(.vertical, 5)
            }
            if id == .battery {
                SettingSection(L10n.text("Settings.plugins.battery"), note: L10n.text("Settings.plugins.batteryNote")) {
                    if enabled && model.readings.battery.present {
                        ChargeLimitView(model: model).padding(.vertical, 11)
                        if !model.busyCharging, model.chargeError == nil,
                           let note = model.readings.battery.explanation(watts: model.readings[.watts]) {
                            Hint(note, icon: "info.circle").padding(.bottom, 10)
                        }
                        Divider()
                    }
                    JumpRow(text: L10n.text("Settings.plugins.openBattery"), symbol: "arrow.up.forward.square") { model.open(.battery) }
                        .padding(.vertical, 5)
                }
            }
            if enabled {
                SettingSection(L10n.text("Settings.plugins.readings")) {
                    ForEach(detailFields) { key in
                        if key != detailFields.first { Divider() }
                        SettingLine(key.title) { Text(model.readings.string(key)).monospacedDigit() }
                    }
                    Divider()
                    JumpRow(text: L10n.format("Settings.plugins.details", id.title), symbol: "chart.xyaxis.line") { model.reveal(.detail(id)) }
                        .padding(.vertical, 5)
                }
            }
        }
    }
    private var detailFields: [Field] {
        id.manifest.fields.filter { ![.hours, .minutes, .duration, .progress, .uploaded, .downloaded].contains($0) }
    }
}

struct WeChatSettings: View {
    let model: AppModel
    var body: some View {
        let service = model.sharing
        SettingSection(L10n.text("Settings.wechat.copy"), note: L10n.text("Settings.wechat.copyNote")) {
            VStack(alignment: .leading, spacing: 12) {
                step(1, L10n.text("Settings.wechat.select"))
                step(2, L10n.format("Settings.wechat.share", L10n.text("Settings.wechat.extension")))
                step(3, L10n.text("Settings.wechat.paste"))
            }.padding(.vertical, 11)
        }
        SettingSection(L10n.text("Settings.wechat.systemSharing"), note: L10n.format("Settings.wechat.extensionHelp", L10n.text("Settings.wechat.extension"))) {
            SettingLine(L10n.text("Settings.wechat.extension")) {
                Text(service.availability.title).foregroundStyle(.secondary).lineLimit(1)
                SmallIcon(L10n.text("Settings.wechat.check"), "arrow.clockwise") { service.inspectExtension(force: true) }
            }
            Divider()
            JumpRow(text: L10n.text("Settings.wechat.manage"), symbol: "square.and.arrow.up") { model.open(.sharing) }
                .padding(.vertical, 5)
            if let issue = service.issue {
                HStack {
                    Hint(issue, icon: "exclamationmark.triangle", warning: true)
                    Spacer(minLength: 8)
                    Button(L10n.text("Settings.wechat.retry")) { model.reconnectSharing() }.controlSize(.small)
                        .accessibilityLabel(L10n.text("Settings.wechat.retryStorage"))
                }.padding(.bottom, 9)
            }
        }
        SettingSection(L10n.text("Settings.wechat.copies"), note: L10n.format("Settings.wechat.copiesNote", L10n.text("App.name"))) {
            SettingLine(L10n.text("Settings.wechat.retention")) {
                Picker(L10n.text("Settings.wechat.retention"), selection: model.binding(\.retention)) {
                    ForEach(Retention.allCases) { item in Text(item.title).tag(item) }
                }.labelsHidden().frame(width: 122)
            }
            Divider()
            SettingLine(L10n.text("Settings.wechat.storage")) {
                if let data = service.summary {
                    Text(L10n.format("Settings.wechat.usage", data.count, Format.bytes(Double(data.bytes))))
                        .monospacedDigit().foregroundStyle(.secondary)
                } else {
                    Text("—").foregroundStyle(.secondary)
                }
                SmallIcon(L10n.text("Settings.wechat.refresh"), "arrow.clockwise") { service.maintain() }
            }
            if let summary = service.summary, summary.protectedCount > 0 {
                Hint(L10n.format("Settings.wechat.protected", summary.protectedCount), icon: "shield")
                    .padding(.bottom, 8)
            }
            if let summary = service.summary, summary.unconfirmedCount > 0 {
                Hint(L10n.format("Settings.wechat.unconfirmed", summary.unconfirmedCount),
                     icon: "exclamationmark.circle", warning: true).padding(.bottom, 8)
            }
        }
        SettingSection(L10n.text("Settings.wechat.feedback")) {
            SwitchLine(L10n.text("Settings.wechat.showResults"), value: model.shown(.wechat, .island))
            if model.prefs.isShown(.wechat, at: .island) {
                Divider()
                SwitchLine(L10n.text("Settings.wechat.success"), value: model.binding(\.island.onCopySuccess))
                Divider()
                SwitchLine(L10n.text("Settings.wechat.failure"), value: model.binding(\.island.onCopyFailure))
            }
        }.disabled(!model.prefs.isEnabled(.wechat))
    }

    private func step(_ i: Int, _ title: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text("\(i)").font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary).frame(width: 19, height: 19)
                .background(.primary.opacity(0.065), in: Circle())
            Text(title).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct WipeSettings: View {
    let model: AppModel
    var body: some View {
        let access = model.permissions
        SettingSection(L10n.text("Settings.wipe.duration"), note: L10n.text("Settings.wipe.durationNote")) {
            SettingLine(L10n.text("Settings.wipe.defaultDuration")) {
                Picker(L10n.text("Settings.wipe.defaultDuration"), selection: model.binding(\.wipeDuration)) {
                    ForEach(WipeDuration.allCases) { d in Text(d.title).tag(d) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 228)
            }
            Divider()
            SettingLine(L10n.text("Settings.plugins.locations")) {
                ForEach(PluginID.wipe.manifest.locations) { place in
                    Toggle(place.title, isOn: model.shown(.wipe, place)).toggleStyle(.checkbox)
                }
            }
            Divider()
            JumpRow(text: L10n.text("Settings.wipe.choose"), symbol: "sparkles") { model.reveal(.detail(.wipe)) }
                .padding(.vertical, 5)
        }.disabled(!model.prefs.isEnabled(.wipe))
        SettingSection(L10n.text("Settings.wipe.permissions"), note: L10n.text("Settings.wipe.permissionNote")) {
            if model.prefs.isEnabled(.wipe) {
                PermissionAppRow()
                Divider()
                permission(L10n.text("Settings.wipe.accessibility"), permitted: access.accessibility, link: .accessibility)
                Divider()
                permission(L10n.text("Settings.wipe.input"), permitted: access.input, link: .inputMonitoring)
                Divider()
                SettingLine(access.explanation) {
                    Button(L10n.text("Settings.wipe.recheck")) { model.checkWipePermissions() }
                }
                if let text = model.wipeMessage {
                    Hint(text, icon: "exclamationmark.triangle", warning: true).padding(.bottom, 9)
                }
            } else {
                Hint(L10n.text("Settings.wipe.off")).padding(.vertical, 9)
            }
        }
    }

    private func permission(_ title: String, permitted: Bool, link: SettingsLink) -> some View {
        SettingLine(title) {
            Label(permitted ? L10n.text("Settings.wipe.allowed") : L10n.text("Settings.wipe.denied"), systemImage: permitted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(permitted ? Color.green : .secondary).font(.system(size: 12))
            Button(L10n.text("Settings.wipe.settings")) { model.open(link) }.accessibilityLabel(L10n.format("Settings.wipe.manage", title))
        }
    }
}
