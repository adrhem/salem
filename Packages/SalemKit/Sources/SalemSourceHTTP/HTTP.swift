import Foundation
import Network
import SalemCore

// SalemSourceHTTP: what every HTTP backend (`SalemSource*`) shares (plan D29): the background download session, the
// local-network rule for plain `http` (plan D7) and how a failed request is reported.

public enum HTTP {
    /// Plain `http` is fine here (plan D7): `http` to a private, link-local or loopback IP, a `.local` name, or a name
    /// without a dot (`nas`, `localhost`). The same set iOS lets through with `NSAllowsLocalNetworking`.
    public static func isOnLocalNetwork(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http", var host = url.host(percentEncoded: false)?.lowercased() else {
            return false
        }
        host = String(host.trimmingCharacters(in: ["[", "]"]).prefix { $0 != "%" })  // IPv6 brackets, zone
        if let ip = IPv4Address(host) {
            let (a, b) = (ip.rawValue[0], ip.rawValue[1])
            return a == 10 || a == 127 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
                || (a == 169 && b == 254)
        }
        if let ip = IPv6Address(host) {
            return ip.isLoopback || ip.isLinkLocal || ip.rawValue[0] & 0xfe == 0xfc  // fc00::/7, unique local
        }
        // ponytail: a name without a dot is taken as local, as ATS does; a DNS search domain could resolve it to a
        // public address, and credentials would cross the internet in clear text. Exact: check the resolved address.
        return host.hasSuffix(".local") || !host.contains(".")
    }

    /// Throws `HTTPError.notHTTPS` unless `url` may be reached: `https`, or `http` on the local network.
    public static func checkSecure(_ url: URL) throws {
        guard url.scheme?.lowercased() == "https" || isOnLocalNetwork(url) else { throw HTTPError.notHTTPS }
    }

    /// Runs a request, reporting a connection failure as `RemoteSourceError.unreachable`.
    public static func reaching<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as URLError where unreachable.contains(error.code) {
            throw RemoteSourceError.unreachable
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()  // URLSession's word for a cancelled task: not the file's fault, nor the server's
        }
    }

    /// `request` with a `Range` header, in the foreground: a few bytes for a track's tags (plan D25). A server that
    /// ignores the header answers `200` with the whole file, which is dropped as soon as its status is seen; a `200`
    /// with a small JSON body goes to `refused` first, for a server that reports its errors that way (Subsonic). Any
    /// other status goes to `check`, which throws unless it's `206`. The bytes as they came: the caller checks the
    /// count.
    public static func read(
        _ request: URLRequest, range: Range<Int64>, session: URLSession, check: (Int?) throws -> Void,
        refused: ((Data) throws -> Void)? = nil
    ) async throws -> Data {
        var request = request
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        return try await reaching {
            let (bytes, response) = try await session.bytes(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode
            if status == 200 {
                if let refused, response.mimeType?.contains("json") == true {
                    var body = Data()
                    for try await byte in bytes {
                        body.append(byte)
                        if body.count > 64 * 1024 { break }
                    }
                    try refused(body)
                }
                throw HTTPError.noRanges
            }
            try check(status)
            var data = Data(capacity: range.count)
            for try await byte in bytes { data.append(byte) }
            return data
        }
    }

    static let unreachable: Set<URLError.Code> = [
        .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
        .timedOut, .dataNotAllowed, .internationalRoamingOff,
    ]
}

/// Why an HTTP request failed, whatever the protocol on top, besides `RemoteSourceError` (a wrong password, no
/// connection).
public enum HTTPError: Error, Equatable {
    /// The address is `http` and not on the local network: credentials never cross the internet in clear text
    /// (plan D7).
    case notHTTPS
    /// Any other HTTP status: `403` (no permission), `404` (gone), `5xx` (server error)...
    case status(Int)
    /// It sends whole files only: tags can't be read without downloading.
    case noRanges
}
