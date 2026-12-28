import SwiftUI
import BarSpaceCore

struct PluginCandidate: Identifiable {
    let plugin: LocalPlugin
    let folder: URL
    let replacing: String?
    var id: String { plugin.id }
}

struct PluginConfirmation: View {
    let candidate: PluginCandidate
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let info = candidate.plugin.manifest
        VStack(alignment: .leading, spacing: 16) {
            Label(L10n.text("Community.review"), systemImage: "puzzlepiece.extension")
                .font(.headline).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: info.name).font(.title2.bold())
                Text(verbatim: info.author + "  ·  " + info.version).font(.body)
                Text(verbatim: info.id).font(.system(.caption, design: .monospaced))
                Text(verbatim: candidate.folder.path).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            }
            Divider()
            Label(L10n.text("Community.scope"), systemImage: "menubar.rectangle")
            Label(L10n.text("Community.restricted"), systemImage: "lock.shield")
                .fixedSize(horizontal: false, vertical: true)
            Text(L10n.text("Community.trust")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L10n.text("Settings.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(candidate.replacing == nil ? L10n.text("Community.install") : L10n.text("Community.reload")) {
                    confirm()
                    dismiss()
                }.buttonStyle(.borderedProminent)
            }
        }.padding(24).frame(width: 410).fixedSize(horizontal: false, vertical: true)
    }
}

struct CommunityPluginRow: View {
    let store: CommunityPlugins
    let item: InstalledPlugin
    let reload: () -> Void
    @State private var removing = false
    var body: some View {
        let info = item.plugin.manifest
        let id = item.id
        let busy = store.pending.contains(id)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "puzzlepiece.extension.fill").font(.system(size: 17)).foregroundStyle(.white)
                    .frame(width: 33, height: 33).background(.indigo.gradient, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: info.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Text(verbatim: info.author + "  ·  " + info.version)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }.help(id)
                Spacer(minLength: 0)
                if busy {
                    ProgressView().controlSize(.small).accessibilityLabel(L10n.text("Community.checking"))
                } else if let text = store.readings[id] {
                    Text(verbatim: text).font(.system(size: 12, weight: .medium).monospacedDigit()).lineLimit(1)
                } else if !item.enabled {
                    Text(L10n.text("Settings.disabled")).font(.caption).foregroundStyle(.secondary)
                }
                Toggle(L10n.text("Community.menu"), isOn: Binding(get: { item.shown }, set: { store.setShown(id, $0) }))
                    .toggleStyle(.checkbox).disabled(!item.enabled).fixedSize()
                    .accessibilityLabel(L10n.format("Community.showNamed", info.name))
                Button(action: reload) { Image(systemName: "arrow.clockwise") }
                    .disabled(!item.enabled || busy).help(L10n.text("Community.reloadFolder"))
                    .accessibilityLabel(L10n.format("Community.reloadNamed", info.name))
                Button { removing = true } label: { Image(systemName: "trash") }
                    .help(L10n.text("Community.remove")).accessibilityLabel(L10n.format("Community.removeNamed", info.name))
                Divider().frame(height: 19)
                Toggle(L10n.format("Settings.plugins.enableNamed", info.name),
                       isOn: Binding(get: { item.enabled }, set: { store.setEnabled(id, $0) }))
                    .labelsHidden().toggleStyle(.switch).accessibilityLabel(L10n.format("Settings.plugins.enableNamed", info.name))
            }.controlSize(.small).frame(minHeight: 54)
            if let error = store.failures[id] {
                HStack {
                    Hint(error, icon: "exclamationmark.triangle", warning: true)
                    Button(L10n.text("Community.retry")) { store.refresh(item.plugin) }.disabled(busy)
                }.padding(.bottom, 6)
            }
        }.padding(.horizontal, 5)
        .alert(L10n.format("Community.removeNamed", info.name), isPresented: $removing) {
            Button(L10n.text("Settings.cancel"), role: .cancel) {}
            Button(L10n.text("Community.remove"), role: .destructive) { store.remove(id) }
        } message: { Text(L10n.text("Community.keepSource")) }
    }
}
