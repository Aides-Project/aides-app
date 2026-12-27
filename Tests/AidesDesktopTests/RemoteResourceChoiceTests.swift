import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct RemoteResourceChoiceTests {
    let remote = UUID(), requester = UUID(), selection = UUID()

    @Test func onlyExactFolderRequestsCanTravelToAPeer() throws {
        let scope = ResourceScope(target: remote, project: UUID(), area: UUID(), previous: UUID(),
                                  access: .init(mode: .direct, recursive: true, exclusions: ["private"]))
        let pending = scope.fields.updating("id", .string(selection.uuidString))
            .updating("requester", .string(requester.uuidString)).updating("status", .string("pending"))
        let prompt = try #require(ResourcePrompt(pending, host: remote))
        let selected = try prompt.remoteChoice(name: "Weekly")
        #expect(selected == .object(["op": .string("selectRemote"), "id": .string(selection.uuidString),
                                     "name": .string("Weekly")]))
        #expect(throws: ServerError.self) { try prompt.remoteChoice(name: "/private/example") }
        #expect(throws: ServerError.self) { try prompt.remoteChoice(name: "../Weekly") }
        func accepts(_ request: ComponentJSON, from device: UUID) -> Bool {
            ResourceScope.acceptsPeerRequest(request, device: device, target: remote)
        }
        #expect(accepts(scope.request("start"), from: requester))
        #expect(accepts(scope.request("available"), from: requester))
        #expect(!accepts(scope.request("start", reuse: UUID()), from: requester))
        #expect(!accepts(scope.request("start").updating("target", .string(requester.uuidString)), from: requester))
        #expect(!accepts(scope.request("start").updating("purpose", .string("project")), from: requester))
        #expect(accepts(selected, from: remote))
        #expect(!accepts(selected, from: requester))
        #expect(!accepts(selected.updating("op", .string("select")), from: remote))
        for key in ["pin", "ticket", "path", "bookmark", "root", "reuse", "actions", "folder"] {
            #expect(!accepts(selected.updating(key, .string("secret")), from: remote))
            #expect(ResourcePrompt(pending.updating(key, .string("secret")), host: remote) == nil)
        }
        let reject = ComponentJSON.object(["op": .string("reject"), "id": .string(selection.uuidString)])
        #expect(accepts(reject, from: remote))
        #expect(!accepts(reject, from: requester))
        #expect(accepts(reject.updating("op", .string("cancel")), from: requester))
        #expect(accepts(reject.updating("op", .string("status")), from: requester))
        #expect(!accepts(.object(["op": .string("list")]), from: requester))
    }
}
