import Foundation
import SalemCore
import Testing

@testable import SalemLibrary

extension Folder {
    /// A folder of the Documents source: the first one a test database gets, so its ID is 1.
    static func documents(_ path: String) -> Folder {
        Folder(sourceID: 1, path: path)
    }
}

extension LibraryDatabase {
    /// Stores `tracks` as files of a new Documents source, one path each: a track is in the library only while a path
    /// points to it.
    func insertFiles(_ tracks: [Track]) throws {
        try writer.write { db in
            var source = Source(kind: .documents, name: "Documents")
            try source.insert(db)
            for track in tracks {
                try Blob(id: track.blobID, size: 1, fileExtension: "m4a").insert(db)
                try track.insert(db)
                try SyncEntry(
                    sourceID: try #require(source.id), path: "\(track.blobID).m4a", size: 1, modified: .now,
                    blobID: track.blobID
                ).insert(db)
            }
        }
    }
}
