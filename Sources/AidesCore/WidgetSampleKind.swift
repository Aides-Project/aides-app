/// Legacy pages have no samples. Derive a finite display archetype from the
/// declared visual fields. The catalog never needs to send the fields, layout,
/// data requests or their arguments, and names confer no special privileges.
package enum WidgetSampleKind: String, Sendable, CaseIterable {
    case events, tasks, review, reading, journey, file, art, entries
    case unread, important, pending, received, posts, health
    case net, invoices, requests, hitRate, weather, nutrition, elapsed, system
    case room, repository, status, issueCount, total

    package static func derive(page: ComponentJSON) -> Self {
        var fields = Set<String>()
        var nodes = Array((page["layout"]?.arrayValue ?? []).prefix(256))
        var hasStat = false
        var index = 0
        while index < nodes.count {
            let node = nodes[index]
            index += 1
            if node["type"] == .string("stat") { hasStat = true }
            for field in (node["fields"]?.arrayValue ?? []).prefix(64) {
                if let name = field.stringValue { fields.insert(name) }
            }
            let remaining = 256 - nodes.count
            nodes.append(contentsOf: (node["children"]?.arrayValue ?? []).prefix(remaining))
        }
        let operation = page["dataSources"]?.arrayValue?.first?["operation"]?.stringValue
        func has(_ names: String...) -> Bool { names.allSatisfy(fields.contains) }

        if has("time", "date", "allDay") || has("start", "end", "allDay") || has("topic", "start") {
            return .events
        }
        if has("unread", "updated") { return .unread }
        if has("count", "stale", "updated") {
            switch operation {
            case "important": return .important
            case "pending": return .pending
            case "today": return .received
            default: return .total
            }
        }
        if has("sum", "total") { return .net }
        if has("hitRate") { return .hitRate }
        if has("requests", "errors") { return .requests }
        if has("temp", "unit") || operation == "forecast" { return .weather }
        if has("kcal") { return .nutrition }
        if has("cpuPercent") { return .system }
        if has("repository", "branch") { return .repository }
        if has("signal", "elapsed") { return .elapsed }
        if has("room", "state", "unit") { return .room }
        if has("question", "nextDate") { return .review }
        if has("route", "minutes") { return .journey }
        if has("title", "progress") { return .reading }
        if has("objectID", "citation") { return .art }
        if has("modified") || has("mediaType") { return .file }
        if has("errors") || operation == "trend" { return .issueCount }
        if has("due") || has("assignee") || operation == "due" { return .tasks }
        if has("drafts") || operation == "queue" { return .posts }
        if fields.isEmpty {
            // Only native panels own these data sources. No request, script,
            // account, HealthKit or device lookup is necessary to preview them.
            switch operation {
            case "overdue", "week": return .invoices
            case "low", "report": return .total
            case nil:
                let labels = nodes.compactMap { $0["text"]?.stringValue }
                if labels.contains("@l10n:tile.hidden"), labels.contains(where: { $0.hasSuffix(".review") }) {
                    return .health
                }
                if labels.contains("@l10n:tile.drafts") { return .posts }
            default: break
            }
        }
        if has("status") && !has("title") || has("time", "stale") { return .status }
        return hasStat ? .total : .entries
    }
}
