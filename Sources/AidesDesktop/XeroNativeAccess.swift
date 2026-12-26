import AidesCore
import Foundation

/// Presentation metadata is never authority for a service or an organisation.
struct XeroNativeAccess: Equatable {
    static let inputs: [String:Set<String>] = [
        "organisations": [], "invoice": ["resource","id"], "week": ["resource"],
        "invoices": ["resource","side","from","to","page"],
        "payables": ["resource","from","to"],
        "profit": ["resource","from","to","basis","page"]
    ]

    let tenants: [String]
    let allowed: Set<String>
    let accountLabel: String

    static func accepts(_ page: ComponentPage) -> Bool {
        guard page.content["presentationVersion"]?.intValue == 4,
              page.editor == nil, page.sources.isEmpty, page.content["refresh"] == nil,
              !page.content.items("actions").isEmpty,
              page.content["state"] == .object(["resource":.string(""),"from":.string(""),"to":.string(""),
                  "id":.string(""),"side":.string("payable"),"basis":.string("accrual"),"page":.string("1")])
        else { return false }
        return page.content.items("actions").allSatisfy { action in
            let name = action.fieldID
            guard let keys = inputs[name], page.resultNode(for:name)?.text("itemsKey") == "items" else { return false }
            return ProjectNativeAction.matches(action,keys:keys) ||
                (keys.isEmpty && action["input"] == nil && action.text("operation") == name)
        }
    }

    static func validID(_ id: String) -> Bool {
        UUID(uuidString:id)?.uuidString.lowercased() == id && id != "00000000-0000-0000-0000-000000000000"
    }

    static func resources(_ binding: ComponentJSON, connector: ComponentJSON, account: ComponentJSON, kind: String = "view") -> [String]? {
        let ids = connector.strings("resources")
        guard ["view","widget"].contains(kind), binding.text("entry") == "xero", binding.text("kind") == kind, binding.flag("enabled"),
              connector.text("kind") == "connector", connector.flag("enabled"), connector.text("entry") == "xero",
              connector["id"] == binding["connector"], connector["installation"] == binding["installation"],
              connector["area"] == binding["area"], connector["version"] == binding["connectorVersion"],
              connector["dataPurposes"] == nil || connector.strings("dataPurposes").contains("display"),
              UUID(uuidString:account.fieldID) != nil, account["id"] == connector["connection"],
              account["installation"] == binding["installation"], account.text("entry") == "xero",
              account.text("declaration") == "xero", account.text("method") == "oauth",
              account.text("origin") == XeroAppLink.origin,
              ids.count == connector.items("resources").count, Set(ids).count == ids.count,
              ids.allSatisfy(validID) else { return nil }
        return ids.filter { id in
            if let pinned = binding["configuration"]?["resource"], pinned != .string(id) { return false }
            if let rules = connector["resourcePurposes"], rules != .null { return rules.strings(id).contains("display") }
            return true
        }
    }

    @MainActor
    init?(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage) {
        guard Self.accepts(page),
              let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              let account = client.connections.first(where: { $0["id"] == connector["connection"] }),
              client.accountStatus(account.fieldID) == .active,
              let ids = Self.resources(binding,connector:connector,account:account),
              let item = client.installations.first(where: { $0["id"] == binding["installation"] }),
              let declared = item["connectors"]?["xero"] else { return nil }
        tenants = ids
        accountLabel = client.accountLabel(account) + " · " + account.fieldID
        allowed = Set(Self.inputs.keys.compactMap { name -> String? in
            guard let action = page.action(name),
                  connector["availableOperations"] == nil || connector.strings("availableOperations").contains(name),
                  account.strings("serviceOperations").contains(name),
                  declared["purposeUses"]?.strings(name).contains("display") == true,
                  let op = client.nativeHostOperation(action,page:binding),
                  op.text("connection") == "xero", op.strings("availability").contains("view"),
                  op.strings("resources") == (name == "organisations" ? [] : ["tenant"]),
                  let execution = op["execution"], execution.text("capability") == "service",
                  execution["profile"]?.fieldID == "xero", execution.text("action") == "read"
            else { return nil }
            return name
        })
    }
}

enum XeroNativePeriod {
    static func day(_ date: Date) -> String { date.ISO8601Format(.iso8601.year().month().day()) }

    static func date(_ value: String) -> Date? {
        guard value.wholeMatch(of: /[12][0-9]{3}-[0-9]{2}-[0-9]{2}/) != nil,
              let date = try? Date.ISO8601FormatStyle().year().month().day().parse(value),
              day(date) == value else { return nil }
        return date
    }

    static func valid(_ fields: ComponentJSON) -> Bool {
        guard let from = date(fields.text("from")), let to = date(fields.text("to")) else { return false }
        return (0...365 * 86400).contains(to.timeIntervalSince(from))
    }

    static func month(_ fields: ComponentJSON, now: Date = .now) -> ComponentJSON {
        var calendar = Calendar(identifier:.iso8601)
        calendar.timeZone = .gmt
        guard let interval = calendar.dateInterval(of:.month,for:now) else { return fields }
        return fields.updating("from",.string(day(interval.start)))
            .updating("to",.string(day(interval.end.addingTimeInterval(-86400))))
    }
}

