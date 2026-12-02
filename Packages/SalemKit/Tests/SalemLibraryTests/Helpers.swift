import SalemCore

extension Folder {
    /// A folder of the Documents source: the first one a test database gets, so its ID is 1.
    static func documents(_ path: String) -> Folder {
        Folder(sourceID: 1, path: path)
    }
}
