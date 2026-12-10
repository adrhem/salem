import CloudKit
import Foundation
import Testing

@testable import SalemSync

/// A device's package as an iCloud record and back (plan D31), without iCloud: the rest is `DevicePackages`'.
struct CloudPackagesTests {
    @Test func aRecordHoldsADevicesPackage() throws {
        let (device, package) = (UUID(), Data("a package".utf8))
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).salem")
        try package.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let record = CloudPackages.record(of: device, file: file)
        let read = try #require(try CloudPackages.package(in: record))
        #expect(read.0 == device && read.1 == package)
        #expect(try CloudPackages.package(in: CKRecord(recordType: "Other", recordID: record.recordID)) == nil)
    }
}
