import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GrapherAuthorizationTests {
    @Test func openRequiresItsOwnGrantAndAnInteractiveApprovedLease() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let file = sample.root.appending(path:"Plot.gcx")
        let bytes = Data("Synthetic".utf8)
        try bytes.write(to:file)
        let vault = sample.vault()
        let roots = AppleFileRoots(vault:vault) { _ in .init(url:file,syncFolder:false) }
        roots.start(workspace:sample.workspace,device:sample.target,protected:{ [] })
        let presenter = DevicePresentation()
        var sent = 0
        presenter.open = { _, url in
            #expect(url == file)
            sent += 1
        }
        presenter.resolve = { url, format in
            guard format == .grapher else { throw AppleFailure.unsupported }
            return .init(url:url.deletingLastPathComponent(),identifier:"synthetic")
        }
        let adapter = AppleFilesAdapter(roots:roots,presenter:presenter)
        // Seed only the two actions declared by the dedicated connector.
        // No dependency on whether Grapher is installed on the test machine.
        let record = try AppleFileBookmark(selection:file,synced:false,
            request:sample.request(actions:["browse","grapher"]),protected:[])
        try await vault.insert(record,expires:.now)
        let resource = record.grant.resource.uuidString
        let helper = AppleFilesAdapterTests()
        let rows = try await helper.invoke(sample,(adapter,resource),"browse",helper.listing())
        let ref = try helper.reference(#require(rows.items("items").first))
        func execute(approved:Bool = true, caller:String = "view", generation:UUID? = nil,
                     expired:Bool = false, revoked:Bool = false) async throws -> ComponentJSON {
            let call = AppleInvocation(workspace:sample.workspace,origin:sample.origin,host:sample.origin,
                approver:approved ? sample.origin : nil,target:sample.target,area:sample.area,project:nil,
                component:"sample",installation:sample.installation,binding:sample.binding,
                generation:generation ?? sample.generation,resource:resource,profile:"apple.files",
                operation:"grapher",input:ref,mutation:true,caller:caller)
            return try await adapter.execute(.init(invocation:call,expires:expired ? .distantPast : .distantFuture) {
                if revoked { throw AppleFailure.revoked }
            })
        }
        presenter.session = { .interactive }
        await #expect(throws:AppleFailure.invalid) { try await execute(approved:false) }
        await #expect(throws:AppleFailure.invalid) { try await execute(caller:"agent") }
        await #expect(throws:AppleFailure.timeout) { try await execute(expired:true) }
        await #expect(throws:AppleFailure.revoked) { try await execute(revoked:true) }
        await #expect(throws:AppleFailure.revoked) { try await execute(generation:UUID()) }
        await #expect(throws:AppleFailure.revoked) {
            try await helper.invoke(sample,(adapter,resource),"open",ref)
        }
        presenter.session = { .headless }
        await #expect(throws:AppleFailure.headless) { try await execute() }
        presenter.session = { .locked }
        await #expect(throws:AppleFailure.locked) { try await execute() }
        #expect(sent == 0)
        presenter.session = { .interactive }
        #expect(try await execute() == .object(["status":.string("ok")]))
        try await vault.discard(record.grant,device:sample.device)
        await #expect(throws:AppleFailure.revoked) { try await execute() }
        #expect(sent == 1)
        #expect(try Data(contentsOf:file) == bytes)
    }
}
