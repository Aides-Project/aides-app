import AidesCore
import Foundation

/// One native, in-memory read. Each column goes through its own installed
/// operation and account. No combined result enters component state, approval
/// receipts, model tools, cache, link permits or workspace storage.
extension OperationGateway {
    func websiteComparison(_ body: CJ, device: UUID, service: AidesService) async throws -> CJ {
        guard registry.workspace == service.host.directory else { throw ComponentAdapterError.denied }
        guard let query = AnalyticsQuery(body) else { throw ComponentAdapterError.invalid }
        let state = await service.store.snapshot()
        let principal = try policy.page(device, in: state)
        guard principal.workspace == query.workspace, let package = state.installed?[query.installation],
              package.generation == query.generation, package.manifest.id == "website-analytics" else {
            throw ComponentAdapterError.denied
        }
        try package.requireClient(body)
        var jobs: [AnalyticsQuery.Source: AnalyticsRead] = [:]
        var summary = AnalyticsSummary(query: query)
        for (source, selection) in query.selections {
            jobs[source] = try? AnalyticsRead(source, selection, query: query, body: body, in: state,
                                              gateway: self, device: device, service: service)
        }
        let responses = await withTaskGroup(of: (AnalyticsQuery.Source, CJ).self) { group in
            for (source, job) in jobs {
                group.addTask { (source, await job.load()) }
            }
            var results: [AnalyticsQuery.Source:CJ] = [:]
            for await (source, result) in group { results[source] = result }
            return results
        }
        try Task.checkCancellation()
        let live = await service.store.snapshot()
        guard try policy.page(device, in: live) == principal,
              live.installed?[query.installation]?.generation == query.generation else {
            throw ComponentAdapterError.denied
        }
        var uses: [ServiceDisplayUse] = []
        for (source, job) in jobs {
            guard job.current(in: live), let data = responses[source],
                  summary.accept(data, from: source, connectorVersion: job.invocation.binding.version,
                                 packageVersion: package.manifest.version, snapshot: job.invocation.id)
            else { continue }
            uses.append(job.display)
        }
        guard !uses.isEmpty else {
            return .object(["status": .string("unavailable"), "columns": .object(summary.columns)])
        }
        let report = try ServiceDisplayReport(uses, in: live, project: query.project)
        let expiry = min(report.grant.expiresAt, Date.now.addingTimeInterval(300))
        guard report.valid(in: live), expiry > .now else { throw ComponentAdapterError.denied }
        try Task.checkCancellation()
        return .object(["status": .string(summary.coverage), "columns": .object(summary.columns),
                        "domain": .string(summary.domain),
                        "expires": .int(Int(expiry.timeIntervalSince1970))])
    }
}

private struct AnalyticsRead: Sendable {
    let invocation: ComponentInvocation
    let display: ServiceDisplayUse
    let pin: String

    init(_ source: AnalyticsQuery.Source, _ selection: AnalyticsQuery.Selection, query: AnalyticsQuery,
         body: CJ, in state: ServerState, gateway: OperationGateway, device: UUID, service: AidesService) throws {
        let page = try state.activeBinding(selection.page)
        let connector = try state.pageConnector(page)
        guard page.kind == .view, page.version == selection.version, page.component == query.installation,
              page.area == query.area, connector.entry == source.rawValue,
              let settings = state.components.settings[connector.id],
              let definition = state.installed?[page.component]?.definition(page),
              let sourceID = definition["dataSources"]?.list.first(where: {
                  $0["operation"] == .string("report")
              })?["id"]?.stringValue else { throw ComponentAdapterError.denied }
        let id = UUID()
        let input = query.input(for: source, resource: selection.resource)
        var fields: [String:CJ] = [
            "action": .string("invoke"), "readOnly": .bool(true), "operation": .string("report"),
            "binding": .id(page.id), "version": .int(page.version), "area": .id(query.area),
            "workspaceID": .id(query.workspace), "requestID": .id(id), "input": input, "source": .string(sourceID)
        ]
        fields["hostCapabilities"] = body["hostCapabilities"]
        if let version = definition["presentationVersion"] {
            guard let required = version.intValue, query.presentations.contains(required) else {
                throw ComponentAdapterError.denied
            }
            fields["presentationVersion"] = version
        }
        if let configured = state.components.settings[page.id]?["configuration"]?["resource"] {
            guard configured.stringValue?.utf8.elementsEqual(selection.resource.utf8) == true else {
                throw ComponentAdapterError.denied
            }
        }
        fields["project"] = query.project.map(CJ.id)
        let invocation = ComponentInvocation(device: device, source: .page(page), binding: connector,
            payload: .object(fields), settings: settings, id: id, store: service.store, gateway: gateway,
            host: service.host, areaEpoch: state.components.areaEpochs?[query.area])
        let operation = try invocation.resolve(state, name: "report")
        guard let execution = operation["execution"], execution["adapter"] == .string("host"),
              execution["profile"]?["id"] == .string(source.rawValue),
              operation["connection"] == .string(source.rawValue),
              !ComponentInvocation.needsApproval(operation, payload: invocation.payload) else {
            throw ComponentAdapterError.denied
        }
        let use = try ServiceDisplayUse(operation, binding: connector, input: input, in: state)
        _ = try ServiceDisplayReport([use], in: state, project: query.project)
        self.display = use
        self.invocation = invocation
        self.pin = try invocation.hostGrant(operation, in: state)
    }

    func current(in state: ServerState) -> Bool {
        guard display.valid(in: state), let operation = try? invocation.resolve(state, name: "report"),
              operation == display.operation else { return false }
        return (try? invocation.hostGrant(operation, in: state)) == pin
    }

    func load() async -> CJ {
        do {
            try Task.checkCancellation()
            guard current(in: await invocation.store.snapshot()) else { throw ComponentAdapterError.denied }
            let response = try await invocation.dispatch()
            guard response["status"] == .string("ok"), let data = response["data"] else {
                throw ComponentAdapterError.unavailable
            }
            return data
        } catch ComponentAdapterError.denied {
            return .object(["status": .string("denied")])
        } catch {
            return .object(["status": .string("unavailable")])
        }
    }
}
