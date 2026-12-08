import Foundation
import SalemCore
import Synchronization
import Testing

@testable import SalemSourceWebDAV

struct WebDAVSourceTests {
    /// As hacdias/webdav answers: absolute, percent-encoded hrefs (parentheses too), folders ending in "/" with no
    /// size or ETag, the folder itself first.
    static let albums = """
        <?xml version="1.0" encoding="UTF-8"?>
        <D:multistatus xmlns:D="DAV:">
        <D:response><D:href>/music/Albums/</D:href><D:propstat><D:prop>
          <D:resourcetype><D:collection xmlns:D="DAV:"/></D:resourcetype>
          <D:getlastmodified>Tue, 01 Dec 2026 16:39:36 GMT</D:getlastmodified>
        </D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        <D:response><D:href>/music/Albums/It%20Is%28Explicit%29/</D:href><D:propstat><D:prop>
          <D:resourcetype><D:collection xmlns:D="DAV:"/></D:resourcetype>
          <D:getlastmodified>Tue, 01 Dec 2026 16:39:36 GMT</D:getlastmodified>
        </D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        <D:response><D:href>/music/Albums/01%20Intro.flac</D:href><D:propstat><D:prop>
          <D:resourcetype></D:resourcetype>
          <D:getcontentlength>12372238</D:getcontentlength>
          <D:getlastmodified>Tue, 01 Dec 2026 16:39:36 GMT</D:getlastmodified>
          <D:getetag>"18ed2eb3fc3c8e59bcc90e"</D:getetag>
        </D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        <D:response><D:href>/music/Albums/no%20etag.m4a</D:href><D:propstat><D:prop>
          <D:resourcetype/><D:getcontentlength>5</D:getcontentlength>
          <D:getlastmodified>Tue, 01 Dec 2026 16:39:37 GMT</D:getlastmodified>
        </D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
        <D:propstat><D:prop><D:getetag/></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat></D:response>
        </D:multistatus>
        """

    let user = "app"
    let password = "secret ✓"

