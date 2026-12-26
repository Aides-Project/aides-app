import AidesCore
import Foundation

struct CanvaDraft: Sendable {
    let transaction, id, version: String
    let page: Int
    let targets: [String:String] // unique text digest → element id (never exposed)
    var proof: String?
    var attempted = false

    static func digest(_ text: String) -> String { ComponentAdapterHost.digest(Data(text.utf8)) }

    static func runs(_ response: CJ, page: Int) throws -> [(String,String)] {
        guard let pages = response["pages"]?.arrayValue,
              let selected = pages.first(where:{ $0["page_number"] == .int(page) }),
              selected["is_editable"] == .bool(true), selected["is_responsive"] == .bool(false),
              let richtexts = response["richtexts"]?.arrayValue else { throw ComponentAdapterError.denied }
        var runs = [(String,String)](), seen = Set<String>()
        for run in richtexts where run["page_index"] == .int(page) {
            guard let regions = run["regions"]?.arrayValue, regions.count == 1,
                  regions[0]["type"] == .string("character"),
                  let text = try? CanvaAPI.text(regions[0]["text"],max:512) else { continue }
            let element = try CanvaAPI.id(run["element_id"])
            guard seen.insert(element).inserted, runs.count < 24 else { throw ComponentAdapterError.limit }
            runs.append((element,text))
        }
        return runs
    }

    static func open(_ raw: CJ, id: String, page: Int, version: String) throws -> (Self,CJ) {
        guard raw["transaction"]?["status"] == .string("open") else { throw ComponentAdapterError.conflict }
        let transaction = try CanvaAPI.id(raw["transaction"]?["transaction_id"])
        let rows = (try? runs(raw,page:page)) ?? [] // Still allow cancellation of an unsupported page.
        var targets = [String:String](), items = [CJ]()
        for (element,text) in rows where rows.filter({ $0.1 == text }).count == 1 {
            targets[digest(text)] = element
            items.append(.object(["page":.int(page),"text":.string(text)]))
        }
        let draft = Self(transaction:transaction,id:id,version:version,page:page,targets:targets)
        return (draft,.object(["items":.array(items),"editable":.bool(!items.isEmpty)]))
    }

    func proof(_ before: String, _ after: String) throws -> String {
        try TaskBasis.fingerprint(CJ.array([.string(transaction),.string(id),.int(page),.string(version),
                                         .string(before),.string(after)]))
    }
}

extension CanvaWork {
    mutating func edit(_ op: String, _ id: String, _ page: Int, _ input: CJ, _ api: CanvaAPI) async throws -> CJ {
        guard var local = draft, local.id == id, local.page == page else { throw ComponentAdapterError.conflict }
        var args = ["transaction_id":CJ.string(local.transaction)]
        if op == "cancel" {
            draft = nil
            status = "unconfirmed"
            let reply = try await api.exchange(.cancel,args)
            guard reply["transaction"]?["id"] == .string(local.transaction),
                  reply["transaction"]?["status"] == .string("cancelled") else { throw ComponentAdapterError.unknown }
            status = "cancelled"
            return .object(["id":.string(id),"page":.int(page),"cancelled":.bool(true)])
        }
        let before = try CanvaAPI.text(input["before"]), after = try CanvaAPI.text(input["after"])
        guard before != after, let element = local.targets[CanvaDraft.digest(before)] else {
            throw ComponentAdapterError.conflict
        }
        let proof = try local.proof(before,after)
        try await api.requireMember(id,token:nil)
        _ = try await api.read(id,page:page,version:local.version)
        if op == "stage" {
            guard !local.attempted else { throw ComponentAdapterError.conflict }
            local.attempted = true
            draft = local
            status = "unconfirmed"
            args["page_index"] = .int(page)
            args["operations"] = .array([.object(["element_id":.string(element),"type":.string("replace_text"),
                                                  "text":.string(after)])])
            let raw = try await api.exchange(.stage,args)
            guard let checks = raw["edit_operation_results"]?.arrayValue, checks.count == 1,
                  checks.first?["status"] == .string("success"),
                  checks.first?["operation_info"]?["type"] == .string("replace_text"),
                  checks.first?["operation_info"]?["element_id"] == .string(element),
                  try CanvaDraft.runs(raw,page:page).contains(where:{ $0.0 == element && $0.1 == after })
            else { throw ComponentAdapterError.unknown }
            local.proof = proof
            draft = local
            status = "staged"
            return .object(["id":.string(id),"page":.int(page),"review":.string(proof),
                            "before":.string(before),"after":.string(after)])
        }
        guard op == "commit", local.proof == proof, input["review"] == .string(proof)
        else { throw ComponentAdapterError.conflict }
        draft?.proof = nil // Unknown delivery can never replay a commit.
        status = "unconfirmed"
        let raw = try await api.exchange(.commit,args)
        guard raw["transaction"]?["status"] == .string("committed"),
              raw["transaction"]?["id"] == .string(local.transaction) else { throw ComponentAdapterError.unknown }
        draft = nil
        try await api.requireMember(id,token:nil)
        let row = try await api.read(id,page:page)
        let content = try await api.exchange(.content,["design_id":.string(id),"content_types":.array([.string("richtexts")])])
        guard let stamp = content["metadata"]?["updated_at"]?.intValue, stamp > (Int(local.version) ?? Int.max),
              row["version"] == .string(String(stamp)), content["id"] == .string(id),
              content["text"]?.stringValue?.contains(after) == true else { throw ComponentAdapterError.unknown }
        status = "committed"
        return row
    }
}
