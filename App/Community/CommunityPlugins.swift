import Foundation
import Observation
import BarSpaceCore

struct PluginReading: Equatable, Sendable, Identifiable {
    let id, name, text: String
}

@MainActor @Observable final class CommunityPlugins {
    private let library: PluginLibrary
    private(set) var installed: [InstalledPlugin] = []
    private(set) var readings: [String: String] = [:]
    private(set) var failures: [String: String] = [:]
    private(set) var pending = Set<String>()
    private(set) var storageFailed = false
    var message: String?
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var jobs: [String: Task<Void, Never>] = [:]

    init(directory: URL?) {
        library = PluginLibrary(directory: directory)
        do { installed = try library.load() }
        catch { storageFailed = true }
    }

    var menu: [PluginReading] {
        installed.compactMap { item in
            guard item.enabled, item.shown, let text = readings[item.id] else { return nil }
            return PluginReading(id: item.id, name: item.plugin.manifest.name, text: text)
        }
    }

    func status(_ item: InstalledPlugin) -> PluginStatus {
        guard item.enabled else { return .off }
        if let failure = failures[item.id] { return .failed(failure) }
        return .ready
    }

    func start() {
        guard !running else { return }
        running = true
        for item in installed where item.enabled { refresh(item.plugin) }
    }

    func stop() {
        running = false
        for task in jobs.values { task.cancel() }
        jobs.removeAll()
        pending.removeAll()
        readings.removeAll()
    }

    func prepare(_ folder: URL, replacing id: String?) async throws -> LocalPlugin {
        guard !storageFailed else { throw LocalPluginError.storage }
        let plugin = try await Task.detached(priority: .userInitiated) { try LocalPlugin.load(folder) }.value
        try validateChange(plugin, replacing: id)
        return plugin
    }

    private func validateChange(_ plugin: LocalPlugin, replacing id: String?) throws {
        guard running, !storageFailed else { throw LocalPluginError.storage }
        let previous = installed.first { $0.id == plugin.id }
        guard previous?.id == id, !pending.contains(plugin.id) else { throw LocalPluginError.identity }
        guard previous?.enabled != false else { throw LocalPluginError.disabled }
        guard previous != nil || installed.count < 4 else { throw LocalPluginError.capacity }
    }

    // Only called after the user confirms this exact snapshot. Commit after
    // the first valid render, retaining the old result if the candidate fails.
    func confirm(_ plugin: LocalPlugin, replacing id: String?) {
        do { try validateChange(plugin, replacing: id) }
        catch { message = error.localizedDescription; return }
        pending.insert(plugin.id)
        refresh(plugin, installing: true)
    }

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard let index = installed.firstIndex(where: { $0.id == id }), installed[index].enabled != enabled else { return }
        var next = installed
        next[index].enabled = enabled
        guard commit(next) else { return }
        cancel(id)
        if enabled { refresh(next[index].plugin) }
        onChange?()
    }

    func setShown(_ id: String, _ shown: Bool) {
        guard let index = installed.firstIndex(where: { $0.id == id }) else { return }
        var next = installed
        next[index].shown = shown
        if commit(next) { onChange?() }
    }

    func remove(_ id: String) {
        guard commit(installed.filter { $0.id != id }) else { return }
        cancel(id)
        onChange?()
    }

    private func cancel(_ id: String) {
        jobs.removeValue(forKey: id)?.cancel()
        pending.remove(id)
        readings[id] = nil
        failures[id] = nil
    }

    private func commit(_ next: [InstalledPlugin]) -> Bool {
        guard !storageFailed else { return false }
        do { try library.save(next); installed = next; return true }
        catch { message = error.localizedDescription; return false }
    }

    static func nextDelay(sample: Date, now: Date) -> TimeInterval {
        let minute = floor(sample.timeIntervalSince1970 / 60)
        guard minute == floor(now.timeIntervalSince1970 / 60) else { return 0 }
        return (minute + 1) * 60 - now.timeIntervalSince1970
    }

    func refresh(_ plugin: LocalPlugin, installing: Bool = false) {
        let id = plugin.id
        guard running, installing ? pending.contains(id) :
                (!pending.contains(id) && installed.contains { $0.enabled && $0.plugin == plugin }) else { return }
        jobs[id]?.cancel()
        jobs[id] = Task { [weak self] in
            let sample = Date()
            do {
                let result = try await PluginRenderer.render(plugin, at: sample)
                guard !Task.isCancelled, let self else { return }
                if installing {
                    var next = self.installed
                    if let index = next.firstIndex(where: { $0.id == id }) {
                        next[index] = InstalledPlugin(plugin: plugin, shown: next[index].shown)
                    } else { next.append(InstalledPlugin(plugin: plugin)) }
                    self.pending.remove(id)
                    guard self.commit(next) else { self.resumePrevious(id); return }
                }
                let changed = self.readings[id] != result
                if changed { self.readings[id] = result }
                if self.failures[id] != nil { self.failures[id] = nil }
                // Reload can change the accessible name without changing the reading.
                if changed || installing { self.onChange?() }
            } catch {
                guard !Task.isCancelled, let self else { return }
                if installing {
                    self.pending.remove(id)
                    self.message = error.localizedDescription
                    self.resumePrevious(id)
                } else {
                    self.readings[id] = nil
                    self.failures[id] = error.localizedDescription
                    self.onChange?()
                }
                return
            }
            let delay = Self.nextDelay(sample: sample, now: Date())
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            if !Task.isCancelled { self?.refresh(plugin) }
        }
    }

    private func resumePrevious(_ id: String) {
        if let item = installed.first(where: { $0.id == id && $0.enabled }) { refresh(item.plugin) }
    }
}
