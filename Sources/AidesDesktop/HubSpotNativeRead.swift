import AidesCore
import Foundation

/// IDs are opaque even when they consist entirely of digits. Query values
/// come from an explicit selection or a validated filter, never a row title.
struct HubSpotNativeRead: Equatable {
    let name: String
    let input: ComponentJSON
    var page: Int { input["page"]?.intValue ?? 1 }
    var portal: String { input.text("resource") }

    static func key(_ id: String) -> Bool { id.wholeMatch(of: /[A-Za-z0-9_-]{1,64}/) != nil }

    private static func day(_ text: String) -> Date? {
        guard text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
              let date = try? Date(text + "T00:00:00Z",strategy:.iso8601),
              date.ISO8601Format().prefix(10) == text else { return nil }
        return date
    }

    fileprivate init?(_ name: String, input: ComponentJSON) {
        guard let keys = HubSpotNativeAccess.inputs[name], let fields = input.objectValue, Set(fields.keys) == keys,
              fields.allSatisfy({ $0.key == "page" || $0.value.stringValue != nil }),
              HubSpotNativeAccess.record(input.text("resource")) else { return nil }
        if keys.contains("page") {
            guard let n = input["page"]?.intValue, (1...5).contains(n), input["page"] == .number(Double(n)) else { return nil }
        }
        if keys.contains("pipeline") && !Self.key(input.text("pipeline")) { return nil }
        if keys.contains("deal") && !HubSpotNativeAccess.record(input.text("deal")) { return nil }
        if !input.text("owner").isEmpty && !HubSpotNativeAccess.record(input.text("owner")) { return nil }
        if !input.text("stage").isEmpty && !Self.key(input.text("stage")) { return nil }
        if !input.text("start").isEmpty || !input.text("end").isEmpty {
            guard let first = Self.day(input.text("start")), let last = Self.day(input.text("end")),
                  first <= last, last.timeIntervalSince(first) <= 365 * 86400 else { return nil }
        }
        self.name = name
        self.input = input
    }

    static func root(_ name: String, portal: String) -> Self? {
        Self(name,input:.object(["resource":.string(portal)]))
    }

    func prepare(_ action: ComponentJSON) -> (action: ComponentJSON, row: ComponentJSON)? {
        guard let keys = HubSpotNativeAccess.inputs[name], name == action.fieldID,
              ProjectNativeAction.matches(action,keys:keys) else { return nil }
        let refs = Dictionary(uniqueKeysWithValues:keys.map { ($0,ComponentJSON.string("$row." + $0)) })
        return (action.updating("input",.object(refs)),input.updating("_selection",.string(UUID().uuidString)))
    }
}

/// Exactly one visible, time-bounded read. Replacing it does not retain the
/// previous CRM rows in a navigation history or in the package's form state.
struct HubSpotNativeSelection {
    let read: HubSpotNativeRead
    let result: ComponentJSON
    let rows: [ComponentJSON]
    let deadline: Date

    /// Re-check the original lease at every use, including paired approval
    /// pickup. A new connection for the same portal cannot inherit a read.
    @MainActor static func current(_ form: ComponentActionForm, client: ComponentClient,
                                   binding: ComponentJSON, page: ComponentPage, lease: ComponentServiceDraft?,
                                   online: Bool, now: Date = .now) -> Self? {
        guard let lease, lease.current(client,binding:binding,page:page,online:online,now:now),
              let access = HubSpotNativeAccess(client,binding:binding,page:page),
              let selection = Self(form,portal:access.portal,now:now),
              access.allowed.contains(selection.read.name) else { return nil }
        if selection.read.name == "followup", !access.allowed.isSuperset(of:["activities","tasks"]),
           selection.rows.contains(where:{ $0.text("followup") == "review" }) { return nil }
        return selection
    }

    init?(_ form: ComponentActionForm, portal: String, now: Date = .now) {
        guard let name = form.actionID, let submitted = form.submittedRow, form.submittedFields == form.fields,
              UUID(uuidString:submitted.text("_selection")) != nil,
              let read = HubSpotNativeRead(name,input:submitted.updating("_selection",nil)), read.portal == portal,
              let result = form.result, result.text("source") == "HubSpot", result.text("resource") == portal,
              let stamp = try? Date(result.text("asOf"),strategy:.iso8601),
              stamp.ISO8601Format() == result.text("asOf"), stamp <= now, now < stamp.addingTimeInterval(60),
              let fields = result.objectValue, Set(fields.keys).isSubset(of:[
                  "source","resource","asOf","page","status","next","start","end","items","summary"
              ]),
              result["page"] == .number(Double(read.page)),
              result["next"] == nil || (read.input["page"] != nil && read.page < 5 &&
                  result["next"] == .number(Double(read.page+1)) && result.text("status") == "partial"),
              result["summary"] == .array([result.updating("items",nil).updating("summary",nil)]),
              let rows = result["items"]?.arrayValue, Self.validRows(rows,result:result,read:read,stamp:stamp)
        else { return nil }
        self.read = read
        self.rows = rows
        self.result = result
        self.deadline = stamp.addingTimeInterval(60)
    }

    // These are the only fields the native renderer may see after URL
    // removal. Original destinations are held separately by ServiceLinks.
    private static let projection: [String:Set<String>] = [
        "pipelines":["id","title"], "stages":["id","title","pipeline"],
        "deals":["id","title","pipeline","stage","stageTitle","owner","close","updated"],
        "followup":["id","title","pipeline","stage","stageTitle","owner","close","updated","followup"],
        "contacts":["id","title"], "activities":["id","kind","at"], "tasks":["id","state","owner","due"]
    ]

