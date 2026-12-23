import Foundation
import Testing
@testable import AidesDesktop

struct ComponentAccountChannelTests {
    @Test func credentialsAndEndpointMustBelongToTheSelectedSession() throws {
        let device = UUID()
        let paired = AccountCredential(token: "synthetic", deviceID: device)
        let local = ServerClient(endpoint: try ServerEndpoint(ServerEndpoint.localAddress), credential: paired)
        let remote = ServerClient(endpoint: try ServerEndpoint("https://workspace.example"), credential: paired)
        #expect(ComponentAccountChannel(client: local, device: device, local: true) == .local)
        #expect(ComponentAccountChannel(client: remote, device: device, local: false) == .remote)
        #expect(ComponentAccountChannel(client: local, device: device, local: false) == nil)
        #expect(ComponentAccountChannel(client: remote, device: device, local: true) == nil)
        #expect(ComponentAccountChannel(client: remote, device: UUID(), local: false) == nil)
        #expect(ComponentAccountChannel(client: remote, device: nil, local: false) == nil)
        let unpaired = ServerClient(endpoint: remote.endpoint)
        #expect(ComponentAccountChannel(client: unpaired, device: device, local: false) == nil)
        #expect(throws: ServerError.self) { try ServerEndpoint("http://workspace.example") }
    }
}
