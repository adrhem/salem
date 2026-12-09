import Foundation
import SalemCore
import SalemSourceHTTP
import Synchronization
import Testing

@testable import SalemSourceWebDAV

/// Packages through a WebDAV folder (plan D31), on a server in memory that keeps what's put in it.
struct WebDAVPackagesTests {
    final class Disk: Sendable {
        let files = Mutex<[String: Data]>([:])
        let methods = Mutex<[String]>([])
    }

    let disk = Disk()

    func server(readOnly: Bool = false) -> WebDAVSource {
        let host = FakeWebDAV.serve { [disk] request in
            let path = request.url!.path(percentEncoded: false)
            disk.methods.withLock { $0.append(request.httpMethod!) }
            switch request.httpMethod {
            case "MKCOL": return disk.files.withLock { $0[path] != nil } ? (405, Data()) : (201, Data())
            case "PUT" where readOnly: return (403, Data())
            case "PUT":
                disk.files.withLock { $0[path] = request.bodyData }
                return (201, Data())
            case "MOVE":
                let destination = URL(string: request.value(forHTTPHeaderField: "Destination")!)!
                disk.files.withLock { $0[destination.path(percentEncoded: false)] = $0.removeValue(forKey: path) }
                return (201, Data())
            case "GET": return disk.files.withLock { $0[path] }.map { (200, $0) } ?? (404, Data())
            case "PROPFIND":
                let names = disk.files.withLock { Array($0.keys) }.filter { $0.hasPrefix(path) && $0 != path }
                guard !names.isEmpty else { return (404, Data()) }
                let responses = ([path] + names).map { name in
                    "<D:response><D:href>\(name)</D:href><D:propstat><D:prop><D:resourcetype>"
                        + (name.hasSuffix("/") ? "<D:collection/>" : "") + "</D:resourcetype></D:prop>"
                        + "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                }
                return (207, Data(("<D:multistatus xmlns:D=\"DAV:\">" + responses.joined() + "</D:multistatus>").utf8))
            default: return (400, Data())
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeWebDAV.self]
        return WebDAVSource(
            root: URL(string: "https://\(host)/music")!, user: "app", password: "secret",
            session: URLSession(configuration: configuration),
            downloads: DownloadSession(configuration: configuration, staging: URL.temporaryDirectory))
    }

    @Test func eachDeviceLeavesItsPackageAndReadsTheOthers() async throws {
        let packages = WebDAVPackages(server: server())
        #expect(try await packages.read().isEmpty)
        let (phone, mac) = (UUID(), UUID())
        try await packages.write(Data("phone".utf8), of: phone)
        try await packages.write(Data("mac".utf8), of: mac)
        try await packages.write(Data("phone 2".utf8), of: phone)
        #expect(try await packages.read() == [phone: Data("phone 2".utf8), mac: Data("mac".utf8)])
        // Uploaded beside its place, then moved in: a reader never sees half of one.
        #expect(disk.methods.withLock { $0 }.filter { $0 == "PUT" || $0 == "MOVE" }.prefix(2) == ["PUT", "MOVE"])
        #expect(disk.files.withLock { $0.keys.filter { $0.hasSuffix(".part") } }.isEmpty)
    }

    @Test func aReadOnlyServerSaysSo() async throws {
        await #expect(throws: HTTPError.status(403)) {
            try await WebDAVPackages(server: server(readOnly: true)).write(Data(), of: UUID())
        }
    }
}

extension URLRequest {
    /// The body as a `URLProtocol` gets it: a stream.
    fileprivate var bodyData: Data {
        guard let stream = httpBodyStream else { return httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
