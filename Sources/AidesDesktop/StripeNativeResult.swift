import AidesCore
import Foundation

/// Bind the banner, rows and page controls to one submitted query. Invoice
/// totals come from the full server scan, never from the current ten rows.
struct StripeNativeResult: Equatable {
    let operation: String
    let fields: ComponentJSON
    let output: ComponentJSON
    let rows: [ComponentJSON]
    let page: Int?
    let next: Int?
    var status: String { output.text("status") }
    var completeScan: Bool { ["ok","empty"].contains(status) }

    init?(_ form: ComponentActionForm, account: String) {
        guard let name = form.actionID, let inputs = StripeNativeAccess.inputs[name],
              form.submittedFields == form.fields, form.submittedRow == .null,
              form.fields["resource"] == .string(account),
              let value = form.result, value.text("source") == "stripe", value.text("environment") == "sandbox",
              value.text("unit") == "minor", let items = value["items"]?.arrayValue,
              let fetched = try? Date(value.text("fetched"),strategy:.iso8601),
              fetched.ISO8601Format() == value.text("fetched") else { return nil }
        let state = value.text("status"), fields = form.fields
        let success = ["ok","partial","empty"].contains(state)
        let header: Set<String> = ["currency","invoicePaid","remaining","allocated","matched"]
        var keys: Set<String> = ["source","environment","unit","status","fetched","items"]
        if !success {
            guard ["offline","rateLimited","unavailable","forbidden"].contains(state), items.isEmpty else { return nil }
            if state == "rateLimited" {
                guard let delay = value["retryAfter"]?.intValue, delay >= 5 else { return nil }
                keys.insert("retryAfter")
            }
        } else if state != "partial", (state == "empty") != items.isEmpty { return nil }
        if let key = inputs["page"] {
            let raw = fields.text(key).isEmpty ? "1" : fields.text(key)
            guard let index = Int(raw), String(index) == raw, (1...40).contains(index), items.count <= 10 else { return nil }
            page = index
            if let cursor = value["next"] {
                guard success, items.count == 10, index < 40, cursor == .string(String(index + 1)) else { return nil }
                next = index + 1
                keys.insert("next")
            } else { next = nil }
        } else { page = nil; next = nil }
        if inputs["from"] != nil {
            keys.formUnion(["from","to"])
            for key in ["from","to"] {
                let day = value.text(key)
                guard day.wholeMatch(of:/20[0-9]{2}-[0-9]{2}-[0-9]{2}/) != nil,
                      let date = try? Date(day + "T00:00:00Z",strategy:.iso8601),
                      date.ISO8601Format().prefix(10) == day,
                      fields.text(key).isEmpty || day == fields.text(key) else { return nil }
            }
            guard value.text("from") <= value.text("to") else { return nil }
        }
        if name == "allocations", success {
            keys.formUnion(header)
            guard value.text("currency").wholeMatch(of:/[A-Z]{3}/) != nil,
                  let paid = Self.money(value["invoicePaid"]), Self.money(value["remaining"]) != nil else { return nil }
            if state == "partial" {
                guard value["allocated"] == nil, value["matched"] == nil else { return nil }
            } else {
                guard let sum = Self.money(value["allocated"]), value["matched"] == .bool(sum == paid) else { return nil }
            }
        }
        guard let object = value.objectValue, keys.isSuperset(of:object.keys),
              Self.validRows(items,operation:name,fields:fields,output:value) else { return nil }
        operation = name
        self.fields = fields
        output = value
        rows = items
    }

    private static func money(_ value: ComponentJSON?) -> Int? {
        guard let amount = value?.intValue, (0...9_007_199_254_740_991).contains(amount) else { return nil }
        return amount
    }

    private static func validRows(_ rows: [ComponentJSON], operation: String, fields: ComponentJSON,
                                  output: ComponentJSON) -> Bool {
        let prefixes = ["payments":"pi", "charges":"ch", "invoices":"in", "allocations":"inpay", "subscriptions":"sub"]
        var seen: Set<String> = []
        for row in rows {
            let currency = row.text("currency")
            guard currency.wholeMatch(of:/[A-Z]{3}/) != nil else { return false }
            if operation == "overdue" {
                guard let object = row.objectValue, Set(object.keys) == ["currency","count","partialCount","remaining"],
                      let count = row["count"]?.intValue, count > 0, let part = row["partialCount"]?.intValue,
                      (0...count).contains(part), money(row["remaining"]) != nil, seen.insert(currency).inserted
                else { return false }
            } else {
                guard let prefix = prefixes[operation], row.fieldID.hasPrefix(prefix + "_"),
                      row.fieldID.dropFirst(prefix.count + 1).wholeMatch(of:/[A-Za-z0-9]{1,128}/) != nil,
                      seen.insert(row.fieldID).inserted, row["link"] == nil else { return false }
            }
            switch operation {
            case "allocations":
                guard row["invoice"] == fields["invoice"], row["currency"] == output["currency"] else { return false }
            case "charges":
                guard row["payment"] == fields["payment"] else { return false }
            default:
                guard fields.text("currency").isEmpty || fields.text("currency").uppercased() == currency else { return false }
            }
        }
        return true
    }

    func turning(to index: Int) -> ComponentJSON? {
        guard let page, let key = StripeNativeAccess.inputs[operation]?["page"], index > 0,
              completeScan || status == "partial", index == page - 1 || index == next else { return nil }
        var result = fields.updating(key,.string(String(index)))
        // Pin relative date defaults across midnight, including a previous-page read.
        for key in ["from","to"] where output[key] != nil { result = result.updating(key,output[key]) }
        return result
    }

    func selecting(_ id: String, allowed: Set<String>) -> ComponentJSON? {
        guard allowed.contains(operation), rows.contains(where: { $0.fieldID == id }) else { return nil }
        if operation == "invoices", allowed.contains("allocations") {
            return fields.updating("invoice",.string(id)).updating("allocationPage",.string("1"))
        }
        if operation == "payments", allowed.contains("charges") {
            return fields.updating("payment",.string(id)).updating("chargePage",.string("1"))
        }
        return nil
    }
}
