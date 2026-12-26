import Foundation
import Testing
@testable import AidesServer

struct GroupH02GatewayTests {
    @Test func prolongedSessionsStayOnPublicDiscordGateway() throws {
        for url in ["https://gateway.discord.gg", "https://gateway-us-east1.discord.gg/"] {
            try ServiceTransport.requireDiscordGateway(ServiceEndpoint(official: url))
        }
        for url in ["https://gateway.discord.gg:8443", "https://gateway.discord.gg/api",
                    "https://gateway.discord.gg.evil.example", "https://gateway.other.discord.gg",
                    "https://discord.com", "imaps://gateway.discord.gg:443"] {
            let endpoint = try ServiceEndpoint(official: url)
            #expect(throws: ServiceTransportError.endpoint) { try ServiceTransport.requireDiscordGateway(endpoint) }
        }
        let local = try ServiceEndpoint(bound: "https://gateway.discord.gg", privateNetwork: true)
        #expect(throws: ServiceTransportError.endpoint) { try ServiceTransport.requireDiscordGateway(local) }
    }
}
