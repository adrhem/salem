import Foundation
import Testing

@testable import SalemCore

@Suite struct SharedStateTests {
    static let devices = (1...3).map { UUID(uuidString: "00000000-0000-0000-0000-00000000000\($0)")! }

    /// A state holding some of the changes three devices made: each change has its own stamp, as a stamp names one.
    static func randomState(_ random: inout SplitMix64) -> SharedState {
        var state = SharedState()
        for _ in 0..<Int.random(in: 0...12, using: &random) {
            let stamp = Stamp(
                date: Date(timeIntervalSince1970: Double(Int.random(in: 0...1_000, using: &random))),
                device: devices.randomElement(using: &random)!)
            let key = ["a", "b", "c"].randomElement(using: &random)!
            // The value follows from the stamp, so two states never disagree on what one change was.
            let deleted = Int(stamp.date.timeIntervalSince1970) % 4 == 0
            let name = "\(stamp.date.timeIntervalSince1970) \(stamp.device)"
            state.sources[key] = Stamped(
                deleted ? nil : SharedSource(kind: "webdav", name: name, url: nil, user: nil, folders: []), stamp)
            state.playlists[key] = Stamped(deleted ? nil : SharedPlaylist(rules: PlaybackRules(), listed: true), stamp)
            state.hiddenFromAlbums[key] = Stamped(deleted ? nil : true, stamp)
            state.preferences[key] = Stamped(.string(name), stamp)
            state.identities[key] = ServerIdentity(
                kind: "webdav", url: URL(string: "https://\(stamp.device.uuidString.prefix(1)).local"), user: nil)
            state.queues[stamp.device.uuidString] = Stamped(
                SharedQueue(
                    playlist: key, tracks: [], order: [], position: 0, elapsed: stamp.date.timeIntervalSince1970),
                stamp)
        }
        for device in devices where Bool.random(using: &random) {
            for track in ["x", "y"] where Bool.random(using: &random) {
                let count = Int.random(in: 1...5, using: &random)
                state.plays[device.uuidString, default: [:]][track] = DevicePlays(
                    count: count, last: Date(timeIntervalSince1970: Double(count)),
                    recent: (0..<count).map { Date(timeIntervalSince1970: Double($0)) })
            }
        }
        return state
    }

    @Test(arguments: 0..<200 as Range<UInt64>)
    func mergingIsIdempotentCommutativeAndAssociative(seed: UInt64) {
        var random = SplitMix64(seed: seed)
        let (a, b, c) = (Self.randomState(&random), Self.randomState(&random), Self.randomState(&random))
        #expect(a.merging(a) == a)
        #expect(a.merging(b) == b.merging(a))
        #expect(a.merging(b).merging(c) == a.merging(b.merging(c)))
        // Nothing a package knew is lost, and no count goes down.
        let merged = a.merging(b)
        for (device, plays) in a.plays {
            for (track, mine) in plays { #expect(merged.plays[device]![track]!.count >= mine.count) }
        }
        #expect(Set(merged.sources.keys) == Set(a.sources.keys).union(b.sources.keys))
    }

    /// A device that doesn't sync a kind keeps none of it; servers' identities stay.
    @Test func keepingLeavesOutTheKindsOff() {
        var random = SplitMix64(seed: 7)
        var state = Self.randomState(&random)
        while state.sources.isEmpty || state.plays.isEmpty { state = Self.randomState(&random) }
        let kept = state.keeping([.plays])
        #expect(kept.plays == state.plays && kept.identities == state.identities)
        #expect(kept.sources.isEmpty && kept.playlists.isEmpty && kept.hiddenFromAlbums.isEmpty)
        #expect(kept.preferences.isEmpty && kept.queues.isEmpty)
        #expect(state.keeping(Set(SharedKind.allCases)) == state)
    }

    @Test func theLatestChangeWinsADeletionIncluded() {
        let (phone, mac) = (Self.devices[0], Self.devices[1])
        var renamed = SharedState()
        renamed.playlists["custom/1"] = Stamped(
            SharedPlaylist(rules: PlaybackRules(), listed: true, name: "Road"), Stamp(date: .init(1), device: phone))
        var deleted = SharedState()
        deleted.playlists["custom/1"] = Stamped(nil, Stamp(date: .init(2), device: mac))
        #expect(renamed.merging(deleted).playlists["custom/1"]?.value == nil)
        #expect(deleted.merging(renamed).playlists["custom/1"]?.value == nil)
        // At the same instant, the device decides, the same way on both.
        var tied = SharedState()
        tied.playlists["custom/1"] = Stamped(
            SharedPlaylist(rules: PlaybackRules(), listed: false), Stamp(date: .init(1), device: mac))
        #expect(renamed.merging(tied) == tied.merging(renamed))
        #expect(renamed.merging(tied).playlists["custom/1"]?.stamp.device == mac)
    }

    @Test func playsKeepEachDevicesLargestCountAndEveryRecentDate() {
        let older = DevicePlays(count: 2, last: .init(5), recent: [.init(4), .init(5)])
        let newer = DevicePlays(count: 3, last: .init(9), recent: [.init(5), .init(9)])
        #expect(older.merging(newer) == DevicePlays(count: 3, last: .init(9), recent: [.init(4), .init(5), .init(9)]))
    }

    @Test func preferencesKeepTheirKindThroughJSON() throws {
        let values: [PreferenceValue] = [.bool(true), .number(0.75), .number(3), .string("red")]
        let json = try JSONEncoder().encode(values)
        #expect(String(decoding: json, as: UTF8.self) == #"[true,0.75,3,"red"]"#)
        #expect(try JSONDecoder().decode([PreferenceValue].self, from: json) == values)
    }
}

extension Date {
    fileprivate init(_ seconds: Int) { self.init(timeIntervalSince1970: Double(seconds)) }
}
