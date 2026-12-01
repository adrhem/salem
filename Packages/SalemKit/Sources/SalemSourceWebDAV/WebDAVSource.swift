import Foundation
import SalemCore

// SalemSourceWebDAV: the WebDAV RemoteSource backend.

/// A WebDAV server over HTTPS (plan D7), read only: `PROPFIND` to list a folder, `GET` to download a file.
///
/// Basic auth goes in every request from the first one, instead of waiting for a `401` challenge: a background
/// download can't answer a challenge while the app is suspended. HTTPS keeps it private, and an `http` address is
/// refused before anything is sent.
public struct WebDAVSource: RemoteSource {
    /// The folder the source's paths are relative to; always ends in "/".
    public let root: URL
    private let authorization: String
    private let session: URLSession

    public init(root: URL, user: String, password: String, session: URLSession = .shared) {
        self.root = root.path().hasSuffix("/") ? root : root.appending(path: "", directoryHint: .isDirectory)
        authorization = "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
        self.session = session
    }

    public func list(_ path: RemotePath) async throws -> [RemoteEntry] {
        var request = try request(path, directory: true)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.propfind.utf8)
        let (data, response) = try await Self.reaching { try await session.data(for: request) }
        try Self.check(response, expected: 207)
        return try entries(in: data).filter { $0.path != path }  // Depth 1 includes the folder itself
    }

    public func download(_ path: RemotePath, to local: URL) async throws {
        let request = try request(path, directory: false)
        let (file, response) = try await Self.reaching { try await session.download(for: request) }
        defer { try? FileManager.default.removeItem(at: file) }  // gone already once moved
        try Self.check(response, expected: 200)
        try? FileManager.default.removeItem(at: local)
        try FileManager.default.moveItem(at: file, to: local)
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
        guard root.scheme?.lowercased() == "https" else { throw WebDAVError.notHTTPS }
        let url =
            path.isEmpty ? root : root.appending(path: path, directoryHint: directory ? .isDirectory : .notDirectory)
        var request = URLRequest(url: url)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    static func check(_ response: URLResponse, expected: Int) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw WebDAVError.invalidResponse }
        switch status {
        case expected: return
        case 401: throw RemoteSourceError.unauthorized
        default: throw WebDAVError.status(status)
        }
    }

    /// Runs a request, reporting a connection failure as `RemoteSourceError.unreachable`.
    static func reaching<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as URLError where unreachable.contains(error.code) {
            throw RemoteSourceError.unreachable
        }
    }

    static let unreachable: Set<URLError.Code> = [
        .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
        .timedOut, .dataNotAllowed, .internationalRoamingOff,
    ]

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
                size: response.length.flatMap { Int64($0) } ?? 0,
                // A server without dates: every listing reads the same, so nothing looks changed by it.
                modified: response.modified.flatMap(dates.date) ?? .distantPast,
                etag: response.etag)
        }
    }
}

/// Why a WebDAV request failed, besides `RemoteSourceError` (a wrong password, no connection).
public enum WebDAVError: Error, Equatable {
    /// The address isn't `https`: credentials are never sent in clear text (plan D7).
    case notHTTPS
    /// Any other HTTP status: `403` (no permission), `404` (gone), `5xx` (server error)...
    case status(Int)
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
