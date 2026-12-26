import Foundation
import NIOCore
import Testing
@testable import AidesServer

struct GroupH02siteTests {
    private let deployment = "https://cloud.example:8443/tenant"

    @Test func deploymentScopeAndDirectories() throws {
        let site = try ServiceInstance(bound: deployment, privateNetwork: false)
        try site.requireBase(deployment + "/")
        let root = try site.match("remote.php/dav/", path: ["remote.php", "dav"], trailingSlash: true)
        #expect(root.absoluteString == deployment + "/remote.php/dav/")
        let file = try site.resolve("files/id@example/%E8%B5%84%E6%96%99%201.txt", relativeTo: root)
        #expect(file.lastPathComponent == "资料 1.txt")
        #expect(try site.resolve("two.txt", relativeTo: file).absoluteString ==
                deployment + "/remote.php/dav/files/id@example/two.txt")
        #expect(try site.resolve("/tenant/remote.php/dav/") == root)
        #expect(try site.resolve(root.absoluteString) == root)
        #expect(throws: ServiceTransportError.self) { try site.requireBase(root.absoluteString) }
        #expect(throws: ServiceTransportError.self) { try site.match("admin", path: ["login"]) }
        #expect(throws: ServiceTransportError.self) {
            try site.resolve("login", relativeTo: URL(string: "https://other.example/tenant/")!)
        }
        let standard = try ServiceInstance(bound: "https://cloud.example/", privateNetwork: false)
        try standard.requireBase("https://CLOUD.example:443")
        #expect(try standard.resolve("index.php").absoluteString == "https://cloud.example/index.php")
    }

    @Test func refusesInvalidDeploymentsAndCrossTenantReferences() throws {
        for address in ["http://cloud.example", "smtps://cloud.example:465", "https://cloud.example:0",
                        "https://name@cloud.example", "https://cloud.example/tenant?", "https://cloud.example/a#",
                        "https://cloud.invalid", "https://api.zotero.org", "https://cloud.example/%2e",
                        "https://cloud.example/path%2Fid", "https://cloud.local"] {
            #expect(throws: ServiceTransportError.self) {
                try ServiceInstance(bound: address, privateNetwork: false)
            }
        }
        let site = try ServiceInstance(bound: deployment, privateNetwork: false)
        for ref in ["", "//cloud.example:8443/tenant", "//other.example/", "/tenant2/x", "/%74enant/",
                    "http://cloud.example:8443/tenant", "https://cloud.example/tenant", "ftp:read",
                    "https://someone@cloud.example:8443/tenant", "https://other.example:8443/tenant",
                    "https://cloud.example:8443/tenant/../tenant/x", "/tenant/a/./b", "a//b",
                    "./dav", "../tenant/login", "%2e%2E/x", "a/%252F/b", "a%5c..", "%00", "a;%2e",
                    "x#part", "x?token=y", "x%EF%BB%BF", "a\u{000a}b", "a b"] {
            #expect(throws: ServiceTransportError.self) { try site.resolve(ref) }
        }
    }

    @Test func privateNetworkRequiresExplicitBindingAndPreservesPin() throws {
        for flag in [true, false] {
            for address in ["127.0.0.1", "169.254.169.254", "[::1]", "[fd00:ec2::254]", "0.0.0.0"] {
                #expect(throws: ServiceTransportError.self) {
                    try ServiceInstance(bound: "https://" + address, privateNetwork: flag)
                }
            }
        }
        #expect(throws: ServiceTransportError.address) {
            try ServiceInstance(bound: "https://192.168.241.199", privateNetwork: false)
        }
        #expect(throws: ServiceTransportError.address) {
            try ServiceInstance(bound: "https://93.184.216.34", privateNetwork: true)
        }
        let peer = try SocketAddress(ipAddress: "192.168.241.199", port: 8443)
        let other = try SocketAddress(ipAddress: "10.39.5.2", port: 8443)
        let site = try ServiceInstance(bound: "https://nas.local:8443/tenant/", privateNetwork: true)
        #expect(try site.endpoint.select([peer]) == peer)
        let session = try ServiceInstance(endpoint: site.endpoint)
        #expect(throws: ServiceTransportError.address) { try session.endpoint.select([other]) }
        #expect(throws: ServiceTransportError.address) { try session.endpoint.select([peer, other]) }
        #expect(try session.endpoint.select([peer]) == peer)
    }

    @Test func discoveryOnlyConfirmsKnownRoot() async throws {
        let site = try ServiceInstance(bound: deployment, privateNetwork: false)
        let target = deployment + "/remote.php/dav/"
        for location in [target, "/tenant/remote.php/dav", "/tenant/remote.php/dav/"] {
            let response = ServiceResponse(status: 301, headers: ["location": location], body: Data())
            #expect(try site.davLocation(response).absoluteString == target)
        }
        for location in ["https://other.example/tenant/remote.php/dav/", "/remote.php/dav/", "remote.php/dav",
                         target + "?token=x", "/tenant/remote.php/dav/files/", target + "../", "//other.example"] {
            let response = ServiceResponse(status: 302, headers: ["location": location], body: Data())
            #expect(throws: ServiceTransportError.redirect) { try site.davLocation(response) }
        }
        for status in [200, 304, 401, 500] {
            let response = ServiceResponse(status: status, headers: ["location": target], body: Data())
            #expect(throws: ServiceTransportError.redirect) { try site.davLocation(response) }
        }
        let session = try ServiceInstance(endpoint: site.endpoint)
        await #expect(throws: ServiceTransportError.endpoint) {
            try await session.discoverDAV(.caldav, transport: .init()) { Issue.record("expanded session") }
        }
        await #expect(throws: CancellationError.self) {
            try await site.discoverDAV(.carddav, transport: .init()) { throw CancellationError() }
        }
    }
}
