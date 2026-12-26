import AidesCore
import Foundation

/// Additional checks for a one-shot, native-only health review. The service
/// remains View-only. The card cannot contribute an operation or a parameter.
enum HealthTileGate {
    static func validate(_ widget: CJ, query: HealthReviewQuery, in state: ServerState) throws {
        guard widget == query.widget, let id = widget["binding"]?.uuid,
              widget["widgetRevision"] == .int(state.components.widgetRevision ?? 0),
              let choice = query.choices.first, query.choices.count == 1,
              let package = state.installed?[query.installation], package.manifest.id == "health",
              package.generation == query.generation else { throw ComponentAdapterError.denied }
        let card = try state.activeBinding(id)
        let view = try state.activeBinding(choice.binding)
        let connector = try state.pageConnector(card)
        guard card.kind == .widget, card.projects.isEmpty, card.area == query.area,
              card.version == widget["version"]?.intValue, card.component == query.installation,
              state.components.widgetLayout?[id]?["hidden"] != .bool(true),
              card.entry == choice.provider.rawValue, connector.entry == card.entry,
              connector.id == choice.connector, connector.version == choice.connectorVersion,
              view.kind == .view, view.projects.isEmpty, view.entry == card.entry,
              view.version == choice.version, try state.pageConnector(view).id == connector.id,
              let page = package.definition(card), page["target"] == .string(view.entry),
              page["refresh"] == nil, (page["actions"] ?? .array([])) == .array([]),
              (page["dataSources"] ?? .array([])) == .array([])
        else { throw ComponentAdapterError.denied }
        // Match desktop navigation. Do not guess between two eligible Views.
        for other in state.bindings ?? [] where other.kind == .view && other.id != view.id &&
                other.area == card.area && other.component == card.component && other.entry == card.entry &&
                other.projects.isEmpty && other.enabled && state.bindingInTime(other.id) {
            if (try? state.pageConnector(other).id) == connector.id { throw ComponentAdapterError.denied }
        }
        if let resource = state.components.settings[id]?["configuration"]?["resource"],
           resource != .string(choice.resource) { throw ComponentAdapterError.denied }
    }

    /// Rebuild the reply from primitives. Never forward records, identifiers,
    /// comparisons, filters, timestamps of individual samples or diagnostics.
    static func project(_ column: CJ) throws -> CJ {
        guard let status = column["status"]?.stringValue,
              ["ok", "empty", "partial", "offline", "rateLimited", "unavailable"].contains(status),
              let source = column["source"]?.stringValue, ["Polar", "Google Health"].contains(source)
        else { throw ComponentAdapterError.denied }
        if ["offline", "rateLimited", "unavailable"].contains(status) {
            return .object(["status": .string(status), "source": .string(source)])
        }
        guard let fetched = column["fetched"]?.intValue, fetched > 0 else { throw ComponentAdapterError.denied }
        var output: [String:CJ] = ["status": .string(status), "source": .string(source), "fetched": .int(fetched)]
        if status == "ok" || status == "partial" {
            guard let current = column["current"], let valid = current["valid"]?.intValue,
                  (0...7).contains(valid), current["missing"] == .int(7 - valid),
                  let unit = current["unit"]?.stringValue, ["seconds", "kg"].contains(unit)
            else { throw ComponentAdapterError.denied }
            var fields: [String:CJ] = ["valid": .int(valid), "missing": .int(7 - valid), "unit": .string(unit)]
            if valid > 0 {
                guard case .number(let mean) = current["mean"], mean.isFinite, mean >= 0
                else { throw ComponentAdapterError.denied }
                fields["mean"] = .number(mean)
            }
            output["current"] = .object(fields)
        }
        return .object(output)
    }
}
