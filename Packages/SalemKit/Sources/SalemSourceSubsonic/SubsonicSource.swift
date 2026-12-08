import CryptoKit
import Foundation
import SalemCore
import SalemSourceHTTP
import Synchronization

// SalemSourceSubsonic: the Subsonic and OpenSubsonic RemoteSource backend (plan D29).

/// A Subsonic server (Navidrome, Gonic, Airsonic...), read only: `getIndexes` and `getMusicDirectory` to list a
/// folder, `download` (the original file, never `stream`) to download one or read part of it.
///
/// Its tree is what the server makes of it: real folders on Gonic, artist › album from the tags on Navidrome. Paths are
/// built from the names walked, never from a song's `path` (Navidrome's is made up), and mapped to the server's IDs as
/// they're listed. The API has no date per file and a retag that keeps the size changes nothing it lists, so the ETag
/// is a hash of what the server says about the song.
///
/// Every request carries the credentials in its URL, so HTTPS, or plain `http` on the local network only (plan D7).
public struct SubsonicSource: RemoteSource {
    public enum Credentials: Sendable {
        /// A token and salt (`md5(password + salt)`), a new salt per request.
        case password(user: String, password: String)
        /// OpenSubsonic's `apiKeyAuthentication`, where the server offers it.
        case apiKey(String)
    }

    /// The server's address, the folder that holds `rest/`; always ends in "/".
    public let root: URL
    /// Off cellular data and personal hotspots (plan D8.7): requests wait for Wi-Fi (downloads) or fail as
    /// `unreachable` (listings).
    public let wifiOnly: Bool
    private let credentials: Credentials
    private let session: URLSession
    let downloads: DownloadSession
    /// The server's ID of each path listed so far, shared by every source of the same server and user: a track played
    /// on demand gets a source of its own, and finds its ID without listing from the root again.
    let ids: IDs

    public init(
        root: URL, credentials: Credentials, wifiOnly: Bool = true, session: URLSession = .shared,
        downloads: DownloadSession
    ) {
        // By text: `appending(path: "")` on a URL bridged from NSURL (as GRDB returns one) adds a second "/".
        let address = root.absoluteString
        self.root = address.hasSuffix("/") ? root : URL(string: address + "/") ?? root
        self.credentials = credentials
        ids = IDs.of(self.root, credentials)
        self.wifiOnly = wifiOnly
        self.session = session
        self.downloads = downloads
    }

    public func list(_ path: RemotePath) async throws -> [RemoteEntry] {
        let response: [String: Any]
        if path.isEmpty {
            let indexes = try await call("getIndexes")["indexes"] as? [String: Any] ?? [:]
            let folders = (indexes["index"] as? [[String: Any]] ?? []).flatMap {
                $0["artist"] as? [[String: Any]] ?? []
            }
            response = ["child": folders.map { $0.merging(["isDir": true]) { old, _ in old } } + children(of: indexes)]
        } else {
            guard
                let directory = try await withID(of: path, { try await call("getMusicDirectory", id: $0) })["directory"]
                    as? [String: Any]
            else { throw SubsonicError.invalidResponse }
            response = directory
        }

        let children = children(of: response).filter { $0["isVideo"] as? Bool != true && $0["id"] is String }
        let names = Self.unique(
            children.map { child in
                let isDirectory = child["isDir"] as? Bool ?? false
                return (Self.name(of: child, isDirectory: isDirectory), child["id"] as? String ?? "", isDirectory)
            })
        var listed: [(RemoteEntry, id: String)] = []
        for (child, name) in zip(children, names) {
            let id = child["id"] as? String ?? ""
            let isDirectory = child["isDir"] as? Bool ?? false
            let entry = RemoteEntry(
                path: path.isEmpty ? name : "\(path)/\(name)",
                isDirectory: isDirectory,
                size: isDirectory ? 0 : max(0, (child["size"] as? NSNumber)?.int64Value ?? 0),
                // A server without dates: every listing reads the same, so nothing looks changed by it.
                modified: (child["created"] as? String).flatMap(Self.date) ?? .distantPast,
                etag: isDirectory ? nil : Self.etag(of: child))
            listed.append((entry, id))
        }
        ids.map.withLock { ids in
            for (entry, id) in listed { ids[entry.path] = id }
        }
        return listed.map(\.0)
    }

    public func download(_ entry: RemoteEntry, to local: URL) async throws {
        try await withID(of: entry.path) { try await download(entry, id: $0, to: local) }
    }

    public func read(_ entry: RemoteEntry, range: Range<Int64>) async throws -> Data {
        let data = try await withID(of: entry.path) { id in
            try await HTTP.read(
                request("download", id: id), range: range, session: session,
                check: { try Self.check($0, expected: 206) }, refused: { _ = try Self.response(in: $0) })
        }
        guard data.count == range.count else { throw SubsonicError.invalidResponse }
        return data
    }

    /// ponytail: by address, so a second source on the same server loses its downloads too; they start again at its
    /// next sync. Exact: tag each download with its source.
    public func stopDownloads() async {
        await downloads.cancel(under: root.absoluteString)
    }