/// Keep server decimals and original report order. A missing count, amount or
/// page cursor cannot be replaced by a guess from the visible rows.
struct XeroNativeResult {
    let operation: String
    let value: ComponentJSON
    let fields: ComponentJSON
    let rows: [ComponentJSON]
    var status: String { value.text("status") }
    var page: Int { Int(fields.text("page")) ?? 1 }
    var next: Int? {
        guard page < 40, value.text("next") == String(page + 1) else { return nil }
        return page + 1
    }

    init?(_ form: ComponentActionForm) {
        guard let id = form.actionID, XeroNativeAccess.inputs[id] != nil,
              form.fields == form.submittedFields, let output = form.result,
              output.text("source") == "xero", !output.text("fetched").isEmpty,
              let items = output["items"]?.arrayValue else { return nil }
        let submitted = form.fields
        operation = id
        fields = submitted
        value = output
        rows = items
        let status = output.text("status")
        if ["offline","rateLimited","forbidden","disconnected","unavailable"].contains(status) {
            guard items.isEmpty, output["count"] == nil, output["next"] == nil,
                  output["titles"] == nil, output["tenant"] == nil else { return nil }
            return
        }
        guard ["ok","empty","partial"].contains(status), status != "empty" || items.isEmpty else { return nil }
        if id == "organisations" {
            guard items.allSatisfy({ XeroNativeAccess.validID($0.fieldID) && !$0.text("name").isEmpty }),
                  Set(items.map(\.fieldID)).count == items.count else { return nil }
            return
        }
        guard XeroNativeAccess.validID(submitted.text("resource")) else { return nil }
        if id == "week" {
            guard output["tenant"] == nil, XeroNativePeriod.valid(output),
                  (items.isEmpty && output["count"] == nil) ||
                    (status == "ok" && items.count == 1 && output["count"]?.intValue != nil &&
                     items.first?["count"] == output["count"]) else { return nil }
            return
        }
        guard output["tenant"] == submitted["resource"] else { return nil }
        if id == "invoice" {
            guard status == "ok", items.count == 1, XeroNativeAccess.validID(submitted.text("id")),
                  items.first?["id"] == submitted["id"] else { return nil }
            return
        }
        guard XeroNativePeriod.valid(output), output["from"] == submitted["from"], output["to"] == submitted["to"]
        else { return nil }
        switch id {
        case "invoices":
            guard output["side"] == submitted["side"],
                  items.allSatisfy({ $0["side"] == submitted["side"] && XeroNativeAccess.validID($0.fieldID) })
            else { return nil }
        case "profit":
            guard output["basis"] == submitted["basis"], !output.strings("titles").isEmpty else { return nil }
        case "payables":
            guard status != "partial" || items.isEmpty else { return nil }
            for group in items {
                guard let count = group["count"]?.intValue, count > 0, !group.text("balance").isEmpty,
                      group.items("top").count == min(3,count),
                      group.items("top").allSatisfy({ XeroNativeAccess.validID($0.fieldID) &&
                          $0["currency"] == group["currency"] && $0.text("side") == "payable" })
                else { return nil }
            }
        default: return nil
        }
    }

    func containsInvoice(_ id: String) -> Bool {
        guard XeroNativeAccess.validID(id) else { return false }
        if operation == "invoices" { return rows.contains { $0.fieldID == id } }
        return operation == "payables" && rows.contains { $0.items("top").contains { $0.fieldID == id } }
    }
}

enum XeroNativeRequest {
    case read(String)
    case original(String)
    case turn(Int)

    func prepare(_ form: ComponentActionForm, allowed: Set<String>, tenants: [String]) -> (String,ComponentJSON)? {
        var fields = form.fields.updating("id",.string(""))
        let operation: String
        switch self {
        case let .read(name):
            guard name != "invoice", XeroNativeAccess.inputs[name] != nil else { return nil }
            operation = name
            fields = fields.updating("page",.string("1"))
        case let .original(id):
            guard let result = XeroNativeResult(form), allowed.contains(result.operation), result.containsInvoice(id)
            else { return nil }
            operation = "invoice"
            fields = fields.updating("id",.string(id))
        case let .turn(target):
            guard let result = XeroNativeResult(form), ["invoices","profit"].contains(result.operation),
                  (1...40).contains(target), target == result.next || target == result.page - 1 else { return nil }
            operation = result.operation
            fields = fields.updating("page",.string(String(target)))
        }
        guard allowed.contains(operation), operation == "organisations" || tenants.contains(fields.text("resource")),
              !["invoices","profit","payables"].contains(operation) || XeroNativePeriod.valid(fields),
              operation != "invoices" || ["payable","receivable"].contains(fields.text("side")),
              operation != "profit" || ["accrual","cash"].contains(fields.text("basis")) else { return nil }
        return (operation,fields)
    }
}
