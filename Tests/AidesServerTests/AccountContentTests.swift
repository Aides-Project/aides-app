import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountContentTests {
    struct Fixture {
        let connection = UUID(), installation: UUID
        let draft = UUID(), review = UUID(), dispatch = UUID(), excerpt = UUID()
        let submission = UUID(), checkpoint = UUID(), reference = UUID().uuidString
        var binding: ComponentBinding
        let scope: String

        init(_ state: inout ServerState, service: String, installation: UUID = UUID()) throws {
            self.installation = installation
            if state.workspaceID == nil { state.workspaceID = UUID() }
            let id = try #require(state.workspaceID)
            binding = ComponentBinding(area:UUID(),component:installation.uuidString,kind:.connector,entry:service)
            binding.generation = UUID()
            let row = CJ.object(["id":.id(connection),"workspace":.id(id),"owner":.id(UUID()),
                "installation":.id(installation),"entry":.string(service),"declaration":.string(service),
                "origin":.string("https://example.invalid"),"name":.string("Demo"),"subject":.string("Demo"),
                "generation":.id(UUID()),"privateNetwork":.bool(false),"method":.string("oauth"),
                "permissions":.array([.string("mail.draft")])])
            let principal = try HostAccount.decode(row)
            scope = try MailStorage.scope(principal,binding:binding)
            if state.bindings == nil { state.bindings = [] }
            state.bindings?.append(binding)
            state.components.settings[binding.id] = .object(["connection":.id(connection)])
            state.components.connections[connection] = row
            var mail = state.components.mail ?? MailStorage()
            mail.drafts[draft] = .init(scope:scope,revision:UUID(),modified:.now,fields:["body":"private draft"])
            mail.remote[reference] = .init(scope:scope,origin:nil,digest:"opaque")
            mail.submissions[submission] = MailSubmission(operation:submission,scope:scope,key:reference,email:"private",
                identity:"private",baseline:"private",blob:"private",sent:"private",drafts:"private")
            state.components.mail = mail
            state.components.receipts[review] = .object(["binding":.id(binding.id),"status":.string("waiting"),
                "payload":.string("private"),"summary":.string("private"),"review":.string("private")])
            state.components.receipts[dispatch] = .object(["binding":.id(binding.id),"status":.string("dispatching"),
                "evidence":.string("private"),"digest":.string("opaque")])
            state.components.receipts[excerpt] = .object(["binding":.id(binding.id),"status":.string("excerpt"),
                "preview":.string("private")])
            state.context.pageResults[dispatch] = .init(data:.string("private"),device:UUID(),expires:.distantFuture)
            state.components.rules[checkpoint] = .object(["binding":.id(binding.id),"result":.string("private")])
            if state.components.sync == nil { state.components.sync = [:] }
            state.components.sync?[checkpoint] = Data("private".utf8)
        }

        func expectRetained(_ state: ServerState) {
            #expect(state.components.mail?.drafts[draft]?.scope == scope)
            #expect(state.components.mail?.remote[reference]?.scope == scope)
            #expect(state.components.mail?.submissions[submission]?.scope == scope)
            #expect(state.components.sync?[checkpoint] != nil)
            #expect(state.components.rules[checkpoint]?["result"] != nil)
        }

        func expectFenced(_ state: ServerState) {
            #expect(state.components.receipts[review]?["status"] == .string("denied"))
            #expect(state.components.receipts[review]?["payload"] == nil)
            #expect(state.components.receipts[review]?["summary"] == nil)
            #expect(state.components.receipts[dispatch]?["status"] == .string("unknown"))
            #expect(state.components.receipts[dispatch]?["evidence"] == nil)
            #expect(state.components.receipts[dispatch]?["digest"] == .string("opaque"))
            #expect(state.components.receipts[excerpt] == nil)
            #expect(state.context.pageResults[dispatch] == nil)
        }

        func expectPurged(_ state: ServerState) {
            expectFenced(state)
            #expect(state.components.mail?.drafts[draft] == nil)
            #expect(state.components.mail?.remote[reference] == nil)
            #expect(state.components.mail?.submissions[submission] == nil)
            #expect(state.components.mail?.owners?[scope] == nil)
            #expect(state.components.sync?[checkpoint] == nil)
            #expect(state.components.rules[checkpoint]?["result"] == nil)
        }
    }

    @Test(arguments:["outlook","gmail","fastmail","imap","smtp","icloud","icloudsmtp"])
    func ownershipAndRedaction(_ service: String) throws {
        var state = ServerState()
        let first = try Fixture(&state,service:service)
        let other = try Fixture(&state,service:service,installation:first.installation)
        let ids: Set<UUID> = [first.connection]
        let original = try state.accountCleanupImpact(ids,removing:false)
        for field in ["drafts","remoteReferences","submissions","reviews","checkpoints"] {
            #expect(original[field] == .int(1))
        }
        #expect(!String(decoding:try JSONEncoder().encode(original),as:UTF8.self).contains("private"))
        #expect(try state.accountCleanupImpact(ids,removing:false) == original)
        #expect(try state.accountCleanupImpact(ids,removing:true) != original)
        state.components.mail?.drafts[first.draft] = .init(scope:first.scope,revision:UUID(),modified:.now,fields:["body":"edited"])
        #expect(try state.accountCleanupImpact(ids,removing:false) != original)
        var paused = state
        paused.clearConnectionTickets(ids)
        first.expectFenced(paused)
        first.expectRetained(paused)
        other.expectRetained(paused)
        #expect(paused.components.receipts[other.review]?["payload"] != nil)
        state.indexLegacyMailScopes()
        state.indexLegacyMailScopes()
        #expect(state.components.mail?.owners?.count == 2)
        state.components.mail = try JSONDecoder().decode(MailStorage.self,from:JSONEncoder().encode(state.components.mail))
        state.bindings?[0].generation = UUID()
        let independent = ComponentDataset(area:first.binding.area,name:"Independent",definition:ComponentDataset.documents,
                                           manager:first.installation)
        state.components.datasets[independent.id] = independent
        try state.purgeAccountContent(ids,removing:false)
        try state.purgeAccountContent(ids,removing:true)
        first.expectPurged(state)
        other.expectRetained(state)
        #expect(state.components.receipts[other.review]?["payload"] != nil)
        #expect(state.components.datasets[independent.id]?.name == "Independent")
        #expect(try state.accountCleanupImpact(ids,removing:true)["drafts"] == .int(0))
    }
}
