import AidesCore
import Foundation

/// A pure projection of the same validated layout and scoped read batch used by
/// ComponentRenderer. This type has no client, grants, operation or sample data.
struct WidgetLiveProjection {
    let page: ComponentPage
    let data: [String: ComponentJSON]
    let fields: ComponentJSON
    var driveLabels: DriveSourceLabels?
    var webDAVOperations: Set<String> = []
    var cloudflareOperations: Set<String>?

    /// Descend only into transparent layout groups. In particular, do not
    /// surface controls inside row editors, sheets or a hidden ancestor.
    var controls: [ComponentJSON] {
        var leaves = [ComponentJSON]()
        func visit(_ nodes: [ComponentJSON]) {
            for node in nodes where node["visibleWhen"] == nil || fields.flag(node.text("visibleWhen")) {
                switch node.text("type") {
                case "stack", "group", "row", "form": visit(node.items("children"))
                default: leaves.append(node)
                }
            }
        }
        visit(page.controls)
        return leaves
    }

    func model(title: String, size: WidgetGridSize, presentation: WidgetPresentation? = nil,
               message: String? = nil, result: ComponentJSON? = nil, resultAction: String? = nil) -> WidgetFaceModel {
        let limit = presentation?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)
        func face(_ state: WidgetFaceState, _ rows: [WidgetFaceRow] = [], notice: String? = nil) -> WidgetFaceModel {
            WidgetFaceModel(title: title, size: size, state: state, rows: rows,
                            trend: WidgetFaceModel.trendPoints(rows.prefix(limit)),
                            message: message ?? notice, presentation: presentation)
        }
        let nodes = controls
        if let result, let action = resultAction, page.action(action) != nil,
           let node = nodes.first(where: { $0.text("type") == "result" && $0.text("action") == action }) {
            let output = node["itemsKey"]?.stringValue.map { result[$0] ?? .null } ?? result
            let rows = records(node, output, limit: limit)
            if !rows.isEmpty { return face(.normal, rows) }
            if output.arrayValue?.isEmpty == true || output["items"]?.arrayValue?.isEmpty == true {
                return face(.empty)
            }
            return face(.error, notice: page.errorMessage)
        }

        let live = nodes.filter { node in
            guard let source = node["source"]?.stringValue, data[source] != nil else { return false }
            return page.sources.contains { $0.fieldID == source }
        }
        guard !live.isEmpty || page.sources.isEmpty else { return face(.error, notice: page.errorMessage) }
        let partial = live.contains { data[$0.text("source")]?.flag("partial") == true }
        let incomplete = partial ? L10n.text("Some results are incomplete.") : nil
        let empty = page.primaryListEmpty(data: data, fields: fields)
        if empty && live.contains(where: { ["list", "table"].contains($0.text("type")) }) {
            return face(.empty, notice: page.emptyMessage)
        }

