import AidesCore
import Foundation
import Testing
@testable import AidesServer

#if DEBUG
extension DrivePrivacyTests {
    @Test func volatileViewReviewIsFencedOnPauseAndRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let connection = try await f.connect()
        let (binding,page) = try await f.bind(connection,in:f.area)
        let id = UUID()
        var state = await f.service.store.snapshot()
        let payload: CJ = .object(["binding":.id(page.id),"version":.int(page.version),"area":.id(f.area.id),
            "requestID":.id(id),"input":.object(["id":.string("sensitive-drive-id")])])
        var row: [String:CJ] = ["driveView":.bool(true),"device":.id(f.remote.id),"area":.id(page.area),
            "binding":.id(binding.id),"generation":binding.generation.map(CJ.id) ?? .null,
            "version":.int(binding.version),"operation":.string("preview"),"page":.id(page.id),
            "pageGeneration":page.generation.map(CJ.id) ?? .null,"pageVersion":.int(page.version),
            "source":.string("view"),"timestamp":.int(Int(Date().timeIntervalSince1970)),
            "pageGrant":.string(try state.pageGrant(page,binding)),"status":.string("waiting"),
            "executionDevice":.id(f.owner.id),"hostGrant":.string("grant"),"digest":.string(try TaskBasis.fingerprint(payload)),
            "payload":payload,"summary":.string("sensitive-drive-summary"),"review":.string("sensitive-drive-review")]
        try state.retainAppleReview(&row,id:id)
        state.components.receipts[id] = .object(row)
        let review = try state.reviewPage(id,payload:payload,device:f.owner.id)
        #expect(review["summary"] == .string("sensitive-drive-summary"))
        for bytes in try [state.workspaceSnapshot()] + Array(state.workspaceRows().values) {
            #expect(!String(decoding:bytes,as:UTF8.self).contains("sensitive-drive"))
        }
        var dispatched = state
        dispatched.context.appleReviews[id] = nil
        var done = row
        done["status"] = .string("ok")
        done["approver"] = .id(f.owner.id)
        dispatched.components.receipts[id] = .object(done)
        dispatched.keepPageResult(result,id:id)
        let collected = try #require(dispatched.context.pageResults[id])
        #expect(try collected.matches(.object(done)))
        #expect(dispatched.components.receipts[id]?["resultDigest"] == nil)
        #expect(!String(decoding:try dispatched.workspaceSnapshot(),as:UTF8.self).contains("sensitive"))
        dispatched.clearConnectionTickets([connection.id])
        #expect(dispatched.context.pageResults[id] == nil)
        var restarted = state
        restarted.context.appleReviews = [:]
        restarted.recoverChatQueue()
        #expect(restarted.components.receipts[id]?["status"] == .string("denied"))
        try state.stopConnectionWork([connection.id])
        #expect(state.context.appleReviews[id] == nil)
        #expect(throws:(any Error).self) { try state.reviewPage(id,payload:payload,device:f.remote.id) }
        let journal = DriveUse.saveJournal([.object(["name":.string("sensitive-drive-name"),"index":.int(0),
            "digest":.string("sensitive-drive-content"),"status":.string("ok")])])
        #expect(journal == .object(["items":.array([.object(["index":.int(0),"status":.string("ok")])])]))
    }
}
#endif

extension DrivePrivacyTests {
    @Test func localUploadSelectionHasNoServiceAuthority() {
        for name in ["list","read"] {
            let execution: CJ = .object(["adapter":.string("host"),"capability":.string("file"),"action":.string(name)])
            var fields: [String:CJ] = ["id":.string(name),"execution":execution,"availability":.array([.string("view")]),
                                       "effects":.array([.string("read")])]
            #expect(DriveUse.allowsRoute(.object(fields),entry:DriveUse.view,caller:"view",automatic:true))
            #expect(!DriveUse.allowsRoute(.object(fields),entry:DriveUse.view,caller:"agent",automatic:false))
            fields["connection"] = .string(DriveUse.view)
            #expect(!DriveUse.allowsRoute(.object(fields),entry:DriveUse.view,caller:"view",automatic:false))
        }
    }
}
