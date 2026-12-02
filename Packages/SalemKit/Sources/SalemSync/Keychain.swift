import Foundation
import Security

/// Server passwords in the Keychain (plan D8.11): one internet password per server address and user.
///
/// Readable after the first unlock, so a sync or a CarPlay launch with the phone locked still reaches the server.
/// Kept on this device only: like the library, which isn't in backups, it isn't carried to another phone.
public struct Keychain: Sendable {
    public init() {}

    /// Nil when none is stored.
    public func password(for server: URL, user: String) throws -> String? {
        var query = Self.item(server, user)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return String(decoding: data, as: UTF8.self)
    }

    /// Stores `password`, replacing the one stored for that server and user.
    public func setPassword(_ password: String, for server: URL, user: String) throws {
        let data = Data(password.utf8)
        var status = SecItemUpdate(Self.item(server, user) as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = Self.item(server, user)
            item[kSecValueData] = data
            item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    /// Removes the password for that server and user, if there is one.
    public func deletePassword(for server: URL, user: String) throws {
        let status = SecItemDelete(Self.item(server, user) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    /// What identifies the item: host, port, path and user.
    private static func item(_ server: URL, _ user: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassInternetPassword,
            kSecAttrProtocol: server.scheme == "http" ? kSecAttrProtocolHTTP : kSecAttrProtocolHTTPS,
            kSecAttrServer: server.host() ?? "",
            kSecAttrPort: server.port ?? (server.scheme == "http" ? 80 : 443),
            kSecAttrPath: server.path(),
            kSecAttrAccount: user,
        ]
    }
}

/// A Keychain call failed; `status` is the Security framework's code.
public struct KeychainError: Error, CustomStringConvertible {
    public let status: OSStatus

    public var description: String {
        let message = SecCopyErrorMessageString(status, nil).map { $0 as String } ?? "unknown error"
        return "Keychain error \(status): \(message)"
    }
}
