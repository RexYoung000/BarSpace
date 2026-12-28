import SwiftUI
import BarSpaceCore
import ServiceManagement

struct GeneralSettings: View {
    let model: AppModel
    var body: some View {
        SettingSection(L10n.text("Settings.general.startup")) {
            SwitchLine(L10n.text("Settings.general.login"), note: loginNote, value: Binding(
                get: { model.login == .enabled || model.login == .requiresApproval },
                set: model.setLogin))
            if model.login == .requiresApproval {
                JumpRow(text: L10n.text("Settings.general.loginItems"), symbol: "arrow.up.forward.square") { SMAppService.openSystemSettingsLoginItems() }
                    .padding(.bottom, 6)
            }
            Divider()
            SwitchLine(L10n.format("Settings.general.dock", L10n.text("App.name")),
                       note: L10n.text("Settings.general.dockNote"), value: model.binding(\.dock))
            Divider()
            SettingLine(L10n.text("Settings.general.appearance")) {
                Picker(L10n.text("Settings.general.appearance"), selection: model.binding(\.appearance)) {
                    ForEach(Appearance.allCases) { item in Text(item.title).tag(item) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 244)
            }
        }
        SettingSection(L10n.text("Settings.general.links")) {
            JumpRow(text: L10n.text("Settings.overview"), symbol: "square.grid.2x2", detail: L10n.format("Settings.general.itemCount", model.prefs.overviewItems.count)) {
                model.reveal(.overview)
            }.padding(.vertical, 6)
            Divider()
            JumpRow(text: L10n.text("Settings.general.menuDisplay"), symbol: "menubar.rectangle", detail: L10n.text("Settings.general.menuLayout")) {
                model.page = .menu
            }.padding(.vertical, 6)
            ForEach(PluginCatalog.all.filter { $0.entry(at: .generalSettings)?.action == .settings }) { item in
                Divider()
                JumpRow(text: item.title, symbol: item.symbol, detail: detail(item.id)) {
                    model.page = .plugin(item.id)
                }.padding(.vertical, 6)
            }
        }
        Hint(L10n.text("Settings.general.menuHelp"),
             icon: "cursorarrow.click")
    }
    private func detail(_ id: PluginID) -> String? {
        guard model.prefs.isEnabled(id) else { return L10n.text("Settings.disabled") }
        switch id {
        case .wechat: return L10n.text("Settings.general.sharing")
        case .wipe: return model.prefs.wipeDuration.title
        case .shelf: return model.shelf.countLabel
        case .awake: return model.awake.state.label
        default: return nil
        }
    }

    private var loginNote: String? {
        switch model.login {
        case .requiresApproval: L10n.format("Settings.general.loginApproval", L10n.text("App.name"))
        case .notFound: L10n.text("Settings.general.loginUnavailable")
        default: nil
        }
    }
}

struct AboutSettings: View {
    static let github = URL(string: "https://github.com/ssdiwu")!
    static let rednote = URL(string: "https://www.xiaohongshu.com/user/profile/5f82b0c7000000000101fd4b")!

    let updates: SoftwareUpdates
    var body: some View {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        VStack(spacing: 6) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 83, height: 83)
            Text(L10n.text("Settings.about.heading")).font(.system(size: 20, weight: .semibold))
            Text(L10n.format("Settings.about.version", version, build)).font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Text(L10n.text("Settings.about.author")).foregroundStyle(.secondary)
                Divider().frame(height: 12)
                authorLink(L10n.text("Settings.about.github"), to: Self.github)
                authorLink(L10n.text("Settings.about.rednote"), to: Self.rednote)
            }
            .font(.system(size: 13))
            .padding(.top, 6)
        }.frame(maxWidth: .infinity).padding(.bottom, 4)
        if updates.enabled {
            SettingSection(L10n.text("Settings.update.title")) {
                SettingLine(L10n.text("Settings.update.last"),
                            note: updates.lastCheck?.formatted(date: .abbreviated, time: .shortened)
                                ?? L10n.text("Settings.update.never")) {
                    Button(updates.actionTitle) { updates.check() }
                        .accessibilityIdentifier("BarSpace.CheckForUpdates")
                }
                Divider()
                SwitchLine(L10n.text("Settings.update.auto"), note: L10n.text("Settings.update.note"),
                           value: Binding(get: { updates.automatic }, set: updates.setAutomatic))
            }
        } else if let failure = updates.failure {
            SettingSection(L10n.text("Settings.update.title")) { Hint(failure) }
        }
    }

    private func authorLink(_ title: String, to url: URL) -> some View {
        Link(destination: url) {
            HStack(spacing: 3) {
                Text(title)
                Image(systemName: "arrow.up.right").font(.caption2).accessibilityHidden(true)
            }
            .frame(minHeight: 22)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(L10n.format("Settings.about.profile", title))
        .help(url.absoluteString)
    }
}
