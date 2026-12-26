import AidesCore
import Foundation

extension ComponentChatCard {
    var resultNotice: ExternalServiceState? {
        if let serviceStatus { return ExternalServiceState.resolve(serviceStatus) ?? .unavailable }
        return partial ? .partial : nil
    }

    var showsEmptyState: Bool { rows.isEmpty && resultNotice == nil }

    func hasRecordLink(_ index: Int, metadata: ComponentJSON) -> Bool {
        page != nil && expires == nil && rows.indices.contains(index)
            && metadata["recordLinks"]?.arrayValue?.contains(.number(Double(index))) == true
    }
}

/// Layout is inferred only within array paths confirmed by the host's output
/// schema. Top-level figures stay in the summary, and two arrays can never
/// supply each other's labels, even if their leaves have identical names.
struct ChatCardSeries: Identifiable {
    let label: PageColumn
    let amount: PageColumn
    let indices: [Int]
    var id: String { amount.key }

    static func resolve(card: ComponentChatCard, metadata: ComponentJSON,
                        columns: [PageColumn], order: [Int]) -> [Self] {
        guard card.layout == "chart", let groups = metadata["arrays"]?.objectValue else { return [] }
        let coordinates = card.fields.contains("preview.x") && card.fields.contains("preview.y")
        func group(_ field: PageColumn) -> String? {
            // Even a partial or malformed coordinate projection must never
            // turn into a categorical bar chart.
            guard !coordinates || !ChatCardPlot.fields.contains(field.key),
                  let path = groups[field.key]?.stringValue, !path.isEmpty,
                  field.key.hasPrefix(path + ".") else { return nil }
            return path
        }
        return columns.compactMap { amount in
            guard let path = group(amount) else { return nil }
            let indices = order.filter { index in
                guard card.rows.indices.contains(index), let value = card.rows[index][amount.key] else { return false }
                if case .number(let number) = value { return number.isFinite }
                return amount.numeric && Double(value.printable)?.isFinite == true
            }
            guard !indices.isEmpty, let label = columns.first(where: { field in
                field.key != amount.key && !field.numeric && group(field) == path &&
                    indices.allSatisfy { card.rows[$0][field.key]?.stringValue?.isEmpty == false }
            }) else { return nil }
            return Self(label:label, amount:amount, indices:indices)
        }
    }
}

extension ComponentChatCard {
    /// Labels describe the operation. The binding name is provenance, always
    /// left verbatim, including when it happens to look like a message key.
    func sourceLabel(metadata: ComponentJSON) -> String {
        let copy = metadata.componentCopy
        func localized(_ field: String, key: String) -> String? {
            guard metadata[field] == .string(ComponentMessages.marker + key),
                  let label = copy.message(key), !label.isEmpty else { return nil }
            return label
        }
        let title = localized("component", key:"component.name") ?? component
        let repeatsTitle = [title,component].contains { source == $0 || source.hasPrefix($0 + " · ") }
        var parts = repeatsTitle ? [source] : [title,source]
        if let name = localized("operation", key:"op." + operation), !parts.contains(name) {
            parts.append(name)
        }
        return parts.joined(separator:" · ")
    }
}
