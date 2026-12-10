import Foundation
import Testing

@testable import SalemSync

/// Against the real Keychain, on a made-up server address so nothing real is touched; it cleans up after itself.
/// macOS only: on iOS a test without a host app has no Keychain entitlement (-34018). The app, which has one, uses it
/// when a server is added (Phase 4, step 6).
#if os(macOS)
    struct KeychainTests {
        let keychain = Keychain(dataProtection: false)  // without the app's entitlements
        let server = URL(string: "https://salem-test-\(UUID().uuidString).invalid:8443/music/")!

        @Test func storesReplacesAndDeletesAPassword() throws {
            defer { try? keychain.deletePassword(for: server, user: "app") }
            #expect(try keychain.password(for: server, user: "app") == nil)

            try keychain.setPassword("first ✓", for: server, user: "app")
            try keychain.setPassword("second", for: server, user: "app")
            #expect(try keychain.password(for: server, user: "app") == "second")
            #expect(try keychain.password(for: server, user: "other") == nil)  // per user
            #expect(try keychain.password(for: server.appending(path: "x/"), user: "app") == nil)  // per address

            try keychain.deletePassword(for: server, user: "app")
            #expect(try keychain.password(for: server, user: "app") == nil)
            try keychain.deletePassword(for: server, user: "app")  // already gone: not an error
        }
    }
#endif
