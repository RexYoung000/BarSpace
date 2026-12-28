import Foundation

public enum NetworkWidth: String, Codable, CaseIterable, Sendable {
    case reserved, fitted
    public var title: String {
        switch self {
        case .reserved: L10n.text("Core.networkWidth.reserved")
        case .fitted: L10n.text("Core.networkWidth.fitted")
        }
    }
}

public struct Preferences: Codable, Equatable, Sendable {
    public var appearance = Appearance.system
    public var dock = false
    public var plugins = Dictionary(uniqueKeysWithValues: PluginID.allCases.map { ($0, PluginPreferences($0)) })
    public var order = PluginID.metrics
    public var pairs = [Pair(.cpu, .memory)]
    public var singles = Dictionary(uniqueKeysWithValues: PluginID.metrics.map { ($0, SingleStyle(id: $0)) })
    public var lines = Dictionary(uniqueKeysWithValues: PluginID.metrics.map { ($0, LineStyle(id: $0)) })
    public var gap = 3
    public var markGap = 2
    public var usagePeriod = UsagePeriod.today
    public var networkWidth: NetworkWidth = .reserved
    /// Padding above the minimum width. A zero value always fits tightly.
    public var extraWidth = 0
    public var island = IslandPreferences()
    public var wipeDuration = WipeDuration.minute
    public var awakeMode = AwakeMode.system
    /// Only an explicit zero means until stopped manually. Preserve out-of-range
    /// input to require correction in the sleep editor, never coerce it to zero.
    public var awakeMinutes = 0
    public var hasValidAwakeDuration: Bool { AwakeMode.durationRange.contains(awakeMinutes) }
    public var retention = Retention.day

    public init() {}

