import AidesCore
import Foundation

/// A narrow, live read. Never issue a transferable file token or return the
/// worker's unfiltered projection, including on a malformed or stale response.
enum WorkbookMetric {
    static func selected(_ binding: ComponentBinding, settings: CJ, target: UUID?) throws -> ComponentFileGrant {
        let grants = try HostFileSelection.grants(settings)
        guard let target, grants.count == 1, let grant = grants["source"],
              grant.actions == ["metric"], grant.metric?.isValid == true, grant.target == target,
              grant.area == binding.area, grant.installation == binding.component, grant.entry == binding.entry,
              grant.binding == binding.id, settings["resources"] == .array([.string(grant.resource)]),
              grant.pin.name != nil, grant.pin.version != nil,
              (1...FormatRegistration.maxBytes).contains(grant.pin.size) else { throw ComponentAdapterError.denied }
        return grant
    }

    // Foreground validity probe for a value already on screen. No Office
    // process, bytes, handles, addresses, or workbook metadata cross this API.
    static func checkCurrent(_ page: ComponentBinding, in state: ServerState) throws {
        let connector = try state.pageConnector(page)
        guard page.kind == .widget, page.projects.isEmpty,
              state.components.widgetLayout?[page.id]?["hidden"] != .bool(true),
              let package = state.installed?[connector.component], let definition = package.definition(connector),
              let resource = ComponentCellMetric.resource(in: definition),
              let operation = definition["operations"]?.list.first?["id"]?.stringValue,
              let settings = state.components.settings[connector.id],
              settings["operations"]?.strings.contains(operation) == true,
              package.definition(page)?["dataSources"]?.list.contains(where: { $0["operation"] == .string(operation) }) == true
        else { throw ComponentAdapterError.denied }
        let grant = try selected(connector, settings: settings, target: state.devices?.host)
        guard grant.resource == resource else { throw ComponentAdapterError.denied }
        try grant.pin.withParent { _ in }
    }

    static func execute(_ request: HostRequest, directory: URL) async throws -> CJ {
        try await request.check()
        let state = await request.store.snapshot()
        guard request.caller == "widget", request.capability == "format", request.action == "inspect",
              request.profile == "xlsx", ComponentCellMetric.supports(request.operation),
              request.input == .object(["params":.object(["metric":.bool(true)])]),
              state.workspaceID != nil, request.binding.generation != nil, state.devices?.host == request.target,
              let package = state.installed?[request.binding.component], package.generation != nil,
              let resource = ComponentCellMetric.resource(in: package.definition(request.binding)),
              resource == request.selector else { throw ComponentAdapterError.denied }
        let grant = try selected(request.binding, settings: request.settings, target: request.target)
        guard resource == grant.resource, let metric = grant.metric else { throw ComponentAdapterError.denied }
        return try await FormatCapacity.shared.withSlot {
            let pin = grant.pin
            var bytes = Data()
            while bytes.count < pin.size {
                try await request.check()
                bytes.append(try pin.chunk(bytes.count..<min(bytes.count + (256 << 10), pin.size)))
            }
            let result = try await FormatInvocation(metric: metric).run([bytes], directory: directory) {
                try await request.check()
                try pin.withParent { _ in }
            }
            let answer = try project(result.result, metric: metric)
            try await request.check()
            try await WorkbookObservation.shared.observe(pin, connector: request.binding.id, store: request.store)
            try await request.check()
            try pin.withParent { _ in }
            return answer
        }
    }

    static func project(_ result: CJ, metric: ComponentCellMetric) throws -> CJ {
        guard let sheet = result["sheet"]?.stringValue, sheet.utf8.elementsEqual(metric.sheet.utf8),
              result["range"] == .string(metric.cell), let cells = result["cells"]?.arrayValue,
              cells.count == 1, let cell = cells.first, cell["address"] == .string(metric.cell),
              cell["type"] == .string("number") || cell["type"] == .string("money"),
              let status = cell["status"]?.stringValue, let value = cell["value"]?.stringValue,
              ["literal", "calculated", "pending"].contains(status),
              status == "pending" ? value.isEmpty : value.wholeMatch(of: /-?[0-9]{1,29}(?:\.[0-9]{1,28})?/) != nil
        else { throw ComponentAdapterError.invalid }
        let fields: [String:CJ] = ["value":.string(value), "status":.string(status)]
        return .object(["result":.object(fields), "value":.string(value), "status":.string(status)])
    }
}
