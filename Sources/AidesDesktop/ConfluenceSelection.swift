import AidesCore
import Foundation

/// Only the user's original text belongs to the notebook. Never initialize
/// these fields from a result, remote page, credential or package default.
struct ConfluenceDraft: Equatable {
    var title = ""
    var body = ""

    static func plain(_ text: String, bytes: Int, body: Bool = false) -> Bool {
        !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && text.utf8.count <= bytes &&
        (!body || text.components(separatedBy:"\n").count <= 200) && text.unicodeScalars.allSatisfy {
            (body && $0 == "\n") || (!CharacterSet.controlCharacters.contains($0) &&
            !CharacterSet.newlines.contains($0) && !(0x202A...0x202E).contains($0.value) &&
            !(0x2066...0x2069).contains($0.value))
        }
    }

    func ready(_ mode: String) -> Bool {
        mode == "publish" || (Self.plain(body,bytes:8192,body:true) &&
            (mode == "update" || (mode == "save" && Self.plain(title,bytes:255))))
    }
}

struct ConfluenceNotebook {
    var access: ConfluenceAccess?
    var mode = "save"
    var target = ""
    private var drafts = [String:ConfluenceDraft]()
    private var changed = Set<String>()
    var hasEdits: Bool { !changed.isEmpty }

    mutating func markSaved(_ receipt: ConfluenceSelection) {
        let key = receipt.operation + "." + receipt.input.text("id")
        guard receipt.verified, let value = drafts[key],
              value.body == receipt.input.text("body"),
              receipt.operation != "save" || value.title == receipt.input.text("title") else { return }
        changed.remove(key)
    }
    init(access: ConfluenceAccess? = nil) { self.access = access }
    var draft: ConfluenceDraft {
        get { drafts[mode + "." + target] ?? ConfluenceDraft() }
        set {
            guard mode != "publish", ConfluenceAccess.numeric(target) else { return }
            let key = mode + "." + target
            guard drafts[key] != newValue else { return }
            drafts[key] = newValue
            if newValue == ConfluenceDraft() { changed.remove(key) } else { changed.insert(key) }
        }
    }
}

struct ConfluenceRequest: Equatable {
    let operation: String
    let input: ComponentJSON
    var before: ComponentJSON?

    static func preview(resource: String, id: String, mode: String) -> Self? {
        guard ConfluenceAccess.root(resource) != nil, ConfluenceAccess.numeric(id),
              ConfluenceAccess.writes.contains(mode) else { return nil }
        return Self(operation:"review",input:.object(["resource":.string(resource),"id":.string(id),"mode":.string(mode)]))
    }

    /// The package can declare only the exact fixed input shape. The
    /// selection and receipt never become editable state or DSL references.
    func prepare(_ action: ComponentJSON, fields: ComponentJSON, now: Date = .now) -> (action: ComponentJSON,row: ComponentJSON)? {
        guard action.fieldID == operation, ConfluenceAccess.matches(action),
              let values = input.objectValue, Set(values.keys) == ConfluenceAccess.keys[operation],
              values.values.allSatisfy({ $0.stringValue != nil }), input["resource"] == fields["resource"]
        else { return nil }
        let row = input.updating("_selection",.string(UUID().uuidString))
            .updating("_issued",.number(now.timeIntervalSince1970.rounded(.down))).updating("_before",before)
        let map = Dictionary(uniqueKeysWithValues:values.keys.map { ($0,ComponentJSON.string("$row." + $0)) })
        return (action.updating("input",.object(map)),row)
    }
}

struct ConfluenceSelection {
    let operation: String
    let input, result: ComponentJSON
    let rows: [ComponentJSON]
    let page: Int
    let deadline: Date?
    var mode: String { input.text("mode") }

    init?(_ form: ComponentActionForm) {
        guard let name = form.actionID, ConfluenceAccess.keys[name] != nil, let row = form.submittedRow,
              form.fields == form.submittedFields, let output = form.result, let entries = output["items"]?.arrayValue,
              output["resource"] == form.fields["resource"], let root = ConfluenceAccess.root(output.text("resource")),
              Set(entries.map(\.fieldID)).count == entries.count, entries.count <= 10,
              entries.allSatisfy({ ConfluenceAccess.numeric($0.fieldID) && ConfluenceAccess.numeric($0.text("version")) }),
              row == .null ? ConfluenceAccess.reads.contains(name) : UUID(uuidString:row.text("_selection")) != nil
        else { return nil }
        let request = row != .null ? row : name == "tree" ? form.fields.updating("id",form.fields["parent"]) : form.fields
        guard request["resource"] == output["resource"] else { return nil }
        operation = name
        input = request
        result = output
        rows = entries
        page = Int(request.text("page")) ?? 1
        guard !ConfluenceAccess.lists.contains(name) || (1...10).contains(page) else { return nil }
        let status = output.text("status")
        if ["offline","rateLimited"].contains(status) {
            guard entries.isEmpty, !ConfluenceAccess.writes.contains(name) else { return nil }
            deadline = nil
            return
        }
        guard output.text("root") == root, !output.text("site").isEmpty, !output.text("space").isEmpty,
              ["ok","empty","partial"].contains(status), status != "empty" || entries.isEmpty else { return nil }
        if !ConfluenceAccess.lists.contains(name) {
            guard entries.count == 1, status == "ok", name == "save" || entries.first?["id"] == request["id"] else { return nil }
        }
        if name == "review" {
            guard let item = entries.first, let time = request["_issued"]?.intValue,
                  Self.reviewed(item,mode:request.text("mode")) else { return nil }
            deadline = Date(timeIntervalSince1970:Double(time) + 600)
        } else { deadline = nil }
    }

