import Foundation
import GRDB
import SalemCore
import Testing

@testable import SalemLibrary
@testable import SalemSync

@Suite struct SyncPackageTests {
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    @Test func readsBackWhatItWrites() throws {
        var state = SharedState()
        let stamp = Stamp(date: now.addingTimeInterval(0.25), device: UUID())
        state.sources["s"] = Stamped(
            SharedSource(kind: "webdav", name: "Home", url: URL(string: "https://nas.local"), user: "me", folders: []),
            stamp)
        state.playlists["custom/x"] = Stamped(nil, stamp)
        state.preferences["accentColor"] = Stamped(.string("blue"), stamp)
        state.plays["d"] = ["a1": DevicePlays(count: 2, last: now, recent: [now])]
        state.identities["s"] = ServerIdentity(kind: "webdav", url: URL(string: "https://nas.local"), user: "me")
        state.queues["d"] = Stamped(
            SharedQueue(
                playlist: "album/x", tracks: [SharedTrack(id: "a1", source: "s", path: "A/1.flac")], order: [0],
                position: 0, elapsed: 12.5), stamp)
        let package = SyncPackage(device: UUID(), date: now, state: state)
        #expect(try SyncPackage(data: package.data()) == package)
    }

    @Test func skipsWhatItDoesntKnowAndRefusesANewerFormat() throws {
        let manifest = #"{"date":"2033-05-18T03:33:20Z","device":"\#(UUID())","format":1,"parts":["lyrics.json"]}"#
        let withNewPart = ZipArchive.archive([
            ("manifest.json", Data(manifest.utf8)), ("lyrics.json", Data("{}".utf8)),
        ])
        #expect(try SyncPackage(data: withNewPart).state == SharedState())
        let newer = ZipArchive.archive([
            ("manifest.json", Data(manifest.replacing(#""format":1"#, with: #""format":2"#).utf8))
        ])
        #expect(throws: SyncPackage.Failure.newerFormat) { try SyncPackage(data: newer) }
        #expect(throws: SyncPackage.Failure.unreadable) { try SyncPackage(data: Data("hello".utf8)) }
    }

    /// Two devices that sync both ways end up sharing the same state.
    @Test func twoDevicesConverge() async throws {
        let (phone, mac) = (try LibraryDatabase.inMemory(), try LibraryDatabase.inMemory())
        _ = try phone.createPlaylist(named: "Road")
        _ = try mac.createPlaylist(named: "Gym")
        let fromPhone = try await phone.sync(with: [], preferences: ["accentColor": .string("blue")], now: now).package
        let (fromMac, changed) = try await mac.sync(
            with: [try SyncPackage(data: fromPhone.data())], preferences: [:], now: now)
        #expect(changed.preferences == ["accentColor": .string("blue")])
        _ = try await phone.sync(with: [fromMac], preferences: ["accentColor": .string("blue")], now: now)
        #expect(try await phone.sharedState(now: now) == mac.sharedState(now: now))
        #expect(try await phone.listedPlaylists().count == 2)
    }
}

/// A shared folder in memory.
actor MemoryPackages: DevicePackages {
    var packages: [UUID: Data] = [:]
    private(set) var writes = 0

    func read() -> [UUID: Data] { packages }

    func write(_ package: Data, of device: UUID) {
        packages[device] = package
        writes += 1
    }
}

@Suite struct DevicePackagesTests {
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    /// Each device leaves its package and takes the others': a change on one reaches the other on its next sync.
    @Test func devicesSyncThroughASharedFolder() async throws {
        let folder = MemoryPackages()
        let (phone, mac) = (try LibraryDatabase.inMemory(), try LibraryDatabase.inMemory())
        _ = try await phone.sync(through: folder, preferences: [:], now: now)
        _ = try await mac.sync(through: folder, preferences: [:], now: now)
        #expect(await folder.packages.count == 2)
        let road = try phone.createPlaylist(named: "Road").source
        _ = try await phone.sync(through: folder, preferences: [:], now: now)
        _ = try await mac.sync(through: folder, preferences: [:], now: now)
        #expect(try mac.savedPlaylist(for: road) != nil)
    }

    /// Syncs each device through `folder`, twice in turn: a change taken by one reaches the other on the next.
    func syncAll(_ devices: [(LibraryDatabase, Set<SharedKind>)], through folder: MemoryPackages) async throws {
        for _ in 0..<2 {
            for (device, kinds) in devices {
                _ = try await device.sync(through: folder, preferences: [:], now: now, kinds: kinds)
            }
        }
    }

    /// A device with Plays off neither sends its plays nor takes the others'; turned on, both merge.
    @Test func playsOffStayOnTheirDevice() async throws {
        let folder = MemoryPackages()
        let (phone, mac) = (try LibraryDatabase.inMemory(), try LibraryDatabase.inMemory())
        for device in [phone, mac] {
            try await device.writer.write { db in
                for id in ["a", "b"] { try Blob(id: id, size: 1, fileExtension: "m4a").insert(db) }
            }
        }
        try phone.recordPlay(of: "a", at: now)
        try mac.recordPlay(of: "b", at: now)
        try await syncAll(
            [(phone, [.servers, .playlists, .settings]), (mac, Set(SharedKind.allCases))], through: folder)
        #expect(try phone.allPlays() == ["a": 1] && mac.allPlays() == ["b": 1])
        try await syncAll([(phone, Set(SharedKind.allCases)), (mac, Set(SharedKind.allCases))], through: folder)
        #expect(try phone.allPlays() == ["a": 1, "b": 1] && mac.allPlays() == ["a": 1, "b": 1])
    }

    /// The same server added on both is one, through its identity even with Servers off on one: a folder's rules
    /// set on one reach the other.
    @Test(arguments: [true, false])
    func theSameServerIsOne(macSyncsServers: Bool) async throws {
        let folder = MemoryPackages()
        let (phone, mac) = (try LibraryDatabase.inMemory(), try LibraryDatabase.inMemory())
        let url = URL(string: "https://nas.local/music")
        let onPhone = try await phone.add(Source(kind: .webdav, name: "Home", url: url, user: "me"))
        let onMac = try await mac.add(Source(kind: .webdav, name: "NAS", url: url, user: "me"))
        var rock = try phone.playlist(for: .folder(sourceID: onPhone, path: "Rock"))
        rock.rules.shuffle = true
        try phone.update(rock)
        let macKinds: Set<SharedKind> = macSyncsServers ? Set(SharedKind.allCases) : [.playlists, .plays, .settings]
        try await syncAll([(phone, Set(SharedKind.allCases)), (mac, macKinds)], through: folder)
        let (phoneSources, macSources) = (try await phone.sources(), try await mac.sources())
        #expect(phoneSources.count == 1 && macSources.count == 1)
        #expect(phoneSources.first?.sharedID == macSources.first?.sharedID)
        if !macSyncsServers { #expect(macSources.first?.name == "NAS") }  // its name stays its own
        #expect(try mac.savedPlaylist(for: .folder(sourceID: onMac, path: "Rock"))?.rules.shuffle == true)
    }

    /// The same server on three devices is one on each, whichever ID the device with the smallest one syncs in.
    @Test func theSameServerOnThreeDevicesIsOne() async throws {
        let folder = MemoryPackages()
        let devices = try (0..<3).map { _ in try LibraryDatabase.inMemory() }
        let url = URL(string: "https://nas.local/music")
        for (device, id) in zip(devices, ["A", "1", "C"]) {
            let source = try await device.add(Source(kind: .webdav, name: "NAS", url: url, user: "me"))
            try await device.writer.write {
                try $0.execute(
                    sql: "UPDATE source SET sharedID = ? WHERE id = ?",
                    arguments: ["\(id)0000000-0000-0000-0000-000000000000", source])
            }
        }
        try await syncAll(devices.map { ($0, Set(SharedKind.allCases)) }, through: folder)
        for device in devices {
            #expect(try await device.sources().map(\.sharedID) == ["10000000-0000-0000-0000-000000000000"])
        }
    }

    /// A sync that changes nothing here writes nothing: with iCloud, a write would tell every device to sync again.
    @Test func nothingNewWritesNothing() async throws {
        let folder = MemoryPackages()
        let phone = try LibraryDatabase.inMemory()
        _ = try await phone.sync(through: folder, preferences: [:], now: now)
        _ = try await phone.sync(through: folder, preferences: [:], now: now.addingTimeInterval(60))
        #expect(await folder.writes == 1)
        _ = try phone.createPlaylist(named: "Road")
        _ = try await phone.sync(through: folder, preferences: [:], now: now.addingTimeInterval(120))
        #expect(await folder.writes == 2)
    }

    /// A playing queue's second moves at each save: a sync doesn't write it again, or two devices would push each other
    /// for as long as one plays. A track change does.
    @Test func aPlayingQueuesSecondWritesNothing() async throws {
        let folder = MemoryPackages()
        let phone = try LibraryDatabase.inMemory()
        let road = try #require(try phone.createPlaylist(named: "Road").id)
        try phone.save(QueueState(trackIDs: ["x", "y"], order: [0, 1], position: 0, elapsed: 0), of: road, at: now)
        _ = try await phone.sync(through: folder, preferences: [:], now: now, kinds: [.playback])
        try phone.saveElapsed(30, of: road, at: now.addingTimeInterval(30))
        _ = try await phone.sync(through: folder, preferences: [:], now: now.addingTimeInterval(35), kinds: [.playback])
        #expect(await folder.writes == 1)
        try phone.save(
            QueueState(trackIDs: ["x", "y"], order: [0, 1], position: 1, elapsed: 0), of: road,
            at: now.addingTimeInterval(60))
        _ = try await phone.sync(through: folder, preferences: [:], now: now.addingTimeInterval(65), kinds: [.playback])
        #expect(await folder.writes == 2)
    }

    /// A damaged package (a server whose MOVE isn't atomic) is skipped: the others still sync.
    @Test func aDamagedPackageIsSkipped() async throws {
        let folder = MemoryPackages()
        await folder.write(Data("half a package".utf8), of: UUID())
        let phone = try LibraryDatabase.inMemory()
        _ = try await phone.sync(through: folder, preferences: [:], now: now)
        #expect(await folder.packages.count == 2)
    }
}