        // Prefer actual records to source names, IDs and timestamps surrounding
        // a collection. A metadata-only response must not masquerade as a row.
        var rows = [WidgetFaceRow]()
        for node in live where ["list", "table"].contains(node.text("type")) {
            guard let response = data[node.text("source")], rows.count < limit else { break }
            rows += records(node, response, limit: limit - rows.count)
        }
        let scalarNodes = live.filter { ["stat", "text", "badge", "tag", "progress"].contains($0.text("type")) }
        let readings = scalarNodes.compactMap(reading)
        // A summary may include an empty items array alongside a real count,
        // including zero. That is not an empty collection widget.
        if empty && !readings.contains(where: \.stat) { return face(.empty, notice: page.emptyMessage) }
        rows += Self.summary(readings, limit: limit - rows.count)
        if !rows.isEmpty { return face(.normal, rows, notice: incomplete) }
        if page.sources.isEmpty {
            let text = nodes.compactMap { node -> WidgetFaceRow? in
                guard node.text("type") == "text", node["arguments"] == nil, node["source"] == nil,
                      let key = node["text"]?.stringValue else { return nil }
                return WidgetFaceRow(title: page.localize(node.text("title")), value: page.localize(key))
            }
            if !text.isEmpty { return face(.normal, text) }
        }
        return face(.error, notice: incomplete ?? page.errorMessage)
    }

    private func columns(_ node: ComponentJSON) -> [PageColumn] {
        let labels = driveLabels?.labels(for: node, page: page)
            ?? CloudflareBinding.labels(node, page: page, action: nil, operations: cloudflareOperations)
            ?? page.resultLabels(for: node, actionID: nil, connector: nil, webDAVOperations: webDAVOperations)
        return node.strings("fields").map { PageColumn($0, in: node, page: page, resultLabels: labels) }
    }

    private static func display(_ raw: ComponentJSON?, column: PageColumn) -> String? {
        guard let raw, !column.detailOnly else { return nil }
        switch raw {
        case .number(let value) where value.isFinite: break
        case .bool, .string: break
        default: return nil
        }
        let text = column.display(raw)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    private struct Reading {
        let source: String
        let key: String
        let label: String
        let value: String
        let stat: Bool
    }

    private func reading(_ node: ComponentJSON) -> Reading? {
        // A scalar control renders only its first field, even if later fields
        // were supplied. Never replace a missing value with another column.
        let source = node.text("source")
        guard let response = data[source], let column = columns(node).first,
              let value = Self.display(response[column.key] ?? ComponentPage.rows(response).first?[column.key],
                                       column: column) else { return nil }
        let name = column.key == "title" ? page.sources.first { $0.fieldID == source }?["name"]?.stringValue : nil
        let title = name ?? node["title"]?.stringValue ?? node["accessibility"]?.stringValue
        return Reading(source: source, key: column.key, label: title.map(page.localize) ?? column.label,
                       value: value, stat: node.text("type") == "stat")
    }

    private static func summary(_ values: [Reading], limit: Int) -> [WidgetFaceRow] {
        guard limit > 0 else { return [] }
        let metrics = values.filter(\.stat)
        // A comparison with a separate named read per group (e.g. most
        // recent vs failed deployments) needs one row per source first.
        if metrics.isEmpty, Set(values.map(\.source)).count > 1 {
            let groups = values.filter { $0.key == "title" }.map { item in
                let state = values.first { $0.source == item.source && $0.key == "state" }
                return WidgetFaceRow(title: item.label, value: item.value, detail: state?.value)
            }
            if !groups.isEmpty { return Array(groups.prefix(limit)) }
        }
        let primary = metrics.filter { !["date", "unit", "asOf", "fetchedAt", "cacheState"].contains($0.key) }
        let lead = primary.first { ["elapsed", "kcal", "temp"].contains($0.key) }
            ?? primary.first ?? metrics.first ?? values.first { $0.key == "title" } ?? values.first
        guard let lead else { return [] }
        let unit = values.first { $0.source == lead.source && $0.key == "unit" && lead.key != "unit" }
        let context = values.first {
            $0.source == lead.source && ["date", "project", "cacheState", "stale", "status"].contains($0.key)
                && $0.key != lead.key
        }
        let amount = unit.map { lead.value + " " + $0.value } ?? lead.value
        var rows = [WidgetFaceRow(title: lead.label, value: amount, detail: context?.value)]
        let remaining = metrics + values.filter { !$0.stat }
        for reading in remaining where rows.count < limit {
            if reading.source == lead.source {
                if reading.key == lead.key || reading.key == unit?.key { continue }
                if reading.key == context?.key && reading.key == "date" { continue }
            }
            rows.append(.init(title: reading.label, value: reading.value))
        }
        return rows
    }

    func records(_ node: ComponentJSON, _ response: ComponentJSON, limit: Int) -> [WidgetFaceRow] {
        let columns = columns(node).filter { !$0.detailOnly }
        guard !columns.isEmpty else { return [] }
        return ComponentPage.rows(response).prefix(limit).compactMap { record($0, columns: columns) }
    }

    private func record(_ row: ComponentJSON, columns: [PageColumn]) -> WidgetFaceRow? {
        let cells = columns.compactMap { column -> Reading? in
            guard let text = Self.display(row[column.key], column: column) else { return nil }
            return Reading(source: "", key: column.key, label: column.label, value: text, stat: false)
        }
        guard let first = cells.first else { return nil }
        func cell(_ key: String) -> String? { cells.first { $0.key == key }?.value }
        // All-day agenda rows carry empty time and zone strings. Only use
        // the flag when it is among the visible, non-detail columns.
        if let date = cell("date"), let name = cell("title"), columns.contains(where: { $0.key == "time" }) {
            let when = row["allDay"] == .bool(true) && cell("allDay") != nil
                ? columns.first { $0.key == "allDay" }?.label : cell("time")
            return .init(title: name, value: [date, when].compactMap { $0 }.joined(separator: " "),
                         detail: cell("timeZone"))
        }
        if let unit = cell("unit"), let value = cell("value") ?? cell("state") {
            let name = [cell("title"), cell("economy"), cell("year")].compactMap { $0 }.joined(separator: " ")
            return .init(title: name.isEmpty ? first.label : name, value: value + " " + unit, detail: cell("indicator"))
        }
        let name = cells.first { $0.key == "title" } ?? first
        let rest = cells.filter { $0.key != name.key }
        let reading = rest.first { ["interval", "due", "nextDate", "progress", "count", "balance"].contains($0.key) }
            ?? rest.first
        guard let reading else { return .init(title: first.label, value: first.value) }
        var value = reading.value
        if ["minutes", "size"].contains(reading.key), case .number = row[reading.key],
           let column = columns.first(where: { $0.key == reading.key }), column.unit == nil,
           !column.numeric, column.spec["label"] != nil {
            value += " " + reading.label
        }
        let details = rest.filter { $0.key != reading.key }.prefix(2).map(\.value)
        return .init(title: name.value, value: value, detail: details.isEmpty ? nil : details.joined(separator: " "))
    }
}
