import AidesCore
import Foundation

/// A per-device workflow, bound to one live account lease, installation and
/// Area. An inspected original is never a valid target for a transaction.
struct CanvaWork: Sendable {
    let until: Date
    var status = "ready"
    private var cursor: String?
    private var termDigest = ""
    private var nextBatch = 1
    private var current = Set<String>()
    private var owned = Set<String>()
    private var generation: (job:String, ids:Set<String>)?
    private var spent = Set<String>()
    private var selection: CJ?
    private var offered: CJ?
    var draft: CanvaDraft?

    init(until: Date = .now.addingTimeInterval(900)) { self.until = until }

    mutating func run(_ op: String, _ input: CJ, _ api: CanvaAPI) async throws -> CJ {
        guard until > .now else { throw ComponentAdapterError.conflict }
        switch op {
        case "search": return try await search(input,api)
        case "generate": return try await generate(input,api)
        case "create":
            let job = try CanvaAPI.id(input["job"]), candidate = try CanvaAPI.id(input["candidate"])
            guard api.scope.folder == "root", generation?.job == job, generation?.ids.contains(candidate) == true,
                  owned.count < 20 else { throw ComponentAdapterError.denied }
            generation = nil
            status = "unconfirmed"
            let raw = try await api.exchange(.create,["job_id":.string(job),"candidate_id":.string(candidate)])
            return try await created(raw["design_summary"],api)
        default: break
        }
        let id = try CanvaAPI.designID(input["id"]), page = input["page"]?.intValue ?? 1
        guard (1...1000).contains(page) else { throw ComponentAdapterError.invalid }
        if ["stage","cancel","commit"].contains(op) {
            return try await edit(op,id,page,input,api)
        }
        guard current.contains(id) || owned.contains(id) else { throw ComponentAdapterError.denied }
        // Newly created files can be moved too. Never trust a historical folder observation.
        try await api.requireMember(id,token:owned.contains(id) ? nil : batchToken)
        let version = try input["version"].map { try CanvaAPI.id($0) }
        let row = try await api.read(id,page:page,version:version)
        let stamp = try row.field("version")
        let key = CJ.array([.string(id),.int(page),.string(stamp)])
        switch op {
        case "inspect":
            let result = try await api.exchange(.pages,["design_id":.string(id),"offset":.int(page-1),"limit":.int(1)])
            guard let items = result["items"]?.arrayValue, items.count == 1,
                  items[0]["page_number"] == .int(page) else { throw ComponentAdapterError.conflict }
            selection = key
            return row
        case "copy":
            guard api.scope.folder == "root", version != nil, selection?.list.first == .string(id),
                  selection?.list.last == .string(stamp), owned.count < 20 else { throw ComponentAdapterError.conflict }
            selection = nil
            status = "unconfirmed"
            let raw = try await api.exchange(.copy,["design_id":.string(id)])
            return try await created(raw["design"],api)
        case "start":
            guard owned.contains(id), selection == key, version != nil, draft == nil else { throw ComponentAdapterError.denied }
            selection = nil
            status = "unconfirmed"
            let raw = try await api.exchange(.start,["design_id":.string(id)])
            let opened = try CanvaDraft.open(raw,id:id,page:page,version:stamp)
            draft = opened.0
            status = "open"
            return opened.1
        case "formats":
            let types = try await api.formats(id,page)
            offered = key
            return .object(["id":.string(id),"page":.int(page),"version":.string(stamp),
                "png":.bool(types.contains("png")),"pdf":.bool(types.contains("pdf"))])
        case "export":
            let type = try input.field("format")
            guard version != nil, offered == key, ["pdf","png"].contains(type),
                  try await api.formats(id,page).contains(type) else { throw ComponentAdapterError.conflict }
            offered = nil
            status = "unconfirmed"
            let raw = try await api.exchange(.export,["design_id":.string(id),"format":.string(type),
                                                       "pages":.array([.int(page)])])
            guard raw["job"]?["status"] == .string("success"), let links = raw["job"]?["urls"]?.arrayValue,
                  links.count == 1, let ticket = links[0].stringValue else { throw ComponentAdapterError.unknown }
            try await api.requireMember(id,token:owned.contains(id) ? nil : batchToken)
            _ = try await api.read(id,page:page,version:stamp)
            let result = try await api.deliver(ticket,type)
            if result["items"]?.list.first?["status"] == .string("ok") { status = "exported" }
            return result
        default: throw ComponentAdapterError.invalid
        }
    }

    private var batchToken: String?
    private mutating func search(_ input: CJ, _ api: CanvaAPI) async throws -> CJ {
        let term = try CanvaAPI.text(input["query"],max:200)
        guard let batch = input["batch"]?.intValue, (1...32).contains(batch) else { throw ComponentAdapterError.invalid }
        let hash = ComponentAdapterHost.digest(Data(term.utf8))
        guard batch == 1 || (cursor != nil && nextBatch == batch && termDigest == hash)
        else { throw ComponentAdapterError.conflict }
        let token = batch == 1 ? nil : cursor
        let (rows,next) = try await api.folder(token)
        let selected = rows.filter { $0["title"]?.text.localizedCaseInsensitiveContains(term) == true }
        current = Set(selected.compactMap { $0["id"]?.stringValue })
        batchToken = token
        cursor = next
        termDigest = hash
        nextBatch = batch + 1
        let result = selected.map { row -> CJ in
            .object(["id":row["id"] ?? .null,"title":row["title"] ?? .null,"more":.bool(next != nil)])
        }
        return .object(["items":.array(result),"summary":.array([.object(["matches":.int(selected.count),
            "batch":.int(batch),"more":.bool(next != nil)])])])
    }

    private mutating func generate(_ input: CJ, _ api: CanvaAPI) async throws -> CJ {
        guard api.scope.folder == "root", generation == nil, spent.count < 10 else { throw ComponentAdapterError.denied }
        let brief = try CanvaAPI.text(input["brief"],max:3000)
        let hash = ComponentAdapterHost.digest(Data(brief.utf8))
        guard !spent.contains(hash) else { throw ComponentAdapterError.conflict }
        var request: [String:CJ] = ["query":.string(brief),"design_type":.string("poster")]
        request["brand_kit_id"] = try await api.brand()
        spent.insert(hash)
        status = "unconfirmed"
        let raw = try await api.exchange(.generate,request)
        guard let job = raw["job"], job["status"] == .string("success"),
              let choices = job["result"]?["generated_designs"]?.arrayValue, (1...12).contains(choices.count)
        else { throw ComponentAdapterError.unknown }
        let jobID = try CanvaAPI.id(job["id"])
        var ids = Set<String>()
        let items = try choices.map { choice -> CJ in
            let candidate = try CanvaAPI.id(choice["candidate_id"])
            guard ids.insert(candidate).inserted else { throw ComponentAdapterError.invalid }
            return .object(["job":.string(jobID),"candidate":.string(candidate),"link":try CanvaAPI.link(choice["url"])])
        }
        generation = (jobID,ids)
        status = "candidates"
        return .object(["items":.array(items)])
    }

    private mutating func created(_ raw: CJ?, _ api: CanvaAPI) async throws -> CJ {
        let id = try CanvaAPI.designID(raw?["id"])
        guard !current.contains(id), !owned.contains(id) else { throw ComponentAdapterError.conflict }
        try await api.requireMember(id,token:nil)
        let row = try await api.read(id,page:1)
        guard raw?["updated_at"]?.intValue.map(String.init) == row["version"]?.stringValue else {
            throw ComponentAdapterError.conflict
        }
        owned.insert(id)
        status = "created"
        return row
    }
}
