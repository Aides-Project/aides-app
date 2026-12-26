import Foundation
import NIOHTTP1
import Testing
@testable import AidesServer

struct GroupH02DAVTests {
    @Test func namespacesAndUserIDs() throws {
        let target = try ServiceEndpoint(official: "https://cloud.example/tenant")
        for profile in ["nextcloud", "caldav", "carddav"] {
            let scope = try DAVScope(profile: profile, uid: "alice")
            let home = try target.url(segments: scope.home, trailingSlash: true)
            try ServiceCredentials.checkDAV(scope, endpoint: target, target: home, method: "PROPFIND")
            let other = try DAVScope(profile: profile, uid: "bob")
            #expect(throws: ComponentAdapterError.denied) {
                try ServiceCredentials.checkDAV(other, endpoint: target, target: home, method: "PROPFIND")
            }
            let move = try target.url(segments: ["remote.php", "dav", "files", "bob", "archive"])
            #expect(throws: ComponentAdapterError.denied) {
                try ServiceCredentials.checkDAV(scope, endpoint: target, target: move, method: "MOVE")
            }
        }
    }

    @Test func onlyReviewedHeaders() throws {
        let endpoint = try ServiceEndpoint(official: "https://cloud.example/tenant")
        let path = ["remote.php", "dav", "addressbooks", "users", "alice", "work"]
        let url = try endpoint.url(segments: path)
        let command = ServiceCommand.nextcloudDAV(.contacts(text: "Zoë"))
        let plan = try command.prepare(on: endpoint, path: path, action: "read", headers: [:], profile: "carddav")
        #expect(plan.method == "REPORT" && !plan.mutating)
        _ = try ServiceTransport.fields(endpoint, url: url, method: plan.method, headers: plan.headers, size: plan.body?.count)
        #expect(throws: ServiceTransportError.request) {
            try ServiceTransport.fields(endpoint, url: endpoint.url(), method: plan.method, headers: plan.headers, size: plan.body?.count)
        }
        let identity = try endpoint.url(segments: ["ocs", "v1.php", "cloud", "user"])
        let headers = ["OCS-APIRequest": "true", "Authorization": "Basic fixture"]
        _ = try ServiceTransport.fields(endpoint, url: identity, method: "GET", headers: headers, size: nil)
        #expect(throws: ServiceTransportError.request) {
            try ServiceTransport.fields(endpoint, url: url, method: "GET", headers: headers, size: nil)
        }
    }
}