    private static func validRows(_ rows: [ComponentJSON], result: ComponentJSON, read: HubSpotNativeRead, stamp: Date) -> Bool {
        let status = result.text("status"), input = read.input
        guard ["ok","empty","partial","unknown"].contains(status),
              !["unknown","empty"].contains(status) || rows.isEmpty,
              status != "ok" || !rows.isEmpty else { return false }
        if read.name != "followup" && input.text("start").isEmpty {
            guard result["start"] == nil, result["end"] == nil else { return false }
        }
        if read.name == "due" {
            if status == "unknown" { return rows.isEmpty }
            guard rows.count == 1, let n = rows.first?["count"]?.intValue, (0...100).contains(n) else { return false }
            return rows[0] == .object(["count":.number(Double(n))])
        }
        if read.name == "followup" {
            var calendar = Calendar(identifier:.iso8601)
            calendar.timeZone = .gmt
            guard let week = calendar.dateInterval(of:.weekOfYear,for:stamp),
                  result.text("start") == week.start.ISO8601Format().prefix(10),
                  result.text("end") == week.end.addingTimeInterval(-1).ISO8601Format().prefix(10) else { return false }
        } else if result.text("start") != input.text("start") || result.text("end") != input.text("end") { return false }
        let limits = ["pipelines":100,"stages":100,"activities":12,"followup":4]
        guard let columns = projection[read.name], rows.count <= (limits[read.name] ?? 20),
              Set(rows.map { $0.text("kind") + "/" + $0.fieldID }).count == rows.count else { return false }
        return rows.allSatisfy { row in
            guard let fields = row.objectValue, Set(fields.keys).isSubset(of:columns),
                  fields.values.allSatisfy({ $0.stringValue != nil }) else { return false }
            if ["pipelines","stages"].contains(read.name) {
                return HubSpotNativeRead.key(row.fieldID) && !row.text("title").isEmpty &&
                    row["pipeline"] == input["pipeline"]
            }
            guard HubSpotNativeAccess.record(row.fieldID) else { return false }
            switch read.name {
            case "deals","followup":
                guard row["pipeline"] == input["pipeline"], HubSpotNativeRead.key(row.text("stage")),
                      !row.text("title").isEmpty, !row.text("stageTitle").isEmpty,
                      input.text("stage").isEmpty || row["stage"] == input["stage"],
                      input.text("owner").isEmpty || row["owner"] == input["owner"] else { return false }
                if !result.text("start").isEmpty {
                    guard let close = try? Date(row.text("close"),strategy:.iso8601) else { return false }
                    let day = String(close.ISO8601Format().prefix(10))
                    guard day >= result.text("start"), day <= result.text("end") else { return false }
                }
                return read.name == "deals" ? row["followup"] == nil :
                    row.text("followup") == "review" || (row.text("followup") == "unknown" && status == "partial")
            case "contacts": return !row.text("title").isEmpty
            case "activities":
                guard let at = try? Date(row.text("at"),strategy:.iso8601), at <= stamp else { return false }
                return ["calls","meetings","notes","emails"].contains(row.text("kind"))
            case "tasks": return ["NOT_STARTED","IN_PROGRESS","WAITING","DEFERRED"].contains(row.text("state"))
            default: return false
            }
        }
    }

    func turn(to page: Int) -> HubSpotNativeRead? {
        guard read.input["page"] != nil, page == read.page-1 || result["next"]?.intValue == page else { return nil }
        return HubSpotNativeRead(read.name,input:read.input.updating("page",.number(Double(page))))
    }

    func stages(_ pipeline: String) -> HubSpotNativeRead? {
        guard read.name == "pipelines", rows.contains(where:{ $0.fieldID == pipeline }) else { return nil }
        return HubSpotNativeRead("stages",input:read.input.updating("pipeline",.string(pipeline)))
    }

    func search(_ name: String, pipeline: String, stage: String = "", owner: String = "",
                start: String = "", end: String = "") -> HubSpotNativeRead? {
        guard ["deals","followup"].contains(name) else { return nil }
        if read.name == "pipelines" {
            guard stages(pipeline) != nil, stage.isEmpty else { return nil }
        } else {
            guard read.name == "stages", read.input.text("pipeline") == pipeline,
                  stage.isEmpty || rows.contains(where:{ $0.fieldID == stage }) else { return nil }
        }
        var params = read.input.updating("pipeline",.string(pipeline)).updating("stage",.string(stage))
            .updating("owner",.string(owner)).updating("page",.number(1))
        if name == "deals" { params = params.updating("start",.string(start)).updating("end",.string(end)) }
        return HubSpotNativeRead(name,input:params)
    }

    func detail(_ name: String, deal: String) -> HubSpotNativeRead? {
        guard ["contacts","activities","tasks"].contains(name) else { return nil }
        if ["deals","followup"].contains(read.name) {
            guard rows.contains(where:{ $0.fieldID == deal }) else { return nil }
        } else {
            guard read.input.text("deal") == deal else { return nil }
        }
        var params: [String:ComponentJSON] = ["resource":.string(read.portal),"pipeline":read.input["pipeline"] ?? .null,
                                               "deal":.string(deal)]
        if name != "activities" { params["page"] = .number(1) }
        return HubSpotNativeRead(name,input:.object(params))
    }
}
