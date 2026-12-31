import Foundation
import Testing
@testable import BarSpaceCore

@Suite("灵动岛收起时的逐行显示")
struct IslandVisibilityTests {
    private func fields(_ data: Data) throws -> [String: Any] {
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(root["preferences"] as? [String: Any])
    }

    private func file(_ fields: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "preferences": fields])
    }

    @Test func allVisibilityCombinationsAreIndependentAndCompact() throws {
        var original = Preferences()
        let upload = IslandContent(.network, field: .upload, mark: .words, unit: .full)
        let download = IslandContent(.network, field: .download)
        original.leftReadings = [upload, download]
        original.rightReadings = [upload, .init(.battery, mark: .power, iconOnly: true)]
        let slots = ["left", "leftExtra", "right", "rightExtra"]
        let legacy = try PreferencesFile(original).data()
        let oldFields = try fields(legacy)
        #expect(oldFields["hiddenIslandRows"] == nil)
        #expect(try PreferencesFile.decode(legacy) == original)

        for mask in 0..<16 {
            var p = original
            p.leftReadings[0].isHidden = mask & 1 != 0
            p.leftReadings[1].isHidden = mask & 2 != 0
            p.rightReadings[0].isHidden = mask & 4 != 0
            p.rightReadings[1].isHidden = mask & 8 != 0
            let saved = try PreferencesFile(p).data()
            let restored = try PreferencesFile.decode(saved)
            #expect(restored == p)
            #expect(restored.islandReadings(\.leftReadings) == p.leftReadings.filter { !$0.isHidden })
            #expect(restored.islandReadings(\.rightReadings) == p.rightReadings.filter { !$0.isHidden })
            #expect(restored.menuColumns == original.menuColumns)
            #expect(restored.islandItems == original.islandItems)
            #expect(restored.activeMetrics == original.activeMetrics)
            let encoded = try fields(saved)
            let hidden = encoded["hiddenIslandRows"] as? [String: [String: String]] ?? [:]
            let rows = p.leftReadings + p.rightReadings
            #expect(hidden.count == mask.nonzeroBitCount)
            for (slot, row) in zip(slots, rows) {
                let identity = ["plugin": row.plugin.rawValue, "field": row.field.rawValue]
                #expect(hidden[slot] == (row.isHidden ? identity : nil))
            }
            for key in ["island", "leftExtra", "rightExtra", "islandStyles"] {
                // Compare JSON values including Booleans, without relying on
                // platform-specific Foundation collection bridging.
                let old = try #require(oldFields[key])
                let new = try #require(encoded[key])
                let before = try JSONSerialization.data(withJSONObject: old, options: [.sortedKeys])
                let after = try JSONSerialization.data(withJSONObject: new, options: [.sortedKeys])
                #expect(before == after)
            }
        }
    }

    @Test func movesAndRemovalCarryTheWholeRowEvenWhileDisabled() throws {
        let up = IslandContent(.network, field: .upload, mark: .words, unit: .full, isHidden: true)
        let down = IslandContent(.network, field: .download, unit: .full)
        let power = IslandContent(.battery, mark: .power, iconOnly: true, isHidden: true)
        var p = Preferences()
        p.leftReadings = [up, down]
        p.rightReadings = [power]
        p.setEnabled(.network, false)
        p.leftReadings.swapAt(0, 1)
        (p.leftReadings, p.rightReadings) = (p.rightReadings, p.leftReadings)
        p = try PreferencesFile.decode(PreferencesFile(p).data())
        #expect(p.leftReadings == [power] && p.rightReadings == [down, up])
        #expect(p.islandReadings(\.leftReadings).isEmpty && p.islandReadings(\.rightReadings).isEmpty)
        p.setEnabled(.network, true)
        #expect(p.islandReadings(\.rightReadings) == [down])
        p.rightReadings.removeFirst()
        let saved = try PreferencesFile(p).data()
        p = try PreferencesFile.decode(saved)
        #expect(p.rightReadings == [up] && p.islandReadings(\.rightReadings).isEmpty)
        p.leftReadings.removeAll()
        p.rightReadings[0].isHidden = false
        let shown = try PreferencesFile(p).data(preserving: saved)
        #expect(try fields(shown)["hiddenIslandRows"] == nil)
        let restored = try PreferencesFile.decode(shown)
        #expect(restored.leftReadings.isEmpty)
        #expect(restored.islandReadings(\.rightReadings) == [.init(.network, field: .upload, mark: .words, unit: .full)])
    }

    @Test func staleKeysFromOlderWriterNeverHideReplacementRows() throws {
        var p = Preferences()
        p.leftReadings = [.init(.network, field: .upload, isHidden: true), .init(.cpu, isHidden: true)]
        p.rightReadings = [.init(.battery, isHidden: true), .init(.network, field: .download, isHidden: true)]
        var payload = try fields(PreferencesFile(p).data())
        #expect(payload["islandStyles"] == nil)
        var island = try #require(payload["island"] as? [String: Any])
        island["left"] = ["plugin": "network", "field": "download"]
        island["right"] = ["plugin": "network", "field": "upload"]
        payload["island"] = island
        payload.removeValue(forKey: "leftExtra")
        payload["futureOption"] = ["flag": true]
        let edited = try file(payload)
        let loaded = try PreferencesFile.decode(edited)
        #expect(loaded.leftReadings == [.init(.network, field: .download)])
        #expect(loaded.rightReadings == [.init(.network, field: .upload), .init(.network, field: .download, isHidden: true)])
        let rewritten = try fields(PreferencesFile(loaded).data(preserving: edited))
        let hidden = try #require(rewritten["hiddenIslandRows"] as? [String: Any])
        #expect(Set(hidden.keys) == ["rightExtra"])
        #expect(rewritten["futureOption"] as? [String: Bool] == ["flag": true])
    }

    @Test func hidingBothDoesNotPromoteOrEraseLegacyThird() throws {
        var p = Preferences()
        p.leftReadings = [.init(.cpu), .init(.memory)]
        var payload = try fields(PreferencesFile(p).data())
        var extras = try #require(payload["leftExtra"] as? [[String: String]])
        extras.append(["plugin": "battery", "field": "level"])
        payload["leftExtra"] = extras
        p = try PreferencesFile.decode(file(payload))
        p.leftReadings[0].isHidden = true
        p.leftReadings[1].isHidden = true
        let saved = try PreferencesFile(p).data()
        let restored = try PreferencesFile.decode(saved)
        #expect(restored.leftReadings.count == 2)
        #expect(restored.islandReadings(\.leftReadings).isEmpty)
        #expect(try fields(saved)["leftExtra"] as? [[String: String]] == extras)
        p.swapIslandSides()
        let swapped = try PreferencesFile(p).data()
        #expect(try fields(swapped)["rightExtra"] as? [[String: String]] == extras)
        p = try PreferencesFile.decode(swapped)
        #expect(p.rightReadings == restored.leftReadings)
        p.swapIslandSides()
        #expect(p == restored)
    }

    @Test func malformedRowsBlockBothLoadAndRewrite() {
        let row = #"{"plugin":"network","field":"upload"}"#
        for value in [
            "null", "[]", "true", #"{"left":null}"#, #"{"left":false}"#, #"{"third":\#(row)}"#,
            #"{"left":\#(row),"l\u0065ft":\#(row)}"#,
            #"{"right":{"plugin":"cpu","field":"cpuLoad","fi\u0065ld":"cpuLoad"}}"#,
            #"{"leftExtra":{"plugin":"cpu","field":"cpuLoad","isHidden":true}}"#,
            #"{"rightExtra":{"plugin":"cpu","field":"cpuLoad","mark":"icon"}}"#,
            #"{"left":{"plugin":"cpu"}}"#, #"{"right":{"field":"upload"}}"#,
            #"{"right":{"plugin":"cpu","field":"level"}}"#,
            #"{"left":{"plugin":"screenshot","field":"level"}}"#,
            #"{"left":{"plugin":"future","field":"cpuLoad"}}"#
        ] {
            let bad = Data(#"{"version":1,"preferences":{"hiddenIslandRows":\#(value)}}"#.utf8)
            #expect(throws: (any Error).self) { try PreferencesFile.decode(bad) }
            #expect(throws: (any Error).self) { try PreferencesFile(Preferences()).data(preserving: bad) }
        }
    }
}
