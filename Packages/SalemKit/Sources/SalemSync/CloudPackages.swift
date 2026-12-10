import CloudKit
import Foundation
import SalemCore

/// Devices' `.salem` packages in the user's iCloud (plan D31): one record per device, named by its ID, in a zone of the
/// app's container's private database, which only the user's Apple Account reads. The package is the record's asset:
/// a record's own fields hold 1 MB at most. A record is saved whole or not at all.
///
/// Not `CKSyncEngine`: it syncs records one by one with change tokens and state to keep, where devices here read every
/// package and write their own, as through a WebDAV folder. A database subscription sends the pushes that make a change
/// arrive in seconds.
public struct CloudPackages: DevicePackages {
    static let zone = CKRecordZone.ID(zoneName: "Devices")
    static let recordType = "DevicePackage"
    /// The silent push's subscription: the app syncs when one with this ID arrives.
    public static let subscriptionID = "devices"

    let database: CKDatabase

    /// The default container, `iCloud.<bundle ID>`, as the entitlements name it.
    public init(container: CKContainer = .default()) {
        database = container.privateCloudDatabase
    }

    public func read() async throws -> [UUID: Data] {
        var packages: [UUID: Data] = [:]
        var token: CKServerChangeToken?
        var more = true
        while more {
            let changes:
                (
                    modificationResultsByID: [CKRecord.ID: Result<CKDatabase.RecordZoneChange.Modification, any Error>],
                    deletions: [CKDatabase.RecordZoneChange.Deletion], changeToken: CKServerChangeToken,
                    moreComing: Bool
                )
            do {
                // Every record of the zone, without a query: a query needs an index set up by hand in the console.
                changes = try await database.recordZoneChanges(inZoneWith: Self.zone, since: token)
            } catch let error as CKError where error.code == .zoneNotFound {
                return [:]  // no device has synced here yet
            }
            for result in changes.modificationResultsByID.values {
                if let (device, data) = try Self.package(in: result.get().record) { packages[device] = data }
            }
            (token, more) = (changes.changeToken, changes.moreComing)
        }
        return packages
    }

    public func write(_ package: Data, of device: UUID) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).salem")
        try package.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let record = Self.record(of: device, file: file)
        do {
            try await save(record)
        } catch let error as CKError where error.code == .zoneNotFound {
            try await makeZone()  // first here, or deleted with the user's iCloud data
            try await save(record)
        }
    }

    /// Makes the zone, and the subscription whose silent pushes tell this device another one wrote. Once per device:
    /// both stay in iCloud.
    public func subscribe() async throws {
        try await makeZone()
        let subscription = CKDatabaseSubscription(subscriptionID: Self.subscriptionID)
        let notification = CKSubscription.NotificationInfo()
        notification.shouldSendContentAvailable = true
        subscription.notificationInfo = notification
        _ = try await database.modifySubscriptions(saving: [subscription], deleting: [])
    }

    private func makeZone() async throws {
        _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: Self.zone)], deleting: [])
    }

    /// Saved over whatever is there: only this device writes its record.
    private func save(_ record: CKRecord) async throws {
        let (saved, _) = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
        for result in saved.values { _ = try result.get() }
    }

    static func record(of device: UUID, file: URL) -> CKRecord {
        let record = CKRecord(
            recordType: recordType, recordID: CKRecord.ID(recordName: device.uuidString, zoneID: zone))
        record["package"] = CKAsset(fileURL: file)
        return record
    }

    /// The device and package a record holds; nil for another kind of record, or one without its file.
    static func package(in record: CKRecord) throws -> (UUID, Data)? {
        guard record.recordType == recordType, let device = UUID(uuidString: record.recordID.recordName),
            let url = (record["package"] as? CKAsset)?.fileURL
        else { return nil }
        return (device, try Data(contentsOf: url))
    }
}
