import Foundation
import SalemCore
import SalemSourceHTTP

/// Devices' `.salem` packages in a folder of a WebDAV server (plan D31), `Salem/devices` under a source's address by
/// default: one per device, named by its ID. A package is uploaded beside its place and moved into it, as a `MOVE` is
/// atomic: a device reading meanwhile gets the whole old one or the whole new one. Writing needs a server that lets
/// the user write; a read-only one answers `403` or `405`.
public struct WebDAVPackages: DevicePackages {
    public let server: WebDAVSource
    public let folder: RemotePath

    public init(server: WebDAVSource, folder: RemotePath = "Salem/devices") {
        self.server = server
        self.folder = folder
    }

    public func read() async throws -> [UUID: Data] {
        let entries: [RemoteEntry]
        do {
            entries = try await server.list(folder)
        } catch HTTPError.status(404) {
            return [:]  // no device has synced here yet
        }
        var packages: [UUID: Data] = [:]
        for entry in entries where !entry.isDirectory {
            let name = (entry.path as NSString).lastPathComponent
            guard name.hasSuffix(".salem"), let device = UUID(uuidString: String(name.dropLast(6))) else { continue }
            packages[device] = try await server.data(at: entry.path)
        }
        return packages
    }

    public func write(_ package: Data, of device: UUID) async throws {
        var parent = ""
        for part in folder.split(separator: "/") {
            parent = parent.isEmpty ? String(part) : "\(parent)/\(part)"
            try await server.makeFolder(parent)
        }
        let path = "\(folder)/\(device.uuidString).salem"
        try await server.upload(package, to: path + ".part")
        try await server.move(path + ".part", to: path)
    }
}

extension WebDAVSource {
    /// A small file, whole: `GET` outside the background session.
    func data(at path: RemotePath) async throws -> Data {
        let request = try request(path, directory: false)
        let (data, response) = try await HTTP.reaching { try await session.data(for: request) }
        try Self.check((response as? HTTPURLResponse)?.statusCode, expected: 200)
        return data
    }

    /// `MKCOL`; a folder already there (`405`) is fine.
    func makeFolder(_ path: RemotePath) async throws {
        var request = try request(path, directory: true)
        request.httpMethod = "MKCOL"
        let (_, response) = try await HTTP.reaching { try await session.data(for: request) }
        try Self.check((response as? HTTPURLResponse)?.statusCode, expected: 201, 405)
    }

    func upload(_ data: Data, to path: RemotePath) async throws {
        var request = try request(path, directory: false)
        request.httpMethod = "PUT"
        request.httpBody = data
        let (_, response) = try await HTTP.reaching { try await session.data(for: request) }
        try Self.check((response as? HTTPURLResponse)?.statusCode, expected: 200, 201, 204)
    }

    /// `MOVE`, replacing what's at `destination`.
    func move(_ path: RemotePath, to destination: RemotePath) async throws {
        var request = try request(path, directory: false)
        request.httpMethod = "MOVE"
        request.setValue(
            try self.request(destination, directory: false).url?.absoluteString, forHTTPHeaderField: "Destination")
        request.setValue("T", forHTTPHeaderField: "Overwrite")
        let (_, response) = try await HTTP.reaching { try await session.data(for: request) }
        try Self.check((response as? HTTPURLResponse)?.statusCode, expected: 201, 204)
    }
}
