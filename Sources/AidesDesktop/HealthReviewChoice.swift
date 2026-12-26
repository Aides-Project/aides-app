import AidesCore
import Foundation

/// The report and its single-value dashboard projection share a page lease.
/// Labels are for display only, never used to resolve a connection.
struct HealthReviewChoice: Identifiable, Equatable {
    let page: ComponentJSON
    let connector: ComponentJSON
    let metric: String
    let label: String
    var id: String { page.fieldID + "/" + metric }
    var provider: String { connector.text("entry") }
    var source: String { provider == "polar" ? "Polar" : "Google Health" }
    var selection: ComponentJSON {
        .object(["provider": .string(provider), "binding": .string(page.fieldID),
                 "version": page["version"] ?? .null, "connector": .string(connector.fieldID),
                 "connectorVersion": connector["version"] ?? .null, "connection": connector["connection"] ?? .null])
    }

    @MainActor static func candidates(_ client: ComponentClient, item: ComponentJSON) -> [Self] {
        guard item["manifest"]?.fieldID == "health", item.canJoinArea, client.members.contains(item),
              client.areaEnabled, client.project == nil, client.chatProject == nil else { return [] }
        var result = [Self]()
        for page in client.pages("view") where page["installation"] == item["id"] {
            guard let connector = client.bindings.first(where: { $0["id"] == page["connector"] }),
                  connector["entry"] == page["entry"], connector.items("projects").isEmpty,
                  let account = client.connections.first(where: { $0["id"] == connector["connection"] }),
                  let definition = item["connectors"]?[connector.text("entry")],
                  let policy = ComponentDataPurposeSelection(connector: definition, draft: connector)
            else { continue }
            let presentation = client.pagePresentation(page)
            guard !presentation.needsReview else { continue }
            for op in policy.operations where policy.limit(for: op).contains(.display) {
                let metric: String, resource: String, source: String
                switch (connector.text("entry"), op.fieldID) {
                case ("polar","sleep"): source = "Polar"; metric = "sleep"; resource = metric
                case ("polar","training"): source = "Polar"; metric = "activity"; resource = "training"
                case ("googlehealth","googlesleep"): source = "Google Health"; metric = "sleep"; resource = metric
                case ("googlehealth","exercise"): source = "Google Health"; metric = "activity"; resource = metric
                case ("googlehealth","weight"): source = "Google Health"; metric = "weight"; resource = metric
                default: continue
                }
                guard policy.choices(for: resource).contains(.display),
                      account["serviceOperations"] == nil || account.strings("serviceOperations").contains(op.fieldID),
                      page["configuration"]?["resource"].map({ $0 == .string(resource) }) ?? true else { continue }
                let label = [source, presentation.sourceSummary, String(account.fieldID.prefix(8))]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
                result.append(Self(page: page, connector: connector, metric: metric, label: label))
            }
        }
        return result
    }

    @MainActor func week(_ client: ComponentClient, item: ComponentJSON, widget: ComponentJSON) async throws -> ComponentJSON {
        try await Self.read(client, item: item, selected: [self], days: 7, through: .now, widget: widget)
    }

    @MainActor static func read(_ client: ComponentClient, item: ComponentJSON, selected: [Self], days: Int,
                                through: Date, unit: String = "kg", origin: String = "both", heartRate: Bool = false,
                                widget: ComponentJSON? = nil) async throws -> ComponentJSON {
        let epoch = client.epoch
        let layout = client.widgetRevision
        let active = candidates(client, item: item)
        guard let first = selected.first, (1...2).contains(selected.count),
              selected.allSatisfy({ active.contains($0) && $0.metric == first.metric }),
              let revision = client.revision, let area = client.area,
              let generation = item["generation"], let workspace = client.catalog?["workspaceID"]
        else { throw ServerError.invalidResponse }
        var body: [String: ComponentJSON] = [
            "area": .string(area.uuidString), "workspaceID": workspace, "generation": generation,
            "installation": .string(item.fieldID), "revision": .number(Double(revision)), "metric": .string(first.metric),
            "through": .string(CivilDate.key(through)), "days": .number(Double(days)),
            "sources": .array(selected.map(\.selection)), "hostCapabilities": HostCapability.advertisement,
            "presentationVersions": .array(NativePresentation.supported.map { .number(Double($0)) })
        ]
        if let widget {
            guard first.page["connector"] == widget["connector"], client.bindings.contains(widget) else {
                throw ServerError.invalidResponse
            }
            body["widget"] = .object(["binding": .string(widget.fieldID), "version": widget["version"] ?? .null,
                                     "widgetRevision": .number(Double(layout ?? 0))])
            body["compare"] = .bool(false)
        } else if first.metric == "weight" {
            body["unit"] = .string(unit)
            body["origin"] = .string(origin)
        } else if first.metric == "activity" && heartRate && selected.contains(where: { $0.provider == "polar" }) {
            body["heartRate"] = .bool(true)
        }
        let response = try await client.request("healthReview", body)
        try Task.checkCancellation()
        guard client.epoch == epoch, client.revision == revision, candidates(client, item: item) == active,
              widget == nil || layout == client.widgetRevision,
              let expiry = response["expires"]?.intValue, Double(expiry) > Date.now.timeIntervalSince1970 else {
            throw ServerError.invalidResponse
        }
        return response
    }
}
