import Foundation
import SalemCore
import SalemSourceHTTP

// SalemSourceWebDAV: the WebDAV RemoteSource backend.

/// A WebDAV server (plan D7), read only: `PROPFIND` to list a folder, `GET` to download a file or read part of it.
///
/// Basic auth, for a server with users, goes in every request from the first one, instead of waiting for a `401`
/// challenge: a background download can't answer a challenge while the app is suspended. HTTPS keeps it private. Plain `http` is allowed only
/// to an address on the local network (`HTTP.isOnLocalNetwork`), where a server without a certificate is common; anywhere
/// else it's refused before anything is sent.
public struct WebDAVSource: RemoteSource {
    /// The folder the source's paths are relative to; always ends in "/".
    public let root: URL
    /// Off cellular data and personal hotspots (plan D8.7): requests wait for Wi-Fi (downloads) or fail as
    /// `unreachable` (listings).
    public let wifiOnly: Bool
    private let authorization: String?
    private let session: URLSession
    let downloads: DownloadSession

    /// `session` lists folders; `downloads` downloads files, in the background in the app. Without a user, no
    /// credentials are sent: a server open to its network.
    public init(
        root: URL, user: String?, password: String?, wifiOnly: Bool = true, session: URLSession = .shared,
        downloads: DownloadSession
    ) {
        // By text: `appending(path: "")` on a URL bridged from NSURL (as GRDB returns one) adds a second "/".
        let address = root.absoluteString
        self.root = address.hasSuffix("/") ? root : URL(string: address + "/") ?? root
        self.wifiOnly = wifiOnly
        authorization = user.map { "Basic " + Data("\($0):\(password ?? "")".utf8).base64EncodedString() }
        self.session = session
        self.downloads = downloads
    }

