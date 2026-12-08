import Foundation
import SalemCore
import Testing

@testable import SalemSourceHTTP

struct HTTPTests {
    /// URLSession ends a cancelled task with `URLError.cancelled`: a cancellation, not a file the server failed to send
    /// (that would be remembered as the file's failure).
    @Test func aCancelledRequestIsACancellation() async {
        await #expect(throws: CancellationError.self) { try await HTTP.reaching { throw URLError(.cancelled) } }
        await #expect(throws: RemoteSourceError.unreachable) {
            try await HTTP.reaching { throw URLError(.timedOut) }
        }
    }

    @Test func plainHTTPOnlyOnTheLocalNetwork() {
        let local = [
            "http://192.168.1.20:8080/", "http://10.0.0.5/", "http://172.20.1.1/", "http://127.0.0.1/",
            "http://169.254.3.4/", "http://nas.local/music", "http://nas:8080/", "http://localhost/",
            "http://[fe80::1%25en0]/", "http://[fd12::1]/", "http://[::1]/",
        ]
        let remote = [
            "http://8.8.8.8/", "http://172.32.0.1/", "http://music.example.com/", "http://[2001:db8::1]/",
            "https://192.168.1.20/",  // https needs no exception
        ]
        for address in local { #expect(HTTP.isOnLocalNetwork(URL(string: address)!), "\(address)") }
        for address in remote { #expect(!HTTP.isOnLocalNetwork(URL(string: address)!), "\(address)") }
    }
}