    static func reviewed(_ row: ComponentJSON, mode: String) -> Bool {
        let visibility = row.text("visibility").components(separatedBy:" · ")
        guard ConfluenceAccess.writes.contains(mode), visibility.count == 3,
              ["space","restricted"].contains(visibility[0]), visibility[1].wholeMatch(of:/[~A-Za-z0-9:_-]{1,128}/) != nil,
              visibility[2] == (mode == "save" ? row.fieldID : row.text("parent")),
              row.text("review").wholeMatch(of:/[a-f0-9]{64}/) != nil,
              let version = Int(row.text("version")), (1...2_147_483_647).contains(version),
              row.text("state") == (mode == "publish" ? "draft" : "current"),
              mode == "save" || row["body"]?.stringValue != nil else { return false }
        return mode != "publish" || (version == 1 && ConfluenceAccess.numeric(row.text("parent")))
    }

    /// Review and write results may expose identity only to declarative nodes.
    var displayed: ComponentJSON {
        guard !ConfluenceAccess.reads.contains(operation) else { return result }
        let visible = rows.map { row in ComponentJSON.object((row.objectValue ?? [:]).filter {
            ["id","title","state","version"].contains($0.key)
        }) }
        return result.updating("items",.array(visible))
    }

    func turn(_ number: Int) -> ConfluenceRequest? {
        guard ConfluenceAccess.lists.contains(operation), ["ok","partial","empty"].contains(result.text("status")),
              (1...10).contains(number), number == page - 1 || (number == page + 1 && result.text("next") == String(number)),
              let keys = ConfluenceAccess.keys[operation] else { return nil }
        var params = [String:ComponentJSON]()
        for key in keys { params[key] = input[key] ?? .string("") }
        params["page"] = .string(String(number))
        return ConfluenceRequest(operation:operation,input:.object(params))
    }

    func open(_ id: String, children: Bool = false) -> ConfluenceRequest? {
        guard let item = rows.first(where:{ $0.fieldID == id }) else { return nil }
        let draft = item.text("state") == "draft"
        guard !children || !draft else { return nil }
        var fields: [String:ComponentJSON] = ["id":.string(id)]
        fields["resource"] = input["resource"]
        if children { fields["page"] = .string("1") }
        else if !draft { fields["version"] = .string("") }
        return ConfluenceRequest(operation:children ? "tree" : draft ? "draft" : "detail",input:.object(fields))
    }

    func write(_ draft: ConfluenceDraft, now: Date = .now) -> ConfluenceRequest? {
        guard operation == "review", let deadline, now < deadline, now >= deadline.addingTimeInterval(-600),
              let item = rows.first, draft.ready(mode) else { return nil }
        let title = mode == "save" ? draft.title : item.text("title")
        let body = mode == "publish" ? item.text("body") : draft.body
        guard ConfluenceDraft.plain(title,bytes:255), ConfluenceDraft.plain(body,bytes:8192,body:true) else { return nil }
        var fields: [String:ComponentJSON] = ["title":.string(title),"body":.string(body)]
        fields["resource"] = input["resource"]
        for key in ["id","version","visibility","review"] { fields[key] = item[key] }
        return ConfluenceRequest(operation:mode,input:.object(fields),before:mode == "update" ? item["body"] : nil)
    }

    var verified: Bool {
        guard ConfluenceAccess.writes.contains(operation), let item = rows.first,
              item.text("title").utf8.elementsEqual(input.text("title").utf8),
              let version = Int(input.text("version")), (1...2_147_483_647).contains(version),
              item.text("version") == String(operation == "update" ? version + 1 : 1),
              item.text("state") == (operation == "save" ? "draft" : "current"),
              item.text("parent") == input.text("visibility").components(separatedBy:" · ").last,
              operation != "save" || item["id"] != input["id"] else { return false }
        let prior = input.text("_before")
        let prefix = operation == "update" && !prior.isEmpty ? prior + "\n" : ""
        return item.text("body").utf8.elementsEqual((prefix + input.text("body")).utf8)
    }
}