    /// Decode previously absent top-level controls using their initial defaults.
    /// A present but malformed value is an error, not permission to overwrite the original.
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.appearance) { appearance = try c.decode(Appearance.self, forKey: .appearance) }
        if c.contains(.dock) { dock = try c.decode(Bool.self, forKey: .dock) }
        if c.contains(.plugins) { plugins = try c.decode([PluginID: PluginPreferences].self, forKey: .plugins) }
        if c.contains(.order) { order = try c.decode([PluginID].self, forKey: .order) }
        if c.contains(.pairs) { pairs = try c.decode([Pair].self, forKey: .pairs) }
        if c.contains(.singles) { singles = try c.decode([PluginID: SingleStyle].self, forKey: .singles) }
        if c.contains(.lines) { lines = try c.decode([PluginID: LineStyle].self, forKey: .lines) }
        if c.contains(.gap) { gap = try c.decode(Int.self, forKey: .gap) }
        if c.contains(.markGap) { markGap = try c.decode(Int.self, forKey: .markGap) }
        if c.contains(.usagePeriod) { usagePeriod = try c.decode(UsagePeriod.self, forKey: .usagePeriod) }
        if c.contains(.networkWidth) { networkWidth = try c.decode(NetworkWidth.self, forKey: .networkWidth) }
        if c.contains(.extraWidth) { extraWidth = try c.decode(Int.self, forKey: .extraWidth) }
        if c.contains(.island) { island = try c.decode(IslandPreferences.self, forKey: .island) }
        if c.contains(.wipeDuration) { wipeDuration = try c.decode(WipeDuration.self, forKey: .wipeDuration) }
        if c.contains(.awakeMode) { awakeMode = try c.decode(AwakeMode.self, forKey: .awakeMode) }
        if c.contains(.awakeMinutes) { awakeMinutes = try c.decode(Int.self, forKey: .awakeMinutes) }
        if c.contains(.retention) { retention = try c.decode(Retention.self, forKey: .retention) }
        normalize()
    }

    public func isEnabled(_ id: PluginID) -> Bool { plugins[id]?.enabled == true }

    public func isOffered(_ id: PluginID, at location: Location) -> Bool {
        id.manifest.locations.contains(location)
    }

    public func isShown(_ id: PluginID, at location: Location) -> Bool {
        isEnabled(id) && isOffered(id, at: location) && plugins[id]?.locations.contains(location) == true
    }

    public func action(_ id: PluginID, at surface: PluginSurface) -> PluginAction? {
        guard isEnabled(id), let entry = id.manifest.entry(at: surface) else { return nil }
        if let gate = entry.visibility, !isShown(id, at: gate) { return nil }
        if (surface == .island || surface == .islandDrop) && !island.enabled { return nil }
        return entry.action
    }

    public func tools(at surface: PluginSurface) -> [PluginID] {
        PluginCatalog.all.compactMap { item in
            guard item.kind == .action, action(item.id, at: surface) != nil else { return nil }
            return item.id
        }
    }

    public mutating func setEnabled(_ id: PluginID, _ value: Bool) {
        plugins[id, default: .init(id)].enabled = value
    }

    public mutating func show(_ id: PluginID, at location: Location, _ value: Bool) {
        guard isOffered(id, at: location) else { return }
        if value {
            plugins[id, default: .init(id)].locations.insert(location)
        } else {
            plugins[id, default: .init(id)].locations.remove(location)
        }
    }

    public func single(_ id: PluginID) -> SingleStyle { singles[id] ?? .init(id: id) }
    public func line(_ id: PluginID) -> LineStyle { lines[id] ?? .init(id: id) }
    public func pair(for plugin: PluginID) -> Pair? { pairs.first { $0.contains(plugin) } }

    public func paired(_ id: PluginID) -> Bool {
        pair(for: id)?.members.allSatisfy { isShown($0, at: .menu) } == true
    }

    public var activeMetrics: Set<PluginID> { Set(PluginID.metrics.filter(isEnabled)) }
    public var visibleMetrics: [PluginID] { order.filter { isShown($0, at: .menu) } }
    public var overviewItems: [PluginID] { order.filter { isShown($0, at: .overview) } }
    public var islandItems: [PluginID] { island.order.filter { isShown($0, at: .island) } }

    /// Includes the hidden half of each pair. Reordering and hiding commute.
    public var blocks: [[PluginID]] {
        var used = Set<PluginID>()
        var items: [[PluginID]] = []
        for id in order where !used.contains(id) {
            let block = pair(for: id)?.members ?? [id]
            used.formUnion(block)
            items.append(block)
        }
        return items
    }
    public var menuColumns: [MenuColumn] {
        var columns: [MenuColumn] = blocks.compactMap { block in
            let visible = block.filter { isShown($0, at: .menu) }
            switch visible.count {
            case 2: return .pair(Pair(visible[0], visible[1]))
            case 1: return .single(visible[0])
            default: return nil
            }
        }
        columns += tools(at: .menu).map(MenuColumn.single)
        return columns.isEmpty ? [.fallback] : columns
    }

    public func previewingOnly(_ id: PluginID) -> Self {
        var preview = self
        preview.pairs.removeAll()
        preview.setEnabled(id, true)
        for candidate in PluginID.allCases { preview.show(candidate, at: .menu, candidate == id) }
        preview.extraWidth = 0
        return preview
    }

    public func canMove(_ id: PluginID, offset: Int) -> Bool {
        guard let i = blocks.firstIndex(where: { $0.contains(id) }) else { return false }
        return abs(offset) == 1 && blocks.indices.contains(i + offset)
    }

    public mutating func move(_ id: PluginID, offset: Int) {
        var groups = blocks
        guard canMove(id, offset: offset), let i = groups.firstIndex(where: { $0.contains(id) }) else { return }
        groups.swapAt(i, i + offset)
        order = groups.flatMap { $0 }
    }

    @discardableResult
    public mutating func pair(_ first: PluginID, _ second: PluginID) -> Bool {
        guard first != second, first.isMetric, second.isMetric, isEnabled(first), isEnabled(second),
              pair(for: first) == nil, pair(for: second) == nil else { return false }
        pairs.append(Pair(first, second))
        show(first, at: .menu, true)
        show(second, at: .menu, true)
        order = blocks.flatMap { $0 }
        return true
    }

    public mutating func unpair(_ pair: Pair) {
        pairs.removeAll { $0.id == pair.id }
    }

    public mutating func flip(_ pair: Pair) {
        guard let i = pairs.firstIndex(where: { $0.id == pair.id }) else { return }
        pairs[i].flip()
        order = blocks.flatMap { $0 }
    }

    /// Choosing a row of another pair is a swap, never a duplicate or destructive move.
    public mutating func replace(_ old: PluginID, with next: PluginID) {
        guard next.isMetric, isEnabled(next), old != next,
              let group = pairs.firstIndex(where: { $0.contains(old) }),
              let a = order.firstIndex(of: old), let b = order.firstIndex(of: next) else { return }
        if pairs[group].contains(next) {
            flip(pairs[group])
            // Selecting a hidden member explicitly offers to show it. A plain
            // "swap" button continues to preserve both visibility preferences.
            show(next, at: .menu, true)
            return
        }
        let other = pairs.firstIndex { $0.contains(next) }
        pairs[group].replace(old, with: next)
        if let other { pairs[other].replace(next, with: old) }
        order.swapAt(a, b)
        show(next, at: .menu, true)
        order = blocks.flatMap { $0 }
    }

    /// Restore display choices only. Leave enabled plugins and business settings untouched.
    public mutating func resetMenu() {
        let defaults = Self()
        order = defaults.order
        pairs = defaults.pairs
        singles = defaults.singles
        lines = defaults.lines
        gap = defaults.gap
        markGap = defaults.markGap
        networkWidth = defaults.networkWidth
        extraWidth = defaults.extraWidth
        for id in PluginID.allCases where isOffered(id, at: .menu) {
            show(id, at: .menu, defaults.isShown(id, at: .menu))
        }
    }

    public mutating func normalize() {
        gap = min(9, max(1, gap))
        markGap = min(6, max(0, markGap))
        extraWidth = min(144, max(0, extraWidth))
        var seen = Set<PluginID>()
        order = (order + PluginID.metrics).filter { $0.isMetric && seen.insert($0).inserted }
        seen.removeAll()
        pairs = pairs.filter { pair in
            guard pair.top != pair.bottom, pair.top.isMetric, pair.bottom.isMetric,
                  !seen.contains(pair.top), !seen.contains(pair.bottom) else { return false }
            seen.formUnion(pair.members)
            return true
        }
        order = blocks.flatMap { $0 }
        for id in PluginID.allCases {
            var spec = plugins[id] ?? PluginPreferences(id)
            spec.locations.formIntersection(id.manifest.locations)
            if id.manifest.entry(at: .sharing) != nil { spec.locations.insert(.sharing) }
            plugins[id] = spec
            if id.isMetric {
                singles[id, default: SingleStyle(id: id)].normalize(id)
                lines[id, default: LineStyle(id: id)].normalize(id)
            } else {
                singles.removeValue(forKey: id)
                lines.removeValue(forKey: id)
            }
        }
        island.normalize()
    }
}

/// Codable schema kept separate from app defaults for atomic write and round-trip tests.
public struct PreferencesFile: Codable, Sendable {
    public let version: Int
    public var preferences: Preferences

    public init(_ value: Preferences) {
        version = 1
        preferences = value
        preferences.normalize()
    }

    public func data() throws -> Data { try JSONEncoder().encode(self) }

    public static func decode(_ data: Data) throws -> Preferences {
        let file = try JSONDecoder().decode(Self.self, from: data)
        guard file.version == 1 else { throw CocoaError(.fileReadUnsupportedScheme) }
        return file.preferences
    }
}
