import Compression
import Foundation

/// The zip a `.salem` package is (plan D31): what Finder, `unzip` and any zip tool open. Writes DEFLATE through
/// Foundation, so there's no dependency; reads what those tools write, data descriptors included.
///
/// ponytail: no zip64, so at most 65,535 entries and 4 GB; a package is a few JSON parts. Encrypted entries and
/// methods other than stored and DEFLATE are refused.
public enum ZipArchive {
    public enum Failure: Error, Equatable {
        case notAZip
        case unsupported
        case corrupt
    }

    /// A zip of `files`, in their order, each deflated unless that doesn't make it smaller. The same files make the
    /// same bytes: every entry carries 1980-01-01 as its date.
    public static func archive(_ files: [(path: String, data: Data)]) -> Data {
        precondition(files.count < 0xFFFF, "a zip without zip64 holds 65,535 entries")
        var out = Data()
        var directory = Data()
        for (path, data) in files {
            let name = Data(path.utf8)
            let deflated = data.isEmpty ? nil : try? (data as NSData).compressed(using: .zlib) as Data
            let (method, body): (UInt16, Data) =
                if let deflated, deflated.count < data.count { (8, deflated) } else { (0, data) }
            let offset = out.count
            precondition(offset + body.count + name.count + 30 < 0xFFFF_FFFF, "a zip without zip64 holds 4 GB")
            // version 2.0, UTF-8 names, method, time 00:00, date 1980-01-01, CRC, sizes, name length
            let fields: [any FixedWidthInteger] = [
                UInt16(20), UInt16(0x0800), method, UInt16(0), UInt16(0x21),
                crc32(data), UInt32(body.count), UInt32(data.count), UInt16(name.count), UInt16(0),
            ]
            out.append(little: UInt32(0x0403_4b50))
            for field in fields { out.append(little: field) }
            out.append(name)
            out.append(body)
            directory.append(little: UInt32(0x0201_4b50))
            directory.append(little: UInt16(0x0314))  // made by Unix, so the permissions below count
            for field in fields { directory.append(little: field) }
            // comment length, disk, internal attributes, external ones (a file, rw-r--r--), offset of the local header
            for field: any FixedWidthInteger in [
                UInt16(0), UInt16(0), UInt16(0), UInt32(0o100644) << 16, UInt32(offset),
            ] {
                directory.append(little: field)
            }
            directory.append(name)
        }
        let directoryOffset = out.count
        out.append(directory)
        out.append(little: UInt32(0x0605_4b50))
        for field: any FixedWidthInteger in [
            UInt16(0), UInt16(0), UInt16(files.count), UInt16(files.count),
            UInt32(directory.count), UInt32(directoryOffset), UInt16(0),
        ] {
            out.append(little: field)
        }
        return out
    }

    /// The files in a zip by path, only those `named` when given; folders aren't entries of their own. Every file is
    /// checked against its CRC. A zip may come from anyone (AirDrop): a file is refused past `maxSize`, and inflating
    /// stops at the size it claims, so a small zip can't fill the memory.
    public static func files(
        in zip: Data, named names: Set<String>? = nil, maxSize: Int = 256 << 20
    ) throws(Failure) -> [String: Data] {
        let bytes = [UInt8](zip)
        // The end of central directory record: 22 bytes, then a comment of up to 65,535.
        guard bytes.count >= 22,
            let end = stride(from: bytes.count - 22, through: max(0, bytes.count - 22 - 0xFFFF), by: -1)
                .first(where: { bytes.uint32(at: $0) == 0x0605_4b50 })
        else { throw .notAZip }
        let count = Int(bytes.uint16(at: end + 10))
        let directorySize = bytes.uint32(at: end + 12)
        let directoryOffset = bytes.uint32(at: end + 16)
        guard count != 0xFFFF, directorySize != 0xFFFF_FFFF, directoryOffset != 0xFFFF_FFFF else {
            throw .unsupported  // zip64
        }
        var files: [String: Data] = [:]
        var at = Int(directoryOffset)
        for _ in 0..<count {
            guard at + 46 <= bytes.count, bytes.uint32(at: at) == 0x0201_4b50 else { throw .corrupt }
            let flags = bytes.uint16(at: at + 8)
            let method = bytes.uint16(at: at + 10)
            let crc = bytes.uint32(at: at + 16)
            let compressedSize = Int(bytes.uint32(at: at + 20))
            let size = Int(bytes.uint32(at: at + 24))
            let nameLength = Int(bytes.uint16(at: at + 28))
            let skipped = Int(bytes.uint16(at: at + 30)) + Int(bytes.uint16(at: at + 32))
            let local = Int(bytes.uint32(at: at + 42))
            guard at + 46 + nameLength <= bytes.count,
                let path = String(bytes: bytes[at + 46..<at + 46 + nameLength], encoding: .utf8)
            else { throw .corrupt }
            at += 46 + nameLength + skipped
            if path.hasSuffix("/") || names.map({ !$0.contains(path) }) == true { continue }
            guard files[path] == nil else { throw .corrupt }  // two entries by one name
            guard flags & 1 == 0, size <= maxSize else { throw .unsupported }  // encrypted, or too big
            guard local + 30 <= bytes.count, bytes.uint32(at: local) == 0x0403_4b50 else { throw .corrupt }
            let start = local + 30 + Int(bytes.uint16(at: local + 26)) + Int(bytes.uint16(at: local + 28))
            guard start + compressedSize <= bytes.count else { throw .corrupt }
            let body = Data(bytes[start..<start + compressedSize])
            let data: Data
            switch method {
            case 0: data = body
            case 8 where size == 0: data = Data()
            case 8: data = try inflate(body, size: size)
            default: throw .unsupported
            }
            guard data.count == size, crc32(data) == crc else { throw .corrupt }
            files[path] = data
        }
        return files
    }

    /// Raw DEFLATE, up to `size` bytes: more is a lie about the size.
    private static func inflate(_ body: Data, size: Int) throws(Failure) -> Data {
        var inflated = Data(capacity: size)
        do {
            let filter = try OutputFilter(.decompress, using: .zlib) { chunk in
                guard let chunk else { return }
                guard inflated.count + chunk.count <= size else { throw Failure.corrupt }
                inflated.append(chunk)
            }
            try filter.write(body)
            try filter.finalize()
        } catch {
            throw .corrupt
        }
        return inflated
    }

    static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { crc, byte in crcTable[Int(UInt8(truncatingIfNeeded: crc) ^ byte)] ^ (crc >> 8) }
    }

    private static let crcTable: [UInt32] = (0..<256).map { n in
        (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }
}

extension Data {
    fileprivate mutating func append(little value: some FixedWidthInteger) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

extension [UInt8] {
    fileprivate func uint16(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }

    fileprivate func uint32(at offset: Int) -> UInt32 {
        UInt32(uint16(at: offset)) | UInt32(uint16(at: offset + 2)) << 16
    }
}
