import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ContentUseTests {
    private func policy(_ name: String, rights: [String], cloud: Bool = false,
                        explicit: Bool = true, reviewer: Bool = false, old: Bool = false,
                        endpoint: String? = nil, origin: String? = nil) throws -> Bool {
        let op: CJ = .object(["id":.string("find"),"connection":.string(name),"effects":.array([.string("outbound")]),
            "execution":.object(["adapter":.string("host"),"capability":.string("service"),
                                  "profile":.object(["id":.string(name)])])])
        let row: CJ = .object(["id":.id(UUID()), "generation":.id(UUID()), "workspace":.id(UUID()),
            "owner":.id(UUID()), "installation":.id(UUID()), "entry":.string(name), "declaration":.string(name),
            "origin":.string(origin ?? "https://example.test"), "name":.string("Work"), "subject":.string("A"),
            "endpoint":endpoint.map(CJ.string) ?? .null, "method":.string("oauth"),
            "privateNetwork":.bool(false), "permissions":.array(rights.map(CJ.string))])
        let profile = ModelProfile(name:"Synthetic", kind:cloud ? .openAI : .mock, endpoint:"",
                                   model:"fixture", connectionID:cloud ? UUID() : nil)
        let basis = TaskBasis(target:.init(profile), method:cloud ? .openAIKey : nil, reviewer:reviewer ? .init(profile) : nil,
            refiner:nil, refinementEpoch:nil, automaticEpochs:[], approvedCloud:cloud, cloudPreferenceRevision:nil,
            selectionDigest:"", originDigest:"", attachmentDigest:nil, reference:nil, notes:[:], bindings:[:],
            packages:[:], documents:[:], operationGrants:nil, agentVersion:old ? nil : 1)
        return ContentUse.permits(op, account:row, basis:basis, explicit:explicit)
    }

    @Test func separatePurposes() throws {
        let local = ["mail.list","mail.agent","mail.local"]
        let cloud = ["mail.list","mail.agent","mail.cloud"]
        #expect(try policy("fastmail",rights:local))
        #expect(try !policy("fastmail",rights:local,cloud:true))
        #expect(try policy("fastmail",rights:cloud,cloud:true))
        #expect(try !policy("fastmail",rights:cloud,cloud:true,reviewer:true))
        #expect(try !policy("fastmail",rights:cloud))
        #expect(try !policy("fastmail",rights:local,explicit:false))
        #expect(try !policy("fastmail",rights:local,old:true))
        for scope in local { #expect(try !policy("fastmail",rights:local.filter { $0 != scope })) }
        #expect(try !policy("gmail",rights:local))
        #expect(try !policy("imap",rights:local,endpoint:"imaps://IMAP.Gmail.com.:993"))
        #expect(try !policy("gmailagent",rights:local))
        #expect(try policy("gmailagent",rights:local,origin:"https://gmailmcp.googleapis.com"))
        #expect(ContentUse.mail(.object(["url":.string("https://gmail.googleapis.com/gmail/v1/")])) )
        #expect(!ContentUse.mail(.object(["adapter":.string("storage")])))
    }

    @Test func projectedFieldsAndSecrets() throws {
        let raw: CJ = .object(["status":.string("ok"), "items":.array([.object([
            "id":.string("opaque"), "version":.string("v1"), "subject":.string("Review"),
            "sender":.string("A"),"date":.string("today"),"account":.string("private account"),
            "folder":.string("private folder"),"text":.string("private body")])]),
            "next":.string("private cursor"), "reason":.string("private details")])
        let data = try ContentUse.projection(raw, operation:"find")
        #expect(!String(decoding:try JSONEncoder().encode(data),as:UTF8.self).contains("private"))
        for text in ["Bearer abc","token: secret","sk-proj-aaaaaaaaaaaaaaaaaaaaaaaaaaaa","验证码：112233",
                     "https://example.test/report?sig=1234","Cookie: ID","password=example"] {
            #expect(throws:ComponentAdapterError.denied) {
                try ContentUse.projection(.object(["status":.string("ok"),"text":.string(text)]),operation:"extract")
            }
        }
        #expect(throws:ComponentAdapterError.denied) { try ContentUse.projection(raw,operation:"inbox") }
    }
}

extension ContentUseTests {
    @Test func transientEvidence() throws {
        var state = ServerState()
        let binding = ComponentBinding(area:UUID(),component:"mail",kind:.connector,entry:"fastmail")
        let scope = ResolvedScope(workspaceID:UUID(),areaID:binding.area,projectID:nil,chatID:UUID(),revision:0)
        let request = ContextRequest(scope:scope,deviceID:UUID(),taskID:UUID(),origin:UUID(),modelID:UUID(),
                                     connectionID:nil,credentialRevision:nil,preferenceRevision:0,cutoff:0)
        var turn = try MailTurn(binding,request:request,state:state)
        let selection: CJ = .object(["id":.string("opaque-handle"),"version":.string("exact-version")])
        #expect(!turn.permits(binding.id,operation:"extract",input:selection))
        turn.evidence[UUID()] = .object(["items":.array([selection])])
        #expect(turn.permits(binding.id,operation:"extract",input:selection))
        #expect(!turn.permits(UUID(),operation:"extract",input:selection))
        #expect(!turn.permits(binding.id,operation:"find",input:selection))
        #expect(!turn.permits(binding.id,operation:"send",input:selection))
        #expect(!turn.permits(binding.id,operation:"extract",input:.object(["id":.string("opaque-handle"),
                                                                           "version":.string("wrong")])))
        turn.reply = "private-reply"
        state.context.mail[request.taskID] = turn
        let bytes = try [state.workspaceSnapshot()] + Array(state.workspaceRows().values)
        for data in bytes {
            let value = String(decoding:data,as:UTF8.self)
            #expect(!value.contains("opaque-handle") && !value.contains("private-reply"))
        }
        state.revise()
        #expect(state.context.mail.isEmpty)
        state.context.mail[request.taskID] = turn
        state.cancelComponentReviews([binding.id])
        #expect(state.context.mail.isEmpty)
    }
}
