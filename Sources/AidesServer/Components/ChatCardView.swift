import AidesCore
import Foundation
import Vapor

func registerChatCardViewRoutes(_ api: RoutesBuilder, service: AidesService) {
    let cards = api.grouped("chat", ":task", "cards", ":id")
    cards.get("view", ":index") { request in
        let device = try await service.authenticatedDevice(request)
        guard ChatProjection.enabled, let task = request.parameters.get("task", as: UUID.self),
              let index = request.parameters.get("index", as: Int.self) else { throw Abort(.badRequest) }
        let result = try await service.store.snapshot().chatCardDestination(
            task: task, id: id(request), device: device, index: index)
        _ = try await service.authenticatedDevice(request)
        return try json(result)
    }
    cards.get("labels") { request in
        let device = try await service.authenticatedDevice(request)
        guard ChatProjection.enabled, let task = request.parameters.get("task", as: UUID.self) else {
            throw Abort(.badRequest)
        }
        let result = try await service.store.snapshot().chatCardLabels(task: task, id: id(request), device: device)
        _ = try await service.authenticatedDevice(request)
        return try json(result)
    }
}

extension ServerState {
    /// Resolve the original host-side index only after an explicit open gesture.
    /// The returned selection is for the existing View reader, never an Agent reference.
    func chatCardDestination(task: UUID, id: UUID, device: UUID, index: Int) throws -> CJ {
        let result = try checkedChatCard(task: task, id: id, device: device)
        let card = result.card
        guard let view = card.page, result.records.indices.contains(index),
              let page = try? activeBinding(view), page.kind == .view,
              page.component == card.installation.uuidString,
              let connector = try? pageConnector(page), connector.id == card.binding,
              let body = installed?[page.component]?.definition(page) else { throw Abort(.notFound) }
        var response: [String:CJ] = ["view":.id(view)]
        if let record = result.records[index], result.expires == nil, result.revision != nil,
           body["dataSources"]?.list.filter({ $0["operation"] == .string(card.operation) }).count == 1 {
            response["record"] = .string(record.id)
            response["recordVersion"] = .int(record.version)
            response["operation"] = .string(card.operation)
        }
        return .object(response)
    }

    func chatCardLabels(task: UUID, id: UUID, device: UUID) throws -> CJ {
        let result = try checkedChatCard(task: task, id: id, device: device)
        guard let definitions = installed?[result.card.installation.uuidString]?.definitions,
              let page = definitions[result.declaration] else { throw Abort(.notFound) }
        return Self.chatLabels(page, definitions: definitions, operation: result.card.operation, fields: result.card.fields)
    }

    /// Send only the relevant static labels and formatting. Page state, input
    /// templates, actions and other operations' labels never join a card.
    static func chatLabels(_ page: CJ, definitions: [String:CJ], operation: String, fields: [String]) -> CJ {
        let sources = Set((page["dataSources"]?.list ?? []).filter { $0["operation"] == .string(operation) }
            .compactMap { $0["id"]?.stringValue })
        var columns = [String:CJ](), choices = [String:CJ]()
        func visit(_ node: CJ) {
            if let source = node["source"]?.stringValue, sources.contains(source) {
                for path in fields {
                    guard let leaf = path.split(separator: ".").last.map(String.init),
                          let column = node["columns"]?[leaf], columns[path] == nil else { continue }
                    columns[path] = column
                    for child in node["children"]?.list ?? [] where child["initialField"] == .string(leaf) {
                        let options = child["options"]?.strings ?? []
                        let labels = child["optionLabels"]?.list ?? []
                        choices[path] = .object(Dictionary(zip(options, labels), uniquingKeysWith: { a,_ in a }))
                    }
                }
            }
            for child in node["children"]?.list ?? [] { visit(child) }
        }
        for node in page["layout"]?.list ?? [] { visit(node) }
        var metadata: [String:CJ] = ["columns":.object(columns), "choices":.object(choices)]
        metadata["title"] = page["title"]
        metadata["empty"] = page["emptyState"]
        // Credit is static page copy, not a URL to fetch. Do not expose
        // arbitrary instructions or conditional/hidden content in a reply.
        let credits = (page["layout"]?.list ?? []).compactMap { node -> CJ? in
            guard node["type"] == .string("text"), node["visibleWhen"] == nil, node["source"] == nil,
                  let key = node["text"]?.stringValue, key.hasPrefix(ComponentMessages.marker),
                  key.hasSuffix(".credit") || key.hasSuffix(".attribution") else { return nil }
            return .string(key)
        }
        if !credits.isEmpty { metadata["credits"] = .array(credits) }
        var keys = Set<String>()
        func collect(_ item: CJ) {
            if let text = item.stringValue, text.hasPrefix(ComponentMessages.marker) {
                keys.insert(String(text.dropFirst(ComponentMessages.marker.count)))
            }
            if let values = item.objectValue?.values { for value in values { collect(value) } }
            if let values = item.arrayValue { for value in values { collect(value) } }
        }
        collect(.object(metadata))
        var tables = [String:CJ]()
        for (path, table) in definitions where path.hasPrefix("locales/") && path.hasSuffix(".json") {
            let copy = (table.objectValue ?? [:]).filter { keys.contains($0.key) }
            if !copy.isEmpty { tables[String(path.dropFirst(8).dropLast(5))] = .object(copy) }
        }
        metadata["locales"] = .object(tables)
        return .object(metadata)
    }
}
