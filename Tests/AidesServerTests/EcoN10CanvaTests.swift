import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor CanvaTape {
    var calls = [CanvaTool]()
    var version = 1
    var deny = false
    var wrongTeam = false
    var quota = false
    var stale = false
    var moved = false
    func moveAway() { moved = true }
    func revoke() { deny = true }
    func switchTeam() { wrongTeam = true }
    func exhaust() { quota = true }
    func expire() { stale = true }
    func bump() { version += 1 }
    func count(_ tool: CanvaTool) -> Int { calls.filter { $0 == tool }.count }

    func request(_ tool: CanvaTool, _ args: [String:CJ]) throws -> CJ {
        guard !deny else { throw ComponentAdapterError.denied }
        calls.append(tool)
        let id = args["design_id"]?.text ?? "D1234567890"
        let source = "D0000000001"
        let raw: String
        switch tool {
        case .folder:
            #expect(args["folder_id"] == .string("root"))
            #expect(args["item_types"] == .array([.string("design")]))
            if moved {
                raw = #"{"items":[]}"#
            } else if args["continuation"] != nil {
                #expect(args["continuation"] == .string("opaque"))
                raw = #"{"items":[]}"#
            } else if calls.contains(.create) || calls.contains(.copy) {
                raw = #"{"items":[{"type":"design","design":{"id":"D1234567890","title":"Poster copy"}}]}"#
            } else {
                raw = #"{"items":[{"type":"design","design":{"id":"D0000000001","title":"Poster"}}],"continuation":"opaque"}"#
            }
        case .generate:
            #expect(args["query"] == .string("Blue poster"))
            if quota { throw ComponentAdapterError.limit }
            raw = #"{"job":{"id":"job1","status":"success","result":{"generated_designs":[{"candidate_id":"option1","url":"https://www.canva.com/d/one","thumbnails":[{"url":"sensitive"}]},{"candidate_id":"option2","url":"https://www.canva.com/d/two"}]}}}"#
        case .create:
            #expect(args == ["job_id":.string("job1"),"candidate_id":.string("option2")])
            raw = #"{"design_summary":{"id":"D1234567890","updated_at":1}}"#
        case .copy:
            #expect(id == source)
            raw = #"{"design":{"id":"D1234567890","updated_at":1}}"#
        case .design:
            let team = wrongTeam ? "other" : "team"
            raw = #"{"design":{"id":"\#(id)","title":"Poster","page_count":2,"updated_at":\#(version),"urls":{"edit_url":"https://www.canva.com/d/view"},"owner":{"team_id":"\#(team)","user_id":"user"}}}"#
        case .pages:
            raw = #"{"items":[{"page_number":1,"thumbnail":{"url":"sensitive"}}]}"#
        case .start, .stage:
            let editing = tool == .stage
            if editing {
                #expect(args["transaction_id"] == .string("private"))
                #expect(args["page_index"] == .int(1))
                #expect(args["operations"]?.list.first?["element_id"] == .string("headline"))
                #expect(args["operations"]?.list.first?["text"] == .string("New"))
                #expect(args["operations"]?.list.first?["type"] == .string("replace_text"))
            } else { #expect(id != source) }
            let text = editing ? "New" : "Old"
            raw = #"{"transaction":{"transaction_id":"private","status":"open"},"richtexts":[{"element_id":"headline","page_index":1,"regions":[{"type":"character","text":"\#(text)"}]}],"pages":[{"page_number":1,"is_responsive":false,"is_editable":true}],"edit_operation_results":[{"status":"success","operation_info":{"type":"replace_text","element_id":"headline"}}]}"#
        case .commit,.cancel:
            #expect(args == ["transaction_id":.string("private")])
            if stale { throw ComponentAdapterError.conflict }
            if tool == .commit { version += 1 }
            let state = tool == .commit ? "committed" : "cancelled"
            raw = #"{"transaction":{"id":"private","status":"\#(state)"}}"#
        case .content:
            raw = #"{"id":"D1234567890","text":"New","metadata":{"updated_at":2}}"#
        case .formats: raw = #"{"formats":{"png":{"page_numbers":[1]},"pdf":{"page_numbers":[2]}}}"#
        case .export:
            #expect(args["pages"] == .array([.int(1)]))
            #expect(args["format"] == .string("png"))
            raw = #"{"job":{"status":"success","urls":["https://export-download.canva.com/private"]}}"#
        case .kits: raw = #"{"items":[{"id":"brand"}]}"#
        }
        return try CanvaAPI.decode(.object(["content":.array([.object(["type":.string("text"),"text":.string(raw)])])]))
    }
}

struct EcoN10CanvaTests {
    private func api(_ tape: CanvaTape) throws -> CanvaAPI {
        try CanvaAPI(scope:CanvaScope("team/root/none",subject:"team:user"), exchange:{ tool, args in
            try await tape.request(tool,args)
        }, deliver:{ url, type in
            #expect(url == "https://export-download.canva.com/private")
            #expect(type == "png")
            return .object(["items":.array([.object(["status":.string("ok")])])])
        })
    }
    private let generate = CJ.object(["brief":.string("Blue poster")])
    private let create = CJ.object(["job":.string("job1"),"candidate":.string("option2")])
    private let design = CJ.object(["id":.string("D1234567890"),"page":.int(1)])
    private let start = CJ.object(["id":.string("D1234567890"),"page":.int(1),"version":.string("1")])
    private let change = CJ.object(["id":.string("D1234567890"),"page":.int(1),
                                    "before":.string("Old"),"after":.string("New")])

    @Test func policyAndUntrustedProjection() throws {
        #expect(EcoN10.reviewedMCP.isEmpty)
        #expect(EcoN10.routes.count == 12)
        for route in EcoN10.routes {
            #expect(route.methods == ["oauth"])
            #expect(route.requiresResource)
            let required: Set<DataPurpose> = route.operation == "export" ? [.display, .storage] : [.display]
            #expect(route.uses == required)
            #expect(route.callers == (route.operation == "status" ? ["widget"] : ["view"]))
        }
        #expect(throws: ComponentAdapterError.denied) { try CanvaScope("team/root/none",subject:"other:user") }
        #expect(throws: ComponentAdapterError.invalid) { try CanvaAPI.decode(.object(["content":.array([])])) }
        for bad in ["https://www.canva.com/d/slug?secret=1","https://www.canva.com.invalid/d/slug",
                    "https://export-download.canva.com/ticket","https://www.canva.com/d/slug#token"] {
            #expect(throws: ComponentAdapterError.invalid) { try CanvaAPI.link(.string(bad)) }
        }
    }

    @Test func storageIsRequiredOnlyForExportAndCannotBeGrantedByTheFolder() throws {
        let all: Set<DataPurpose> = [.display, .storage]
        func grant(_ purposes: Set<DataPurpose>, source: String = "scope", expiry: Date = .distantFuture) -> DataPurposeGrant {
            DataPurposeGrant(source:source,expiresAt:expiry,platform:all,user:all,
                             resource:purposes,selection:all,sensitivity:all)
        }
        let approved = grant(all)
        try CanvaExport.requirePermission(approved,live:approved)
        let preview = try #require(EcoN10.routes.first { $0.operation == "formats" })
        #expect(preview.uses == [.display])
        #expect(approved.restricted(to:preview.uses).allowed == [.display])
        let rejected: [DataPurposeGrant?] = [
            nil, grant([]), grant([.storage]), grant([.display]),
            grant(all,source:"other"), grant(all,expiry:.distantPast)
        ]
        for value in rejected {
            #expect(throws:ComponentAdapterError.denied) { try CanvaExport.requirePermission(value,live:approved) }
            #expect(throws:ComponentAdapterError.denied) { try CanvaExport.requirePermission(approved,live:value) }
        }
    }

    @Test func candidateCancelThenCommitAndExport() async throws {
        var work = CanvaWork()
        let tape = CanvaTape(), client = try api(tape)
        let choices = try await work.run("generate",generate,client)
        #expect(choices["items"]?.list.count == 2)
        #expect(!String(describing:choices).contains("sensitive"))
        await #expect(throws: ComponentAdapterError.denied) {
            try await work.run("create",.object(["job":.string("job1"),"candidate":.string("forged")]),client)
        }
        _ = try await work.run("create",create,client)
        await #expect(throws: ComponentAdapterError.denied) { try await work.run("create",create,client) }
        for save in [false,true] {
            _ = try await work.run("inspect",design,client)
            let opened = try await work.run("start",start,client)
            #expect(opened["items"]?.list.first?["text"] == .string("Old"))
            #expect(!String(describing:opened).contains("private"))
            let staged = try await work.run("stage",change,client)
            if !save {
                _ = try await work.run("cancel",design,client)
                await #expect(throws: ComponentAdapterError.conflict) { try await work.run("commit",staged,client) }
            } else {
                let saved = try await work.run("commit",staged,client)
                #expect(saved["version"] == .string("2"))
                await #expect(throws: ComponentAdapterError.conflict) { try await work.run("commit",staged,client) }
            }
        }
        let formats = try await work.run("formats",design,client)
        #expect(formats["pdf"] == .bool(false))
        let output = try await work.run("export",.object(["id":.string("D1234567890"),"version":.string("2"),
            "page":.int(1),"format":.string("png"),"directory":.string("handle")]),client)
        #expect(!String(describing:output).contains("private"))
        #expect(work.status == "exported")
        for tool in [CanvaTool.generate,.create,.commit,.cancel,.export] { #expect(await tape.count(tool) == 1) }
    }

    @Test func scopePagingOriginalProtectionAndExpiry() async throws {
        let tape = CanvaTape(), client = try api(tape)
        var work = CanvaWork()
        let source = CJ.object(["id":.string("D0000000001"),"page":.int(1),"version":.string("1")])
        let first = try await work.run("search",.object(["query":.string("post"),"batch":.int(1)]),client)
        #expect(first["items"]?.list.first?["more"] == .bool(true))
        _ = try await work.run("inspect",source,client)
        await #expect(throws: ComponentAdapterError.denied) { try await work.run("start",source,client) }
        #expect(await tape.count(.start) == 0)
        _ = try await work.run("copy",source,client)
        let end = try await work.run("search",.object(["query":.string("post"),"batch":.int(2)]),client)
        #expect(end["items"]?.list.isEmpty == true)
        _ = try await work.run("inspect",design,client)
        _ = try await work.run("start",start,client)
        let staged = try await work.run("stage",change,client)
        await tape.expire()
        await #expect(throws: ComponentAdapterError.conflict) { try await work.run("commit",staged,client) }
        await #expect(throws: ComponentAdapterError.conflict) { try await work.run("commit",staged,client) }
        #expect(await tape.count(.commit) == 1)
        await tape.switchTeam()
        await #expect(throws: ComponentAdapterError.denied) { try await work.run("inspect",design,client) }
        await tape.revoke()
        await #expect(throws: ComponentAdapterError.denied) { try await work.run("cancel",design,client) }
    }

    @Test func movingOrChangingTheCopyInvalidatesEditingProof() async throws {
        let tape = CanvaTape(), client = try api(tape)
        var work = CanvaWork()
        _ = try await work.run("generate",generate,client)
        _ = try await work.run("create",create,client)
        _ = try await work.run("inspect",design,client)
        _ = try await work.run("start",start,client)
        await tape.bump()
        await #expect(throws: ComponentAdapterError.conflict) { try await work.run("stage",change,client) }
        #expect(await tape.count(.stage) == 0)
        await tape.moveAway()
        await #expect(throws: ComponentAdapterError.conflict) { try await work.run("inspect",design,client) }
        _ = try await work.run("cancel",design,client)
        #expect(work.status == "cancelled")
    }

    @Test func quotaAndExpiredDownloadNeverReplay() async throws {
        var work = CanvaWork()
        let tape = CanvaTape(), client = try api(tape)
        await tape.exhaust()
        await #expect(throws: ComponentAdapterError.limit) { try await work.run("generate",generate,client) }
        await #expect(throws: ComponentAdapterError.conflict) { try await work.run("generate",generate,client) }
        #expect(await tape.count(.generate) == 1)
        for code in [401,403,410] {
            #expect(throws: ComponentAdapterError.unavailable) {
                try CanvaExport.validate(.init(status:code,headers:[:],body:Data()),format:"pdf")
            }
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try CanvaExport.validate(.init(status:200,headers:["content-type":"image/png"],body:Data("HTML".utf8)),format:"png")
        }
    }
}
