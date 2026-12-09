import Foundation
import SalemCore
import SalemLibrary
import Testing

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

    func read() -> [UUID: Data] { packages }

    func write(_ package: Data, of device: UUID) { packages[device] = package }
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

    /// A damaged package (a server whose MOVE isn't atomic) is skipped: the others still sync.
    @Test func aDamagedPackageIsSkipped() async throws {
        let folder = MemoryPackages()
        await folder.write(Data("half a package".utf8), of: UUID())
        let phone = try LibraryDatabase.inMemory()
        _ = try await phone.sync(through: folder, preferences: [:], now: now)
        #expect(await folder.packages.count == 2)
    }
}
