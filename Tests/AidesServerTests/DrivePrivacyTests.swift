import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DrivePrivacyTests {
    let scopes = ["drive.list","drive.local","drive.agent","drive.read"]
    let file = UUID(), version = UUID(), cursor = UUID()
    var search: CJ { .object(["query":.string("Report")]) }
    var selected: CJ { .object(["id":.id(file),"version":.id(version)]) }
    var result: CJ {
        .object(["status":.string("partial"),"next":.id(cursor),"retryAfter":.int(12),
            "diagnostic":.string("sensitive"),"items":.array([.object([
                "id":.id(file),"version":.id(version),"type":.string("file"),"title":.string("Report"),
                "text":.string("sensitive excerpt"),"raw":.string("sensitive raw ID")])])])
    }

    func policy(_ rights:[String], name:String = "find", view:Bool = false, model: ProviderKind = .mlx,
                explicit:Bool = true, legacy:Bool = false, reviewer:Bool = false, origin:String? = nil, endpoint:String = "") -> Bool {
        let entry = view ? "googledrive" : "googledriveagent"
        let op: CJ = .object(["id":.string(name),"connection":.string(entry),
            "availability":.array([.string("agent")]),"effects":.array([.string("read"),.string("outbound")]),
            "execution":.object(["adapter":.string("host"),"capability":.string("service"),"action":.string("read"),
                "version":.int(1),"profile":.object(["id":.string(entry)])])])
        let row: CJ = .object(["id":.id(UUID()),"generation":.id(UUID()),"workspace":.id(UUID()),
            "owner":.id(UUID()),"installation":.id(UUID()),"entry":.string(entry),"declaration":.string(entry),
            "origin":.string(origin ?? "https://drivemcp.googleapis.com"),"name":.string("Personal"),
            "subject":.string("Owner"),"method":.string("oauth"),"privateNetwork":.bool(false),
            "permissions":.array(rights.map(CJ.string))])
        let profile = ModelProfile(name:"Synthetic",kind:model,endpoint:endpoint,model:"test")
        let basis = TaskBasis(target:.init(profile),method:nil,reviewer:reviewer ? .init(profile) : nil,
            refiner:nil,refinementEpoch:nil,automaticEpochs:[],approvedCloud:false,cloudPreferenceRevision:nil,
            selectionDigest:"",originDigest:"",attachmentDigest:nil,reference:nil,notes:[:],bindings:[:],
            packages:[:],documents:[:],operationGrants:nil,agentVersion:legacy ? nil : 1)
        return ContentUse.permits(op,account:row,basis:basis,explicit:explicit)
    }

    @Test func reviewedLocalOnly() {
        #expect(policy(scopes))
        #expect(policy(Array(scopes.dropLast()),name:"details"))
        #expect(policy(scopes,name:"extract"))
        for scope in scopes { #expect(!policy(scopes.filter { $0 != scope },name:"extract")) }
        #expect(!policy(scopes,name:"upload"))
        #expect(!policy(scopes,view:true))
        #expect(!policy(scopes,model:.openAI))
        #expect(!policy(scopes,model:.ollama))
        #expect(!policy(scopes,endpoint:"https://example.invalid"))
        #expect(!policy(scopes,model:.mock,endpoint:"http://127.0.0.1:1234"))
        #expect(!policy(scopes + ["drive.cloud"]))
        #expect(!policy(scopes,explicit:false))
        #expect(!policy(scopes,legacy:true))
        #expect(!policy(scopes,reviewer:true))
        #expect(!policy(scopes,origin:"https://www.googleapis.com"))
        for url in ["https://www.googleapis.com/drive/v3/files","https://drivemcp.googleapis.com/mcp/v1",
                    "https://drive.googleapis.com./drive/v3/files"] {
            let execution: CJ = .object(["url":.string(url)])
            #expect(ContentUse.isolated(execution))
            #expect(!ContentUse.permits(.object(["execution":execution]),account:nil,basis:nil,explicit:true))
        }
    }

    @Test func minimizedEvidence() throws {
        let page = try DriveUse.project(result,operation:"find",input:search)
        #expect(page["next"] == .id(cursor))
        #expect(page["retryAfter"] == nil)
        let details = try DriveUse.project(result,operation:"details",input:selected)
        #expect(details["next"] == nil)
        for data in [page,details] {
            #expect(!String(decoding:try JSONEncoder().encode(data),as:UTF8.self).contains("sensitive"))
        }
        let body = try DriveUse.project(result,operation:"extract",input:selected)
        #expect(body["items"]?.list.first?["text"] == .string("sensitive excerpt"))
        #expect(body["items"]?.list.first?["version"] == nil)
        #expect(body["items"]?.list.first?["id"] == nil)
        #expect(throws:ComponentAdapterError.denied) {
            try DriveUse.project(result,operation:"extract",input:.object(["id":.id(file),"version":.id(UUID())]))
        }
        for string in ["Bearer test","secret=test","/Users/private","token: hidden"] {
            let forged: CJ = .object(["status":.string("ok"),"items":.array([.object([
                "id":.id(file),"version":.id(version),"type":.string("file"),"title":.string(string)])])])
            #expect(throws:ComponentAdapterError.denied) { try DriveUse.project(forged,operation:"find",input:search) }
        }
        let rejected: CJ = .object(["status":.string("restricted"),"items":.array([result])])
        #expect(try DriveUse.project(rejected,operation:"find",input:search) == .object(["status":.string("restricted")]))
    }

    @Test func exactSelectionAndNoSubsequentEgress() throws {
        var state = ServerState()
        let binding = ComponentBinding(area:UUID(),component:"drive",kind:.connector,entry:"googledriveagent")
        let scope = ResolvedScope(workspaceID:UUID(),areaID:binding.area,projectID:nil,chatID:UUID(),revision:0)
        let request = ContextRequest(scope:scope,deviceID:UUID(),taskID:UUID(),origin:UUID(),modelID:UUID(),
                                     connectionID:nil,credentialRevision:nil,preferenceRevision:0,cutoff:0)
        var turn = try MailTurn(binding,request:request,state:state)
        let expiry = turn.expires
        let page = try DriveUse.project(result,operation:"find",input:search)
        let more: CJ = .object(["query":.string("Report"),"cursor":.id(cursor)])
        #expect(turn.permits(binding.id,operation:"find",input:search))
        #expect(!turn.permits(binding.id,operation:"find",input:more))
        #expect(!turn.permits(binding.id,operation:"extract",input:selected))
        turn.driveUse?.accept("find",input:search,result:page)
        turn.evidence[UUID()] = page
        #expect(turn.permits(binding.id,operation:"find",input:more))
        #expect(!turn.permits(binding.id,operation:"find",input:.object(["query":.string("other"),"cursor":.id(cursor)])))
        #expect(!turn.permits(binding.id,operation:"find",input:search))
        #expect(!turn.permits(binding.id,operation:"send",input:selected))
        #expect(!turn.permits(UUID(),operation:"extract",input:selected))
        #expect(turn.permits(binding.id,operation:"details",input:selected))
        #expect(turn.permits(binding.id,operation:"extract",input:selected))
        turn.driveUse?.accept("extract",input:selected,result:result)
        #expect(!turn.permits(binding.id,operation:"find",input:more))
        #expect(!turn.permits(binding.id,operation:"details",input:selected))
        #expect(!turn.permits(binding.id,operation:"extract",input:selected))
        #expect(turn.expires == expiry)
        turn.evidence[UUID()] = result
        turn.reply = "sensitive reply"
        state.context.mail[request.taskID] = turn
        for bytes in try [state.workspaceSnapshot()] + Array(state.workspaceRows().values) {
            let text = String(decoding:bytes,as:UTF8.self)
            #expect(!text.contains("sensitive") && !text.contains(file.uuidString) && !text.contains(cursor.uuidString))
        }
    }
}
