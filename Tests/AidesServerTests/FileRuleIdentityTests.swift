#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FileRuleIdentityTests {
    // Reuse the real binding, store, grant and lease. Substitute only the
    // caller and model location at the host boundary, without invoking a model.
    private func agent(local: Bool) -> ComponentDelivery {
        ComponentDelivery(testHostHandler: { original in
            try await FileHost.execute(HostRequest(
                input: original.input, operation: original.operation, execution: original.execution,
                settings: original.settings, action: original.action, capability: original.capability,
                caller: "agent", profile: original.profile, binding: original.binding, device: original.device,
                id: original.id, target: original.target, directory: original.directory, host: original.host,
                store: original.store, selector: original.selector, localModel: local, conditional: nil,
                check: original.check, credential: original.credential))
        })
    }

    @Test func agentRequiresLocalInferenceAndItsOwnHandles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root)
        let local = agent(local: true), cloud = agent(local: false)
        let listing = try await f.call("list", delivery: local)
        let handles = try #require(listing["data"]?["items"]?.list.compactMap { $0["handle"] })
        let directory = try #require(listing["data"]?["directory"])
        let rule = CJ.object(["handles": .array(handles), "directory": directory, "prefix": .string("local"),
                              "suffix": .string(""), "start": .int(1)])
        let files = CJ.object(["handles": .array(handles)])
        let preview = try await f.call("rename", rule, delivery: local)
        #expect(preview["data"]?["proposals"]?.list.count == 3)
        let matches = try await f.call("duplicates", files, delivery: local)
        #expect(matches["data"]?["items"]?.list.map { $0["status"]?.text } == ["verified","verified","different"])
        await #expect(throws: ComponentAdapterError.denied) { try await f.call("scope", delivery: local) }
        await #expect(throws: ComponentAdapterError.denied) { try await f.call("pinned", delivery: local) }
        for (name, input) in [("rename", rule), ("duplicates", files)] {
            await #expect(throws: ComponentAdapterError.denied) { try await f.call(name, input, delivery: cloud) }
            await #expect(throws: ComponentAdapterError.denied) { try await f.call(name, input) }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.output.path).isEmpty)
    }
}
#endif