    public func list(_ path: RemotePath) async throws -> [RemoteEntry] {
        var request = try request(path, directory: true)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.propfind.utf8)
        let (data, response) = try await HTTP.reaching { try await session.data(for: request) }
        try Self.check((response as? HTTPURLResponse)?.statusCode, expected: 207)
        let entries = try entries(in: data)
        // Depth 1 includes the folder itself. Without it, the listing can't be trusted: an empty one would read as a
        // folder emptied on the server, and its files would be deleted (plan D8.6).
        guard entries.contains(where: { $0.path == path }) else { throw WebDAVError.invalidResponse }
        return entries.filter { $0.path != path }
    }

    public func download(_ entry: RemoteEntry, to local: URL) async throws {
        let request = try request(entry.path, directory: false)
        do {
            try await HTTP.reaching { try await downloads.download(request, key: key(for: entry), to: local) }
        } catch HTTPError.status(let status) {
            try Self.check(status, expected: 200)
        }
    }

    /// A `GET` with a `Range` header, in the foreground: a few bytes for a track's tags (plan D25). A server that
    /// ignores the header answers `200` with the whole file, which is dropped as soon as its status is seen.
    public func read(_ entry: RemoteEntry, range: Range<Int64>) async throws -> Data {
        var request = try request(entry.path, directory: false)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        return try await HTTP.reaching {
            let (bytes, response) = try await session.bytes(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode
            if status == 200 { throw HTTPError.noRanges }
            try Self.check(status, expected: 206)
            var data = Data(capacity: range.count)
            for try await byte in bytes { data.append(byte) }
            guard data.count == range.count else { throw WebDAVError.invalidResponse }
            return data
        }
    }

    /// ponytail: by address, so a second source on the same server whose folder is inside this one's loses its
    /// downloads too; they start again at its next sync. Exact: tag each download with its source.
    public func stopDownloads() async {
        await downloads.cancel(under: root.absoluteString)
    }

    // MARK: Internals

    /// Only what the planner needs (plan D8.2).
    static let propfind = """
        <?xml version="1.0" encoding="utf-8"?>
        <propfind xmlns="DAV:"><prop><resourcetype/><getcontentlength/><getlastmodified/><getetag/></prop></propfind>
        """

    /// A request for `path` with the credentials. `appending(path:)` percent-encodes what a path can't hold ("#",
    /// "?", "%", spaces).
    func request(_ path: RemotePath, directory: Bool) throws -> URLRequest {
        try HTTP.checkSecure(root)
        let url =
            path.isEmpty ? root : root.appending(path: path, directoryHint: directory ? .isDirectory : .notDirectory)
        var request = URLRequest(url: url)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.allowsExpensiveNetworkAccess = !wifiOnly
        return request
    }

    /// Names one version of one file for `DownloadSession`: its address, size, date and ETag.
    func key(for entry: RemoteEntry) throws -> String {
        let url = try request(entry.path, directory: false).url?.absoluteString ?? entry.path
        return [url, String(entry.size), String(entry.modified.timeIntervalSinceReferenceDate), entry.etag ?? ""]
            .joined(separator: "\n")
    }

    static func check(_ status: Int?, expected: Int) throws {
        guard let status else { throw WebDAVError.invalidResponse }
        switch status {
        case expected: return
        case 401: throw RemoteSourceError.unauthorized
        default: throw HTTPError.status(status)
        }
    }

    /// The entries of a `207 Multi-Status` body, with paths relative to `root`. A response outside `root` is skipped.
    func entries(in data: Data) throws -> [RemoteEntry] {
        let reader = MultiStatusReader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        guard parser.parse() else { throw WebDAVError.invalidResponse }

        let rootPath = root.path(percentEncoded: false)
        let dates = DateFormatter()  // RFC 1123, as HTTP dates are: "Tue, 01 Dec 2026 16:39:36 GMT"
        dates.locale = Locale(identifier: "en_US_POSIX")
        dates.timeZone = TimeZone(identifier: "GMT")
        dates.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return reader.responses.compactMap { response in
            // An absolute path ("/music/a%20b.flac") or a full URL, decoded before comparing (plan D9).
            guard let url = URL(string: response.href, relativeTo: root)?.absoluteURL, url.host() == root.host(),
                case let path = url.path(percentEncoded: false), path.hasPrefix(rootPath)
            else { return nil }
            return RemoteEntry(
                path: path.dropFirst(rootPath.count).trimmingCharacters(in: ["/"]),
                isDirectory: response.isCollection,
                size: response.length.flatMap { Int64($0) }.map { max(0, $0) } ?? 0,
                // A server without dates: every listing reads the same, so nothing looks changed by it.
                modified: response.modified.flatMap(dates.date) ?? .distantPast,
                etag: response.etag)
        }
    }
}

/// Why a WebDAV request failed, besides `RemoteSourceError` (a wrong password, no connection) and `HTTPError`.
public enum WebDAVError: Error, Equatable {
    /// Not HTTP, or not a WebDAV listing.
    case invalidResponse
}

/// Collects each `<response>` of a multistatus body. Elements are matched by local name in the `DAV:` namespace,
/// whatever prefix the server uses (`D:`, `d:`, `lp1:` or none). An empty property (listed as missing) reads as nil.
final class MultiStatusReader: NSObject, XMLParserDelegate {
    struct Response {
        var href = ""
        var isCollection = false
        var length: String?
        var modified: String?
        var etag: String?
    }

    private(set) var responses: [Response] = []
    private var current: Response?
    private var text = ""

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String] = [:]
    ) {
        guard namespaceURI == "DAV:" else { return }
        text = ""
        if name == "response" { current = Response() }
        if name == "collection" { current?.isCollection = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard namespaceURI == "DAV:" else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        switch name {
        case "href": current?.href = value
        case "getcontentlength": current?.length = value.isEmpty ? nil : value
        case "getlastmodified": current?.modified = value.isEmpty ? nil : value
        case "getetag": current?.etag = value.isEmpty ? nil : value
        case "response":
            if let current { responses.append(current) }
            current = nil
        default: break
        }
    }
}