    // MARK: Internals

    private func download(_ entry: RemoteEntry, id: String, to local: URL) async throws {
        let request = try request("download", id: id)
        do {
            try await HTTP.reaching { try await downloads.download(request, key: key(for: entry), to: local) }
        } catch HTTPError.status(let status) {
            try Self.check(status, expected: 200)
        }
        // A server answers a refused download with 200 and an error in place of the file.
        let size = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? NSNumber)?.int64Value
        if let size, size != entry.size, size < 64 * 1024, let data = try? Data(contentsOf: local),
            (try? JSONSerialization.jsonObject(with: data)) != nil
        {
            try? FileManager.default.removeItem(at: local)
            _ = try Self.response(in: data)
            throw SubsonicError.invalidResponse  // a JSON body that says "ok" isn't the file either
        }
    }

    /// Runs `body` with the server's ID for `path`, and once more if the server no longer knows that ID (it rescanned
    /// and renumbered): with every ID forgotten, so the path is found again from the root.
    private func withID<T>(of path: RemotePath, _ body: (String) async throws -> T) async throws -> T {
        do {
            return try await body(id(for: path))
        } catch SubsonicError.notFound {
            ids.map.withLock { $0 = [:] }
            return try await body(id(for: path))
        }
    }

    /// The server's ID for `path`: listed before, or found by listing its parent (and the parent's, up to the root)
    /// after a relaunch.
    func id(for path: RemotePath) async throws -> String {
        if let id = ids.map.withLock({ $0[path] }) { return id }
        let parent = path.split(separator: "/").dropLast().joined(separator: "/")
        _ = try await list(parent)
        guard let id = ids.map.withLock({ $0[path] }) else { throw SubsonicError.notFound }
        return id
    }

    /// `rest/<method>` with the credentials and `parameters`. JSON, so an error in place of a file reads as one.
    func request(_ method: String, id: String? = nil) throws -> URLRequest {
        try HTTP.checkSecure(root)
        var query: [URLQueryItem] = [
            .init(name: "v", value: "1.16.1"), .init(name: "c", value: "Salem"), .init(name: "f", value: "json"),
        ]
        switch credentials {
        case .password(let user, let password):
            let salt = UUID().uuidString.prefix(12).lowercased()
            let token = Insecure.MD5.hash(data: Data((password + salt).utf8)).map { String(format: "%02x", $0) }
            query += [
                .init(name: "u", value: user), .init(name: "t", value: token.joined()), .init(name: "s", value: salt),
            ]
        case .apiKey(let key):
            query.append(.init(name: "apiKey", value: key))
        }
        if let id { query.append(.init(name: "id", value: id)) }
        guard
            var components = URLComponents(
                url: root.appending(path: "rest/\(method)", directoryHint: .notDirectory),
                resolvingAgainstBaseURL: false)
        else { throw SubsonicError.invalidResponse }
        components.queryItems = query
        // `URLComponents` leaves "+" alone, which servers read as a space.
        let encoded = components.percentEncodedQuery?.replacing("+", with: "%2B")
        components.percentEncodedQuery = encoded
        guard let url = components.url else { throw SubsonicError.invalidResponse }
        var request = URLRequest(url: url)
        request.allowsExpensiveNetworkAccess = !wifiOnly
        return request
    }

    /// The `subsonic-response` of `method`, once it says `ok`.
    private func call(_ method: String, id: String? = nil) async throws -> [String: Any] {
        let request = try request(method, id: id)
        let (data, response) = try await HTTP.reaching { try await session.data(for: request) }
        try Self.check((response as? HTTPURLResponse)?.statusCode, expected: 200)
        return try Self.response(in: data)
    }

    /// Names one version of one file for `DownloadSession`: its address (without the credentials, whose salt changes
    /// on every request), size, ETag. Starts with `root`, for `stopDownloads`.
    func key(for entry: RemoteEntry) -> String {
        [root.absoluteString + "rest/download/" + entry.path, String(entry.size), entry.etag ?? ""]
            .joined(separator: "\n")
    }

    static func check(_ status: Int?, expected: Int) throws {
        guard let status else { throw SubsonicError.invalidResponse }
        switch status {
        case expected: return
        case 401: throw RemoteSourceError.unauthorized  // a proxy in front of the server
        default: throw HTTPError.status(status)
        }
    }

    /// The `subsonic-response` object of a body, or the error it carries. Errors 40 (wrong user or password), 41 (no
    /// token auth: an LDAP server) and 44 (wrong API key) ask for the credentials; 70 is something gone.
    static func response(in data: Data) throws -> [String: Any] {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let response = body["subsonic-response"] as? [String: Any]
        else { throw SubsonicError.invalidResponse }
        guard response["status"] as? String == "ok" else {
            let error = response["error"] as? [String: Any]
            switch error?["code"] as? Int {
            case 40, 41, 44: throw RemoteSourceError.unauthorized
            case 70: throw SubsonicError.notFound
            case let code: throw SubsonicError.failed(code: code ?? 0, message: error?["message"] as? String ?? "")
            }
        }
        return response
    }

    private func children(of object: [String: Any]) -> [[String: Any]] {
        object["child"] as? [[String: Any]] ?? []
    }

    /// A folder's title, or a file's name as the server's `path` ends (Gonic's is real; Navidrome's made up from the
    /// tags, with the real extension). "/" becomes "_", as Navidrome does in its paths.
    static func name(of child: [String: Any], isDirectory: Bool) -> String {
        let title = child["title"] as? String ?? child["name"] as? String
        let name =
            if isDirectory {
                title
            } else {
                (child["path"] as? String)?.split(separator: "/").last.map(String.init)
                    ?? title.map { "\($0).\(child["suffix"] as? String ?? "")" }
            }
        let cleaned = (name ?? "").replacing("/", with: "_")
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "_" : cleaned
    }

    /// The names of a folder's children, those that more than one child takes (two untagged files under Navidrome's
    /// `[Unknown Album]`, two albums called "Live") with the server's ID, before a file's extension: whatever order the
    /// server lists them in, each keeps its path.
    static func unique(_ children: [(name: String, id: String, isDirectory: Bool)]) -> [String] {
        let counts = Dictionary(children.map { ($0.name, 1) }, uniquingKeysWith: +)
        return children.map { name, id, isDirectory in
            guard counts[name, default: 0] > 1 else { return name }
            let dot = isDirectory ? name.endIndex : name.lastIndex(of: ".") ?? name.endIndex
            return "\(name[..<dot]) (\(id))\(name[dot...])"
        }
    }

    /// What the server says about a song that a retag or a new file changes, hashed: never each user's own data (plays,
    /// stars, rating) nor anything else the server may add, which would download the whole library again.
    ///
    /// ponytail: a tag the server doesn't send goes unseen (Gonic 0.23 sends no ReplayGain). Exact: a `HEAD` per file for
    /// its `Last-Modified`, one request per track per sync.
    static func etag(of child: [String: Any]) -> String {
        let text = etagFields.map { "\($0)=\(canonical(child[$0]))" }.joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Sorted. No server IDs, which a rebuilt index renumbers, and no `coverArt`: on Navidrome it names the album's
    /// cover when the track has none of its own, so a new `cover.jpg` would download the whole album again. A new
    /// embedded cover changes the size.
    static let etagFields = [
        "album", "albumArtists", "artist", "artists", "bitDepth", "bitRate", "bpm", "channelCount", "comment",
        "contributors", "discNumber", "displayAlbumArtist", "displayArtist", "displayComposer", "duration",
        "explicitStatus", "genre", "genres", "groupings", "isrc", "moods", "musicBrainzId", "path", "replayGain",
        "samplingRate", "size", "sortName", "suffix", "title", "track", "year",
    ]

    /// A JSON value as text of our own, so the hash doesn't follow how the system prints numbers. An object with a
    /// name (an artist, a genre) is its name, never the server's ID for it.
    static func canonical(_ value: Any?) -> String {
        switch value {
        case let text as String: text.debugDescription
        case let number as NSNumber: "\(number.doubleValue)"
        case let list as [Any]: "[\(list.map(canonical).joined(separator: ","))]"
        case let object as [String: Any]:
            object["name"].map(canonical)
                ?? "{\(object.keys.sorted().map { "\($0):\(canonical(object[$0]))" }.joined(separator: ","))}"
        default: "-"
        }
    }

    /// An ISO 8601 date, its fraction of a second dropped (Navidrome sends nine digits).
    static func date(_ text: String) -> Date? {
        try? Date(text.replacing(/\.\d+/, with: ""), strategy: .iso8601)
    }
}

/// The server's ID of each path listed: a class, so sources of the same server share it. Each listing refreshes what
/// it lists, so after a sync it's as fresh as the paths themselves.
final class IDs: Sendable {
    let map = Mutex<[RemotePath: String]>([:])

    /// ponytail: one map per server and user for the life of the process, never dropped; a few MB for 20,000 tracks.
    private static let all = Mutex<[String: IDs]>([:])

    static func of(_ root: URL, _ credentials: SubsonicSource.Credentials) -> IDs {
        let user =
            switch credentials {
            case .password(let user, _): user
            case .apiKey(let key): key
            }
        let key = "\(root.absoluteString)\n\(user)"
        return all.withLock { all in
            let ids = all[key] ?? IDs()
            all[key] = ids
            return ids
        }
    }
}

/// Why a Subsonic request failed, besides `RemoteSourceError` (wrong credentials, no connection) and `HTTPError`.
public enum SubsonicError: Error, Equatable {
    /// Not JSON, or not a Subsonic response: not a Subsonic server.
    case invalidResponse
    /// Gone from the server (error 70, or a path no longer listed).
    case notFound
    /// Any other error the server reports, with its own words.
    case failed(code: Int, message: String)
}
