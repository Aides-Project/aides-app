import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentMailBindingTests {
    typealias Profile = ComponentMailProfile

    private func row(_ profile:Profile, id:String, permissions:[String]) -> ComponentJSON {
        .object(["installation":.string("install"), "id":.string(id), "name":.string("Studio"),
                 "entry":.string(profile.rawValue), "declaration":.string(profile.rawValue),
                 "origin":.string(profile.origin), "method":.string("appPassword"),
                 "scopes":.array(permissions.map(ComponentJSON.string))])
    }

    @Test func sameNameDoesNotCrossInstallationOrTransport() {
        let inbox = row(.imap,id:"in",permissions:["mail.list"])
        let outgoing = row(.smtp,id:"out",permissions:["mail.send"])
        let other = inbox.updating("installation",.string("other"))
        let mismatched = outgoing.updating("entry",.string("imap"))
        let rows = [inbox,outgoing,other,mismatched]
        #expect(Profile.imap.accounts(in:rows,installation:"install") == [inbox])
        #expect(Profile.smtp.accounts(in:rows,installation:"install") == [outgoing])
        #expect(Profile.icloud.accounts(in:rows,installation:"install").isEmpty)
        #expect(inbox.accountDetail.contains("IMAP") && !inbox.accountDetail.contains(".invalid"))
        #expect(outgoing.disconnectSummary.contains("SMTP") && !outgoing.disconnectSummary.contains("IMAP"))
    }

    @Test func sendAndReadAndModelScopesStayIndependent() {
        let operations = ["send","identities","reconcile","draft","attach","fileinspect","find","extract",
                          "open","refresh","attachments","inbox","status"].map { ComponentJSON.object(["id":.string($0)]) }
        let outgoing = row(.smtp,id:"out",permissions:["mail.send"])
        let inbox = row(.imap,id:"in",permissions:["mail.list","mail.body","mail.agent"])
        #expect(Profile.imap.permitted(operations,account:outgoing).isEmpty)
        #expect(Profile.smtp.permitted(operations,account:nil).isEmpty)
        #expect(Profile.smtp.permitted(operations,account:outgoing) == ["status","identities","reconcile"])
        #expect(Profile.imap.permitted(operations,account:inbox) == ["status","inbox","open"])
        let authorized = row(.imap,id:"other",permissions:["mail.list","mail.agent","mail.local","mail.sync"])
        #expect(Profile.imap.permitted(operations,account:authorized) == ["status","inbox","find","refresh"])
    }

    @Test func switchingAccountsRequiresNewOperationAndFileChoices() {
        var draft = BindingDraft(existing:.object(["connection":.string("first"),"eligible":.bool(true),
            "operations":.array([.string("send")]), "fileSelections":.object(["source":.object([:]),"output":.object([:])])]))
        var files = ComponentFileChoices()
        files.actions = ["list","read"]
        draft.selectMailAccount("first",files:&files)
        #expect(draft.value.flag("eligible") && files.removed.isEmpty)
        draft.selectMailAccount("second",files:&files)
        #expect(draft.value.text("connection") == "second")
        #expect(draft.value.strings("operations").isEmpty && !draft.value.flag("eligible"))
        #expect(files.actions == ["list"] && files.removed == ["source","output"])
        draft.selectMailAccount("",files:&files)
        #expect(draft.value["connection"] == nil)
    }

    @Test func disconnectUsesOnlyReviewedIDAndRefreshesSibling() async throws {
        let inbox = row(.icloud,id:"first",permissions:["mail.list"])
        let outgoing = row(.icloudsmtp,id:"second",permissions:["mail.send"])
        var requests = 0
        let client = ComponentClient(area:nil) { command in
            if command["action"] == .string("catalog") {
                return .object(["revision":.number(Double(requests + 1)),"installations":.array([]),
                                "connections":.array(requests == 0 ? [inbox,outgoing] : [outgoing])])
            }
            #expect(command == ["action":.string("disconnect"),"connection":.string("first"),"revision":.number(1)])
            requests += 1
            return .object(["local":.string("disconnected"),"provider":.string("notRequested")])
        }
        await client.refresh(force:true)
        let result = try await client.disconnectAccount(inbox,at:1)
        #expect(result.text("provider") == "notRequested")
        #expect(client.connections == [outgoing])
        await #expect(throws:(any Error).self) { try await client.disconnectAccount(inbox,at:2) }
        await #expect(throws:(any Error).self) { try await client.disconnectAccount(outgoing,at:1) }
        #expect(requests == 1)
    }
}
