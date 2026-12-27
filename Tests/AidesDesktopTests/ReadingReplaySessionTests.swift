#if DEBUG
import Foundation
import Testing
@testable import AidesDesktop

@Test func readingReplayStreamTransportStaysOnIsolatedLoopbackPeer() async throws {
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let local = try ServerEndpoint("https://127.0.0.1:53371")
    let remote = try ServerEndpoint("https://reading.example.invalid")
    let (loopback, other) = ServerClient.$testSession.withValue(session) {
        (ServerClient(endpoint: local), ServerClient(endpoint: remote))
    }
    // Simulate a SwiftUI view starting a task after the fixture's scope ends.
    // Exercise the session selection without issuing any network requests.
    let isolated = await Task.detached {
        loopback.streamSession === session && other.streamSession !== session
            && ServerClient(endpoint: local).streamSession !== session
    }.value
    #expect(isolated)
}
#endif