    @Test func listsAFolderWithSizesDatesAndETags() async throws {
        let auth = "Basic " + Data("app:secret ✓".utf8).base64EncodedString()
        let host = FakeWebDAV.serve { request in
            // The credentials from the first request, Depth 1, and the folder's address with its "/".
            let valid =
                request.httpMethod == "PROPFIND" && request.value(forHTTPHeaderField: "Depth") == "1"
                && request.value(forHTTPHeaderField: "Authorization") == auth && request.url?.path() == "/music/Albums/"
            return valid ? (207, Data(Self.albums.utf8)) : (400, Data())
        }
        let entries = try await source(host).list("Albums")

        let date = try Date("2026-12-01T16:39:36Z", strategy: .iso8601)
        #expect(
            entries == [
                RemoteEntry(path: "Albums/It Is(Explicit)", isDirectory: true, size: 0, modified: date),
                RemoteEntry(
                    path: "Albums/01 Intro.flac", size: 12_372_238, modified: date, etag: "\"18ed2eb3fc3c8e59bcc90e\""),
                RemoteEntry(path: "Albums/no etag.m4a", size: 5, modified: date.addingTimeInterval(1)),
            ])
    }

    /// Other servers: no prefix, other prefixes for DAV: (Apache's `lp1:`), full URLs, a server root, no dates.
    @Test func readsOtherServersListings() throws {
        let body = """
            <multistatus xmlns="DAV:" xmlns:lp1="DAV:" xmlns:x="urn:other">
              <response><href>https://example.com/</href><propstat><prop><resourcetype><collection/></resourcetype>
              </prop></propstat></response>
              <response><href>https://example.com/A%20%231/</href><propstat><prop>
                <resourcetype><collection/></resourcetype><x:collection>not DAV</x:collection></prop></propstat></response>
              <response><href>/b.flac</href><propstat><prop><resourcetype/>
                <lp1:getcontentlength> 7 </lp1:getcontentlength><x:getetag>not DAV</x:getetag></prop></propstat></response>
              <response><href>https://elsewhere.example/outside/c.flac</href></response>
            </multistatus>
            """
        let source = source("example.com", root: "https://example.com")
        let entries = try source.entries(in: Data(body.utf8))
        #expect(entries.map(\.path) == ["", "A #1", "b.flac"])  // another host's href is skipped
        #expect(entries[1].isDirectory && !entries[2].isDirectory && entries[2].size == 7 && entries[2].etag == nil)
        #expect(entries[2].modified == .distantPast)
        #expect(throws: WebDAVError.invalidResponse) { try source.entries(in: Data("<html>".utf8)) }
    }

    /// An address read back from the database is bridged from NSURL, where `appending(path: "")` adds a second "/":
    /// every href then looked outside the root, and the listing came back empty.
    @Test func anAddressFromTheDatabaseKeepsOneSlash() throws {
        let source = source("example.com")
        let bridged = WebDAVSource(
            root: NSURL(string: "http://192.168.1.20:8080")! as URL, user: user, password: password,
            downloads: source.downloads)
        #expect(bridged.root.absoluteString == "http://192.168.1.20:8080/")
    }

    /// A server open to its network: no credentials at all, not an empty user.
    @Test func withoutAUserSendsNoCredentials() throws {
        let open = WebDAVSource(
            root: URL(string: "http://192.168.1.20:8080")!, user: nil, password: nil,
            downloads: source("example.com").downloads)
        #expect(try open.request("", directory: true).value(forHTTPHeaderField: "Authorization") == nil)
        #expect(
            try source("example.com").request("", directory: true).value(forHTTPHeaderField: "Authorization") != nil)
    }

    /// URLSession ends a cancelled task with `URLError.cancelled`: a cancellation, not a file the server failed to send
    /// (that would be remembered as the file's failure).
    @Test func aCancelledRequestIsACancellation() async {
        await #expect(throws: CancellationError.self) { try await WebDAVSource.reaching { throw URLError(.cancelled) } }
        await #expect(throws: RemoteSourceError.unreachable) {
            try await WebDAVSource.reaching { throw URLError(.timedOut) }
        }
    }

    /// A listing without the folder itself can't be trusted: read as an empty folder, it would delete every file.
    @Test func aListingWithoutTheFolderItselfIsInvalid() async throws {
        let host = FakeWebDAV.serve { _ in
            (207, Data("<multistatus xmlns=\"DAV:\"><response><href>/elsewhere/</href></response></multistatus>".utf8))
        }
        await #expect(throws: WebDAVError.invalidResponse) { try await source(host).list("Albums") }
    }

    @Test func failuresSayWhy() async throws {
        let host = FakeWebDAV.serve { request in
            switch request.url?.path() {
            case "/music/Locked/": (401, Data())
            case "/music/Hidden/": (403, Data())
            case "/music/Away/": (FakeWebDAV.unreachable, Data())
            default: (207, Data("not xml".utf8))
            }
        }
        let source = source(host)
        await #expect(throws: RemoteSourceError.unauthorized) { try await source.list("Locked") }
        await #expect(throws: WebDAVError.status(403)) { try await source.list("Hidden") }
        await #expect(throws: RemoteSourceError.unreachable) { try await source.list("Away") }
        await #expect(throws: WebDAVError.invalidResponse) { try await source.list("Broken") }

        let plain = self.source(host, root: "http://\(host)/music/")
        await #expect(throws: WebDAVError.notHTTPS) { try await plain.list("") }
    }

    /// A range of a file: the bytes asked for, with the credentials; a server that sends the whole file is refused.
    @Test func readsPartOfAFile() async throws {
        let file = Data((0..<100).map { UInt8($0) })
        let auth = "Basic " + Data("app:secret ✓".utf8).base64EncodedString()
        let host = FakeWebDAV.serve { request in
            guard request.value(forHTTPHeaderField: "Authorization") == auth else { return (401, Data()) }
            switch (request.url?.path(percentEncoded: false), request.value(forHTTPHeaderField: "Range")) {
            case ("/music/Albums/01 Intro.flac", "bytes=10-19"): return (206, file[10..<20])
            case ("/music/Whole.flac", _): return (200, file)
            default: return (416, Data())
            }
        }
        let source = source(host)
        let entry = RemoteEntry(path: "Albums/01 Intro.flac", size: 100, modified: .distantPast)
        #expect(try await source.read(entry, range: 10..<20) == file[10..<20])
        await #expect(throws: WebDAVError.noRanges) {
            try await source.read(RemoteEntry(path: "Whole.flac", size: 100, modified: .distantPast), range: 0..<10)
        }
    }

    @Test func plainHTTPOnlyOnTheLocalNetwork() {
        let local = [
            "http://192.168.1.20:8080/", "http://10.0.0.5/", "http://172.20.1.1/", "http://127.0.0.1/",
            "http://169.254.3.4/", "http://nas.local/music", "http://nas:8080/", "http://localhost/",
            "http://[fe80::1%25en0]/", "http://[fd12::1]/", "http://[::1]/",
        ]
        let remote = [
            "http://8.8.8.8/", "http://172.32.0.1/", "http://music.example.com/", "http://[2001:db8::1]/",
            "https://192.168.1.20/",  // https needs no exception
        ]
        for address in local { #expect(WebDAVSource.isOnLocalNetwork(URL(string: address)!), "\(address)") }
        for address in remote { #expect(!WebDAVSource.isOnLocalNetwork(URL(string: address)!), "\(address)") }
    }

    @Test func downloadsToTheGivenFileReplacingItAndKeepsItOnAnError() async throws {
        let host = FakeWebDAV.serve { request in
            // Each character a path can't hold, encoded; off cellular data (Wi-Fi only, plan D8.7).
            request.url?.absoluteString.hasSuffix("/music/Albums/It%20Is%20(Explicit)/01%20%231%20%3F50%25.flac")
                == true && request.httpMethod == "GET" && !request.allowsExpensiveNetworkAccess
                ? (200, Data("audio".utf8)) : (404, Data("error page".utf8))
        }
        let local = URL.temporaryDirectory.appending(path: "download-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("old".utf8).write(to: local)
        let source = source(host)

        try await source.download(file("Albums/It Is (Explicit)/01 #1 ?50%.flac"), to: local)
        #expect(try Data(contentsOf: local) == Data("audio".utf8))

        await #expect(throws: WebDAVError.status(404)) { try await source.download(file("gone.flac"), to: local) }
        #expect(try Data(contentsOf: local) == Data("audio".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging(of: source).path).isEmpty)
    }

    /// A download that finished while the app was gone is in staging under its key: used without a request. Another
    /// version of the same file (another size or date) isn't.
    @Test func picksUpADownloadThatFinishedWhileTheAppWasGone() async throws {
        let requests = Mutex(0)
        let host = FakeWebDAV.serve { _ in
            requests.withLock { $0 += 1 }
            return (200, Data("new version".utf8))
        }
        let source = source(host)
        let kept = file("a.flac", size: 4)
        try FileManager.default.createDirectory(at: staging(of: source), withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: source.downloads.delegate.stagedURL(for: source.key(for: kept)))
        let local = URL.temporaryDirectory.appending(path: "download-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: local) }

        try await source.download(kept, to: local)
        #expect(try Data(contentsOf: local) == Data("kept".utf8) && requests.withLock { $0 } == 0)
        try await source.download(file("a.flac", size: 11), to: local)
        #expect(try Data(contentsOf: local) == Data("new version".utf8) && requests.withLock { $0 } == 1)
    }

    @Test func aDownloadReportsAWrongPasswordAndNoConnection() async throws {
        let host = FakeWebDAV.serve { request in
            request.url?.path() == "/music/locked.flac" ? (401, Data()) : (FakeWebDAV.unreachable, Data())
        }
        let local = URL.temporaryDirectory.appending(path: "download-\(UUID().uuidString).flac")
        await #expect(throws: RemoteSourceError.unauthorized) {
            try await source(host).download(file("locked.flac"), to: local)
        }
        await #expect(throws: RemoteSourceError.unreachable) {
            try await source(host).download(file("away.flac"), to: local)
        }
    }

    /// A paused or removed server's downloads stop; another server's, in the same session, go on.
    @Test(.timeLimit(.minutes(1))) func stopsOnlyThisServersDownloads() async throws {
        let source = source(FakeWebDAV.serve { _ in (FakeWebDAV.hang, Data()) })
        let other = WebDAVSource(
            root: URL(string: "https://other.test/music")!, user: user, password: password,
            downloads: source.downloads)
        let local = URL.temporaryDirectory.appending(path: "download-\(UUID().uuidString).flac")
        let download = Task { try await source.download(file("a.flac"), to: local) }
        var waited = 0
        while await source.downloads.session.allTasks.isEmpty && waited < 200 {
            try await Task.sleep(for: .milliseconds(5))
            waited += 1
        }

        await other.stopDownloads()
        #expect(await source.downloads.session.allTasks.map(\.state) == [.running])
        await source.stopDownloads()
        await #expect(throws: CancellationError.self) { try await download.value }  // stopped: not the file's failure
    }

    /// A download cancelled while its task goes on (out of background time) is waited for by the next one with the
    /// same key, not started twice.
    @Test(.timeLimit(.minutes(1))) func aCancelledDownloadIsWaitedForNotStartedAgain() async throws {
        let source = source(FakeWebDAV.serve { _ in (FakeWebDAV.hang, Data()) })
        let local = URL.temporaryDirectory.appending(path: "download-\(UUID().uuidString).flac")
        let first = Task { try await source.download(file("a.flac"), to: local) }
        var waited = 0
        while await source.downloads.session.allTasks.isEmpty && waited < 200 {
            try await Task.sleep(for: .milliseconds(5))
            waited += 1
        }
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }

        let second = Task { try await source.download(file("a.flac"), to: local) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await source.downloads.session.allTasks.count == 1)
        await source.stopDownloads()
        await #expect(throws: CancellationError.self) { try await second.value }
    }

    /// No trailing "/" in the address: the root is a folder anyway. Downloads stage in a folder of their own.
    func source(_ host: String, root: String? = nil) -> WebDAVSource {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeWebDAV.self]
        let staging = URL.temporaryDirectory.appending(path: "staging-\(UUID().uuidString)")
        return WebDAVSource(
            root: URL(string: root ?? "https://\(host)/music")!, user: user, password: password,
            session: URLSession(configuration: configuration),
            downloads: DownloadSession(configuration: configuration, staging: staging))
    }

    func staging(of source: WebDAVSource) -> URL {
        source.downloads.delegate.staging
    }

    func file(_ path: RemotePath, size: Int64 = 5) -> RemoteEntry {
        RemoteEntry(path: path, size: size, modified: Date(timeIntervalSinceReferenceDate: 1))
    }
}

/// A server inside the test process: each test registers a handler under a host of its own, so tests running in
/// parallel don't see each other's.
final class FakeWebDAV: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (status: Int, body: Data)
    static let handlers = Mutex<[String: Handler]>([:])
    /// A status that makes the request fail as if the server's name didn't resolve.
    static let unreachable = -1
    /// A status that never answers: the request runs until it's cancelled.
    static let hang = -2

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
        guard status != Self.hang else { return }
        guard status != Self.unreachable else {
            return client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost)) ?? ()
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
