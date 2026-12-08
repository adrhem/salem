import CryptoKit
import Foundation
import SalemCore
import SalemSourceHTTP
import Synchronization
import Testing

@testable import SalemSourceSubsonic

/// The fixtures are answers recorded from Navidrome 0.65 and Gonic 0.23 over the same made-up library
/// (`Artists/The Testers/Signals/01 Carrier.flac`...): Navidrome as artist › album from the tags, with its made-up
/// paths; Gonic as the real folders.
struct SubsonicSourceTests {
    static let navidrome: [String: String] = [
        "": "navidrome-indexes", "6sGcaw27TpU961rZmotIVj": "navidrome-artist",
        "1bCUrjzP1GqJtsIfMgnasC": "navidrome-album",
    ]
    static let gonic: [String: String] = [
        "": "gonic-indexes", "al-5": "gonic-artists", "al-6": "gonic-testers", "al-7": "gonic-folder",
    ]

    @Test func navidromeListsArtistsAlbumsAndSongs() async throws {
        let source = source(Self.serving(Self.navidrome))
        #expect(try await source.list("").map(\.path) == ["Guest", "The Testers", "[Unknown Artist]"])
        // "/" in a title becomes "_", as in Navidrome's own paths.
        #expect(try await source.list("The Testers").map(\.path) == ["The Testers/A_B Sides", "The Testers/Signals"])

        let songs = try await source.list("The Testers/Signals")
        #expect(
            songs.map(\.path) == [
                "The Testers/Signals/01 - Carrier.flac", "The Testers/Signals/02 - Noise _ Floor.flac",
            ])
        #expect(songs.map(\.size) == [39398, 39506] && songs.allSatisfy { !$0.isDirectory && $0.etag != nil })
        #expect(songs[0].modified == Date(timeIntervalSince1970: 1_796_764_033))  // 2026-12-08T21:07:13.871488037Z
    }

    /// After a relaunch nothing is mapped yet: a folder deep down is found by listing from the root, once.
    @Test func gonicFindsADeepFolderFromTheRoot() async throws {
        let requests = Mutex<[String]>([])
        let host = Self.serving(Self.gonic) { id in requests.withLock { $0.append(id.isEmpty ? "root" : id) } }
        let songs = try await source(host).list("Artists/The Testers/Signals")
        #expect(
            songs.map(\.path) == [
                "Artists/The Testers/Signals/01 Carrier.flac", "Artists/The Testers/Signals/02 Noise Floor.flac",
            ])
        #expect(requests.withLock { $0 } == ["root", "al-5", "al-6", "al-7"])
        // Another source of the same server (a track played on demand) finds it at once.
        _ = try await source(host).list("Artists/The Testers/Signals")
        #expect(requests.withLock { $0 } == ["root", "al-5", "al-6", "al-7", "al-7"])
    }

    @Test func failuresSayWhy() async throws {
        func listing(_ status: Int, _ body: Data) async throws {
            _ = try await source(FakeServer.serve { _ in (status, body) }).list("")
        }
        await #expect(throws: RemoteSourceError.unauthorized) { try await listing(200, Self.fixture("wrong-password")) }
        await #expect(throws: RemoteSourceError.unauthorized) { try await listing(401, Data()) }  // a proxy
        await #expect(throws: SubsonicError.notFound) { try await listing(200, Self.fixture("not-found")) }
        await #expect(throws: SubsonicError.invalidResponse) { try await listing(200, Data("<html>".utf8)) }
        await #expect(throws: HTTPError.status(503)) { try await listing(503, Data()) }
        // A path gone from its folder's listing.
        await #expect(throws: SubsonicError.notFound) {
            try await source(Self.serving(Self.navidrome)).list("The Testers/Gone")
        }
    }

    @Test func aRefusedDownloadIsNotTheFile() async throws {
        let host = FakeServer.serve { request in
            Self.parameter("id", of: request) == "locked"
                ? (200, Self.fixture("wrong-password")) : (200, Data("audio".utf8))
        }
        let source = source(host)
        source.ids.map.withLock { $0 = ["tr-1": "tr-1", "locked": "locked"] }
        let local = URL.temporaryDirectory.appending(path: "download-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: local) }

        try await source.download(file("tr-1"), to: local)
        #expect(try Data(contentsOf: local) == Data("audio".utf8))
        await #expect(throws: RemoteSourceError.unauthorized) { try await source.download(file("locked"), to: local) }
        #expect(!FileManager.default.fileExists(atPath: local.path))
    }

    /// A token from the password and a new salt each time; an API key alone. "+" is encoded: a server reads it as a
    /// space.
    @Test func signsEveryRequest() throws {
        let source = source("example.com")
        let query = try #require(source.request("getIndexes").url?.query(percentEncoded: true))
        let items = Dictionary(
            uniqueKeysWithValues: (URLComponents(string: "?" + query)?.queryItems ?? []).map {
                ($0.name, $0.value ?? "")
            })
        let token = Insecure.MD5.hash(data: Data(("se+cret" + items["s", default: ""]).utf8)).map {
            String(format: "%02x", $0)
        }
        #expect(
            items["u"] == "a+b" && query.contains("u=a%2Bb") && items["t"] == token.joined() && items["f"] == "json")
        #expect(try source.request("getIndexes").url != source.request("getIndexes").url)

        let keyed = SubsonicSource(
            root: URL(string: "https://example.com")!, credentials: .apiKey("k"), downloads: source.downloads)
        let url = try #require(keyed.request("download", id: "tr-1").url)
        #expect(
            url.absoluteString.hasPrefix("https://example.com/rest/download?")
                && url.query()?.contains("apiKey=k") == true)
        #expect(url.query()?.contains("u=") == false)

        let plain = SubsonicSource(
            root: URL(string: "http://music.example.com")!, credentials: .apiKey("k"), downloads: source.downloads)
        #expect(throws: HTTPError.notHTTPS) { try plain.request("ping") }
    }

    /// Only what a retag changes: plays, stars and ratings don't download a file again.
    @Test func theETagFollowsTheTagsNotThePlays() throws {
        let song = try #require(
            (Self.object(Self.fixture("navidrome-album"))["directory"] as? [String: Any])?["child"] as? [[String: Any]]
        )[1]
        let etag = SubsonicSource.etag(of: song)
        var played = song
        played["playCount"] = 3
        played["played"] = "2026-12-08T22:00:00Z"
        played["starred"] = "2026-12-08T22:00:00Z"
        played["userRating"] = 5
        #expect(SubsonicSource.etag(of: played) == etag)
        // Nor do the server's IDs (a rebuilt index) or the album's cover a track without one of its own names.
        var renumbered = song
        renumbered["artists"] = [["id": "ar-99", "name": "The Testers"]]
        renumbered["coverArt"] = "al-1bCUrjzP1GqJtsIfMgnasC_0000"
        #expect(SubsonicSource.etag(of: renumbered) == etag)

        var retagged = song
        retagged["replayGain"] = ["trackGain": -6.1]
        #expect(SubsonicSource.etag(of: retagged) != etag)
        var renamed = song
        renamed["artists"] = [["id": "6sGcaw27TpU961rZmotIVj", "name": "The Testers & Guest"]]
        #expect(SubsonicSource.etag(of: renamed) != etag)
    }

    /// The server rescanned and renumbered: an ID it no longer knows is looked up again from the root, once.
    @Test func aStaleIDIsFoundAgain() async throws {
        let source = source(Self.serving(Self.navidrome))
        source.ids.map.withLock { $0["The Testers/Signals"] = "stale" }
        #expect(try await source.list("The Testers/Signals").count == 2)
        #expect(source.ids.map.withLock { $0["The Testers/Signals"] } == "1bCUrjzP1GqJtsIfMgnasC")
    }

    /// An error in place of the bytes asked for says what it is, not that the server can't send part of a file.
    @Test func aRefusedReadSaysWhy() async throws {
        let host = FakeServer.serve { _ in (200, Self.fixture("wrong-password")) }
        let locked = source(host)
        locked.ids.map.withLock { $0["locked.flac"] = "tr-1" }
        await #expect(throws: RemoteSourceError.unauthorized) {
            try await locked.read(file("locked.flac"), range: 0..<4)
        }
        let audio = source(FakeServer.serve { _ in (200, Data("whole file".utf8)) })
        audio.ids.map.withLock { $0["a.flac"] = "tr-1" }
        await #expect(throws: HTTPError.noRanges) { try await audio.read(file("a.flac"), range: 0..<4) }
    }

    @Test func namesStayUniqueAndPathSafe() {
        let children = [
            (name: "untagged.mp3", id: "a1", isDirectory: false), ("Live", "f1", true), ("Single.mp3", "c3", false),
            ("untagged.mp3", "b2", false), ("Live", "f2", true),
        ]
        let names = ["untagged (a1).mp3", "Live (f1)", "Single.mp3", "untagged (b2).mp3", "Live (f2)"]
        #expect(SubsonicSource.unique(children) == names)
        // Listed in another order, each child keeps its name.
        #expect(SubsonicSource.unique(children.reversed()) == names.reversed())
        #expect(SubsonicSource.name(of: ["title": "AC/DC"], isDirectory: true) == "AC_DC")
        #expect(SubsonicSource.name(of: ["title": ".."], isDirectory: true) == "_")
        #expect(SubsonicSource.name(of: ["title": "Intro", "suffix": "flac"], isDirectory: false) == "Intro.flac")
    }

    // MARK: Helpers

    func source(_ host: String) -> SubsonicSource {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeServer.self]
        let staging = URL.temporaryDirectory.appending(path: "staging-\(UUID().uuidString)")
        return SubsonicSource(
            root: URL(string: "https://\(host)/navidrome")!, credentials: .password(user: "a+b", password: "se+cret"),
            session: URLSession(configuration: configuration),
            downloads: DownloadSession(configuration: configuration, staging: staging))
    }

    func file(_ id: String) -> RemoteEntry {
        RemoteEntry(path: id, size: 5, modified: .distantPast, etag: "e")
    }

    /// A server answering `getIndexes` and `getMusicDirectory` from fixtures, by ID ("" for the root).
    static func serving(_ fixtures: [String: String], seen: (@Sendable (String) -> Void)? = nil) -> String {
        FakeServer.serve { request in
            let id = parameter("id", of: request) ?? ""
            seen?(id)
            return fixtures[id].map { (200, fixture($0)) } ?? (200, fixture("not-found"))
        }
    }

    static func parameter(_ name: String, of request: URLRequest) -> String? {
        request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?
            .first { $0.name == name }?.value
    }

    static func fixture(_ name: String) -> Data {
        (try? Data(contentsOf: Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "json")!)) ?? Data()
    }

    static func object(_ data: Data) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["subsonic-response"] as? [String: Any]
            ?? [:]
    }
}

/// A server inside the test process, as `FakeWebDAV` in the WebDAV tests (test targets can't share files): each test
/// registers a handler under a host of its own, so tests running in parallel don't see each other's. Files given to a
/// test's `id` parameter, not by their path.
final class FakeServer: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (status: Int, body: Data)
    static let handlers = Mutex<[String: Handler]>([:])

    /// Registers `handler` and returns the host it answers on.
    static func serve(_ handler: @escaping Handler) -> String {
        let host = "\(UUID().uuidString.lowercased()).test"
        handlers.withLock { $0[host] = handler }
        return host
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.handlers.withLock { $0[request.url?.host() ?? ""] }
        let (status, body) = handler?(request) ?? (404, Data())
        // JSON as servers label it; anything else as a file.
        let type = body.first == UInt8(ascii: "{") ? "application/json" : "application/octet-stream"
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
