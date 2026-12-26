import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct NextcloudResourcesTests {
    func page(_ ids: [String]) -> ComponentJSON {
        .object(["items": .array(ids.map {
            .object(["id": .string($0), "name": .string("Work"), "writable": .bool(true)])
        })])
    }

    @Test func directChildrenAndExactBookIdentity() throws {
        let valid = try NextcloudChoice.page(page(["/Work Space/Reports"]), entry: "nextcloud", parent: "/Work Space")
        #expect(valid.map(\.id) == ["/Work Space/Reports"])
        for id in ["/Work/Reports", "/Work Space/../outside", "/Work Space/%2F", "/Work Space/a/b",
                   "https://example.org", "/", "/Work Space//Reports", "/Work Space/"] {
            #expect(throws: (any Error).self) {
                try NextcloudChoice.page(page([id]), entry: "nextcloud", parent: "/Work Space")
            }
        }
        let books = try NextcloudChoice.page(page(["system","Work","Other"]), entry: "carddav", parent: "/")
        #expect(books.map(\.name) == ["Work","Work","Work"])
        #expect(books.map(\.id) == ["system","Work","Other"])
        #expect(books.map(\.writable) == [false,true,true])
        #expect(throws: (any Error).self) { try NextcloudChoice.page(page(["dup","dup"]), entry: "caldav", parent: "/") }
        #expect(throws: (any Error).self) { try NextcloudChoice.page(page(["a/b"]), entry: "carddav", parent: "/") }
    }

    @Test(arguments: ["nextcloud","caldav","carddav"])
    func discoveryPinnedToConnectionAndEpoch(entry: String) async throws {
        let workspace = UUID(), installation = UUID(), connection = UUID()
        let origin = "https://\(entry).invalid"
        let operation: ComponentJSON = .object(["id": .string("read"), "connection": .string(entry),
            "execution": .object(["adapter": .string("host"), "profile": .object(["id": .string(entry)])])])
        let connector: ComponentJSON = .object(["connections": .array([
            .object(["id": .string(entry), "origin": .string(origin)])]), "operations": .array([operation])])
        let service = try #require(ServiceResourceSelection(connector: connector, entry: entry, installation: installation.uuidString))
        let row: ComponentJSON = .object(["id": .string(connection.uuidString), "installation": .string(installation.uuidString),
            "entry": .string(entry), "declaration": .string(entry), "origin": .string(origin),
            "method": .string("appPassword"), "serviceOperations": .array([.string("read")])])
        let leaf = entry == "nextcloud" ? "/Work/Client" : "Client"
        var calls = 0
        let client = ComponentClient(area: UUID()) { input in
            if input["action"] == .string("catalog") {
                return .object(["workspaceID": .string(workspace.uuidString), "revision": .number(5),
                    "installations": .array([]), "connections": .array([row])])
            }
            #expect(input["action"] == .string("nextcloudChoices"))
            #expect(input["hostCapabilities"] == HostCapability.advertisement)
            #expect(input["workspaceID"] == .string(workspace.uuidString))
            #expect(input["entry"] == .string(entry))
            #expect(input["revision"] == .number(5))
            #expect(input["connection"] == .string(connection.uuidString))
            #expect(input["parent"] == (entry == "nextcloud" ? .string("/Work") : nil))
            calls += 1
            return page([leaf])
        }
        await client.refresh(force: true)
        let items = try await NextcloudChoice.fetch(client: client, revision: 5, service: service, account: row, parent: "/Work")
        #expect(items.map(\.id) == [leaf])
        let wrong = row.updating("id", .string(UUID().uuidString))
        await #expect(throws: (any Error).self) {
            try await NextcloudChoice.fetch(client: client, revision: 5, service: service, account: wrong, parent: "/")
        }
        client.invalidate()
        await #expect(throws: (any Error).self) {
            try await NextcloudChoice.fetch(client: client, revision: 5, service: service, account: row, parent: "/")
        }
        #expect(calls == 1)
    }

    @Test func oldOutputGrantDoesNotFollowNewRoot() {
        let remote: ComponentJSON = .object(["entry": .string("nextcloud"),
            "serviceOperations": .array([.string("download")])])
        let roles = NextcloudFileAccess.roles(remote, root: "/Work")
        #expect(roles == ["output"])
        let binding: ComponentJSON = .object(["resources": .array([.string("/Work")]), "fileSelections": .object([
            "output": .object(["resource": .string("/Work"), "actions": .array([.string("create")])])])])
        let actions: Set<String> = ["filelist","digest","save","upload","download","browse"]
        func allowed(_ value: ComponentJSON) -> Set<String> {
            NextcloudFileAccess.permitted(actions, binding: value, files: .init(), roles: roles)
        }
        #expect(allowed(binding) == ["filelist","save","download","browse"])
        #expect(allowed(binding.updating("resources", .array([.string("/Other")]))) == ["download","browse"])
    }
}
