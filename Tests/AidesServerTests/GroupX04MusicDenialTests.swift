#if DEBUG
import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesServer

struct GroupX04MusicDenialTests {
    /// The transport redirects *every* service target to this isolated local
    /// socket. A queued TCP connection is a failure even if TLS never succeeds.
    @Test func forgedHistoryCallsNeverReachTransportOrCredentials() async throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        try #require(listener >= 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var size = socklen_t(address.sin_len)
        let ready = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, size) == 0 && getsockname(listener, $0, &size) == 0
            }
        }
        try #require(ready && listen(listener, 1) == 0)
        let transport = ServiceTransport(loopbackTestAnchor: Data(), port: Int(address.sin_port.bigEndian))
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.path])
        let store = try await AidesService(host: host).store
        let binding = ComponentBinding(area: UUID(), component: UUID().uuidString, kind: .connector, entry: "music")
        let routes = ServiceHost.adapters.flatMap { $0.routes }
        for profile in ["lastfm", "lastfmagent", "oauth.lastfm", "oauth.v2.lastfm", "oauth.v2.lastfmagent"] {
            #expect(ComponentServiceSource.source(profile) == nil)
            #expect(DataPurposePolicy.sensitivity(for: profile).isEmpty)
            #expect(!routes.contains { $0.profile == profile })
            for operation in ["recent", "getrecenttracks", "scrobble"] {
                #expect(AppleRoute.resolve(profile: "apple.music", operation: operation) == nil)
                let request = HostRequest(input: .object([:]),
                    operation: .object(["id": .string(operation), "connection": .string("lastfm")]),
                    execution: .null, settings: .object(["connection": .id(UUID())]),
                    action: "read", capability: "service", caller: "view", profile: profile,
                    binding: binding, device: UUID(), id: UUID(), target: nil, directory: nil,
                    host: host, store: store, selector: "lastfm", localModel: nil,
                    conditional: nil, check: {}, credential: {
                        Issue.record("A disabled source attempted to read a credential")
                        throw ComponentAdapterError.invalid
                    })
                let error: ComponentAdapterError = profile.hasPrefix("oauth.") ? .denied : .unavailable
                await #expect(throws: error) { try await ServiceHost.execute(request, transport: transport) }
            }
        }
        var probe = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        let connections = poll(&probe, 1, 0)
        #expect(connections == 0)
        #expect(await store.snapshot().components.connections.isEmpty)
    }
}
#endif
