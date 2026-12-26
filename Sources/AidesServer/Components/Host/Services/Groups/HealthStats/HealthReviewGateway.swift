import AidesCore
import Foundation

/// One foreground read. The paired client selects a bound View; the host
/// resolves the operation, enforces its grant, and creates the report locally.
extension OperationGateway {
    func healthReview(_ body: CJ, device: UUID, service: AidesService) async throws -> CJ {
        guard registry.workspace == service.host.directory else { throw ComponentAdapterError.denied }
        guard let query = HealthReviewQuery(body) else { throw ComponentAdapterError.invalid }
        let initial = await service.store.snapshot()
        let principal = try policy.page(device, in: initial)
        guard principal.workspace == query.workspace, query.revision == (initial.contextRevision ?? 0),
              let package = initial.installed?[query.installation], package.manifest.id == "health",
              package.generation == query.generation else { throw ComponentAdapterError.denied }
        try package.requireClient(body)
        if let widget = query.widget { try HealthTileGate.validate(widget, query: query, in: initial) }
        let jobs = query.choices.compactMap { choice in
            try? HealthReviewRead(query, choice: choice, body: body, state: initial,
                                  gateway: self, device: device, service: service)
        }
        guard !jobs.isEmpty else { throw ComponentAdapterError.denied }
        let results = await withTaskGroup(of: (UUID, CJ).self) { group in
            for job in jobs { group.addTask { (job.choice.binding, await job.load()) } }
            var columns = [UUID: CJ]()
            for await (key, value) in group { columns[key] = value }
            return columns
        }
        try Task.checkCancellation()
        let current = await service.store.snapshot()
        guard try policy.page(device, in: current) == principal,
              current.installed?[query.installation]?.generation == query.generation else {
            throw ComponentAdapterError.denied
        }
        if let widget = query.widget { try HealthTileGate.validate(widget, query: query, in: current) }
        var grants = [ServiceDisplayUse]()
        var expiry = Int(Date.now.timeIntervalSince1970) + (query.widget == nil ? 300 : 60)
        if let id = query.widget?["binding"]?.uuid {
            expiry = min(expiry, current.components.settings[id]?["expires"]?.intValue ?? expiry)
        }
        var columns = [CJ]()
        for choice in query.choices {
            guard let job = jobs.first(where: { $0.choice.binding == choice.binding }), job.current(in: current),
                  let column = results[choice.binding] else {
                columns.append(.object(["source": .string(choice.provider.attribution), "status": .string("denied")]))
                continue
            }
            for binding in [choice.binding, choice.connector] {
                expiry = min(expiry, current.components.settings[binding]?["expires"]?.intValue ?? expiry)
            }
            columns.append(column)
            grants.append(contentsOf: job.reads.map(\.display))
        }
        let report = try ServiceDisplayReport(grants, in: current)
        expiry = min(expiry, Int(report.grant.expiresAt.timeIntervalSince1970))
        guard report.valid(in: current), Double(expiry) > Date.now.timeIntervalSince1970 else {
            throw ComponentAdapterError.denied
        }
        try Task.checkCancellation()
        if query.widget != nil {
            guard let column = columns.first, var fields = try HealthTileGate.project(column).objectValue
            else { throw ComponentAdapterError.denied }
            fields["expires"] = .int(expiry)
            return .object(fields)
        }
        return .object(["metric": .string(query.metric.rawValue), "columns": .array(columns), "expires": .int(expiry)])
    }
}

private struct HealthReviewRead: Sendable {
    struct Read: Sendable {
        let invocation: ComponentInvocation
        let display: ServiceDisplayUse
        let pin: String
    }
    let query: HealthReviewQuery
    let choice: HealthReviewQuery.Choice
    let reads: [Read]

    init(_ query: HealthReviewQuery, choice: HealthReviewQuery.Choice, body: CJ, state: ServerState,
         gateway: OperationGateway, device: UUID, service: AidesService) throws {
        let page = try state.activeBinding(choice.binding)
        let connector = try state.pageConnector(page)
        guard page.kind == .view, page.entry == choice.provider.rawValue, page.version == choice.version,
              page.component == query.installation, page.area == query.area, page.projects.isEmpty,
              connector.id == choice.connector, connector.entry == page.entry, connector.projects.isEmpty,
              connector.version == choice.connectorVersion, let settings = state.components.settings[connector.id],
              settings["connection"]?.uuid == choice.connection,
              let definition = state.installed?[page.component]?.definition(page),
              let version = definition["presentationVersion"]?.intValue, query.presentations.contains(version),
              let source = definition["dataSources"]?.list.first(where: {
                  $0["operation"] == .string(choice.operation)
              })?["id"]?.stringValue else { throw ComponentAdapterError.denied }
        if let resource = state.components.settings[page.id]?["configuration"]?["resource"],
           resource != .string(choice.resource) { throw ComponentAdapterError.denied }
        self.query = query
        self.choice = choice
        reads = try query.window.ranges.map { range in
            let id = UUID()
            let input = query.input(choice, range: range)
            let payload: CJ = .object([
                "action": .string("invoke"), "readOnly": .bool(true), "operation": .string(choice.operation),
                "binding": .id(page.id), "version": .int(page.version), "area": .id(query.area),
                "workspaceID": .id(query.workspace), "requestID": .id(id), "source": .string(source),
                "hostCapabilities": body["hostCapabilities"] ?? .null, "presentationVersion": .int(version),
                "input": input
            ])
            let invocation = ComponentInvocation(device: device, source: .page(page), binding: connector,
                payload: payload, settings: settings, id: id, store: service.store, gateway: gateway,
                host: service.host, areaEpoch: state.components.areaEpochs?[query.area], healthReview: true)
            let operation = try invocation.resolve(state, name: choice.operation)
            let display = try ServiceDisplayUse(operation, binding: connector, input: input, in: state)
            _ = try ServiceDisplayReport([display], in: state)
            return Read(invocation: invocation, display: display, pin: try invocation.hostGrant(operation, in: state))
        }
    }

    func current(in state: ServerState) -> Bool {
        reads.allSatisfy { read in
            guard read.display.valid(in: state),
                  let op = try? read.invocation.resolve(state, name: choice.operation), op == read.display.operation
            else { return false }
            return (try? read.invocation.hostGrant(op, in: state)) == read.pin
        }
    }

    func load() async -> CJ {
        var stats = HealthStatistics(query: query, choice: choice)
        do {
            for read in reads {
                try Task.checkCancellation()
                let state = await read.invocation.store.snapshot()
                guard current(in: state) else { throw ComponentAdapterError.denied }
                if let widget = query.widget { try HealthTileGate.validate(widget, query: query, in: state) }
                let response = try await read.invocation.dispatch()
                try Task.checkCancellation()
                guard response["status"] == .string("ok"), let data = response["data"]
                else { throw ComponentAdapterError.unavailable }
                if try !stats.consume(data) { break }
            }
            return stats.column
        } catch {
            // No provider diagnostics, partial raw records or denied readings.
            return .object(["status": .string("unavailable"), "source": .string(choice.provider.attribution)])
        }
    }
}
