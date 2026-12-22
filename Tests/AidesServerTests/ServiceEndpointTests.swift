import Foundation
import NIOCore
import Testing
@testable import AidesServer

struct ServiceEndpointTests {
    @Test func exactAuthority() throws {
        let dav = try ServiceEndpoint(bound: "https://files.example:8443/cloud/arc/", privateNetwork: false)
        let url = try dav.url(segments: ["资料 100%", "a?b"], query: [.init(name: "q", value: "a+b")])
        #expect(url.absoluteString == "https://files.example:8443/cloud/arc/%E8%B5%84%E6%96%99%20100%25/a%3Fb?q=a%2Bb")
        for raw in ["http://files.example:8443/cloud/arc/", "https://files.example/cloud/arc/",
                    "https://files.example:8443@evil.example/cloud/arc", "https://files.example:8443/cloud/archive",
                    "https://files.example:8443/cloud/arc#x", "https://files.example.evil:8443/cloud/arc/",
                    "https://files.example:8443/cloud/arc/../another", "https://files.example:8443/cloud/arc/%2E%2e",
                    "https://files.example:8443/cloud/arc/%252fetc", "https://files.example:8443/cloud/arc/%2F",
                    "https://files.example:8443/cloud/arc/%5c", "https://files.example:8443/cloud/arc//x",
                    "https://files.example:8443/cloud/arc/%00", "https://files.example:8443/cloud/arc/..;a"] {
            #expect(throws: ServiceTransportError.endpoint) { try dav.validate(raw) }
        }
    }

    @Test func protocols() throws {
        for raw in ["https://host.example/path", "imaps://imap.example:993", "smtp+starttls://smtp.example:587",
                    "smtps://smtp.example:465"] {
            _ = try ServiceEndpoint(official: raw)
        }
        for raw in ["imap://host.example:143", "smtp://host.example:25", "http://host.example",
                    "smtps://host.example:465/path", "imaps://host.example", "https://x.example:-1",
                    "https://x.example:65536", "https://x.example:0", "https://x.example?", "https://x.example:",
                    "https://user@host.example", "https://host%2eexample", "https://localhost", "https://127.1"] {
            #expect(throws: ServiceTransportError.self) { try ServiceEndpoint(official: raw) }
        }
    }

    @Test func networkBoundaries() throws {
        let addresses = try ["93.184.216.34", "192.168.241.199", "fdab::123"].map { try SocketAddress(ipAddress: $0, port: 443) }
        try ServiceAddress.verify([addresses[0]], privateNetwork: false)
        try ServiceAddress.verify([addresses[1], addresses[2]], privateNetwork: true)
        for isPrivate in [true, false] {
            #expect(throws: ServiceTransportError.address) { try ServiceAddress.verify(addresses, privateNetwork: isPrivate) }
            for literal in ["127.0.0.1", "0.0.0.0", "169.254.169.254", "100.100.100.200", "168.63.129.16",
                            "224.0.0.1", "[::ffff:127.0.0.1]", "[fd00:ec2::254]", "[fe80::1]", "[::1]",
                            "[64:ff9b::a9fe:a9fe]", "[2002:a9fe:a9fe::]"] {
                #expect(throws: ServiceTransportError.self) {
                    try ServiceEndpoint(bound: "https://" + literal, privateNetwork: isPrivate)
                }
            }
        }
    }

    @Test func rebinding() throws {
        let endpoint = try ServiceEndpoint(bound: "https://nas.test:8443/records", privateNetwork: true)
        let first = try SocketAddress(ipAddress: "192.168.241.199", port: 8443)
        let changed = try SocketAddress(ipAddress: "10.39.5.2", port: 8443)
        let publicIP = try SocketAddress(ipAddress: "93.184.216.34", port: 8443)
        #expect(try endpoint.select([first]) == first)
        let nextPage = endpoint
        #expect(throws: ServiceTransportError.address) { try nextPage.select([changed]) }
        #expect(throws: ServiceTransportError.address) { try nextPage.select([publicIP]) }
        #expect(throws: ServiceTransportError.address) { try nextPage.select([first, changed]) }
        #expect(throws: ServiceTransportError.address) {
            try nextPage.select([SocketAddress(ipAddress: "192.168.241.199", port: 443)])
        }
        #expect(try endpoint.select([first]) == first)
        let official = try ServiceEndpoint(official: "https://provider.test:8443/root")
        #expect(try official.select([publicIP]) == publicIP)
        #expect(throws: ServiceTransportError.address) { try official.select([first]) }
    }

    @Test func nextLink() throws {
        let graph = try ServiceEndpoint(official: "https://graph.example/v1.0")
        let start = try graph.url(segments: ["me", "messages"])
        var pages = ServicePagination(initial: start, maxPages: 3)
        for raw in ["https://evil.example/v1.0/me/messages", "https://graph.example/v1.0/me/contacts",
                    "https://graph.example/v1.0/me/messages/..", start.absoluteString] {
            #expect(throws: ServiceTransportError.self) { try pages.next(raw, on: graph) }
        }
        let raw = start.absoluteString + "?$skiptoken=s%2bY+2"
        #expect(try pages.next(raw, on: graph).absoluteString == raw)
        #expect(throws: ServiceTransportError.pagination) { try pages.next(raw, on: graph) }
        try pages.advance(cursor: "last")
        #expect(throws: ServiceTransportError.pagination) { try pages.advance(cursor: "overflow") }
    }
}
