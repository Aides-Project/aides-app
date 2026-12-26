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
        guard result.records.indices.contains(index), let link = chatCardViewLink(result) else {
            throw Abort(.notFound)
        }
        var response: [String:CJ] = ["view":.id(link.view)]
        if link.rows.contains(index), let record = result.records[index] {
            response["record"] = .string(record.id)
            response["recordVersion"] = .int(record.version)
            response["operation"] = .string(card.operation)
        }
        return .object(response)
    }

    // The summary only receives the indices that can select a record. Resolve
    // the ID and version separately after a gesture and a fresh grant check.
    private func chatCardViewLink(_ result: ChatCardRecord) -> (view:UUID, rows:[Int])? {
        let card = result.card
        guard let view = card.page, let page = try? activeBinding(view), page.kind == .view,
              page.component == card.installation.uuidString,
              let connector = try? pageConnector(page), connector.id == card.binding,
              let body = installed?[page.component]?.definition(page) else { return nil }
        guard result.expires == nil, result.revision != nil,
              body["dataSources"]?.list.filter({ $0["operation"] == .string(card.operation) }).count == 1
        else { return (view,[]) }
        return (view,result.records.indices.filter { result.records[$0] != nil })
    }

    func chatCardLabels(task: UUID, id: UUID, device: UUID) throws -> CJ {
        let result = try checkedChatCard(task: task, id: id, device: device)
        let card = result.card
        let binding = try activeBinding(card.binding)
        guard let package = installed?[card.installation.uuidString], binding.component == package.storageKey,
              let definitions = package.definitions, let page = definitions[result.declaration],
              let entry = package.manifest.entries.first(where: { $0.1.entry == result.declaration })?.1,
              let source = package.manifest.connectors?.first(where: { $0.id == binding.entry }),
              let operation = package.definition(binding)?["operations"]?.list.first(where: { $0["id"] == .string(card.operation) }),
              let output = operation["output"] else { throw Abort(.notFound) }
        // An Agent-only declaration can live on an unrelated manual page.
        // That page's empty state, labels and actions belong to another grant.
        let linked = (entry.requires ?? []).filter { $0.hasPrefix("connector:") } == ["connector:" + binding.entry]
        let metadata = Self.chatLabels(linked ? page : .null, definitions:definitions, operation:card.operation,
                                       fields:card.fields, connector:source.id, name:source.name, output:output,
                                       manifest:package.manifest)
        guard let link = chatCardViewLink(result), !link.rows.isEmpty,
              var labels = metadata.objectValue else { return metadata }
        labels["recordLinks"] = .array(link.rows.map(CJ.int))
        return .object(labels)
    }

    /// Send only the relevant static labels and formatting. Page state, input
    /// templates, actions and other operations' labels never join a card.
    static func chatLabels(_ page: CJ, definitions: [String:CJ], operation: String, fields: [String],
                           connector: String? = nil, name: String? = nil, output: CJ = .null,
                           manifest: ComponentManifest? = nil) -> CJ {
        let english = definitions["locales/en.json"]
        func fixed(_ key: String) -> CJ? {
            guard let text = english?[key]?.stringValue, !text.isEmpty, !text.contains("{") else { return nil }
            return .string(ComponentMessages.marker + key)
        }
        func matchingNodes(in definition: CJ) -> [CJ] {
            func matchingIDs(_ key: String) -> Set<String> {
                Set((definition[key]?.list ?? []).filter { $0["operation"] == .string(operation) }
                    .compactMap { $0["id"]?.stringValue })
            }
            let sources = matchingIDs("dataSources"), actions = matchingIDs("actions")
            guard !sources.isEmpty || !actions.isEmpty else { return [] }
            var nodes = [CJ]()
            func visit(_ node: CJ) {
                if node["type"] == .string("result") {
                    if let id = node["action"]?.stringValue, actions.contains(id) { nodes.append(node) }
                } else if let id = node["source"]?.stringValue, sources.contains(id) { nodes.append(node) }
                for child in node["children"]?.list ?? [] { visit(child) }
            }
            for node in definition["layout"]?.list ?? [] { visit(node) }
            return nodes
        }
        let nodes = matchingNodes(in:page)
        // Chat summaries need not be configured for automatic reads in their
        // declaring view. A sibling widget may already describe the same output.
        // Reuse only a unanimous date format, never its labels, state or input.
        let peers = (manifest?.entries ?? []).flatMap { kind, entry -> [CJ] in
            guard kind == .view || kind == .widget, let connector,
                  (entry.requires ?? []).filter({ $0.hasPrefix("connector:") }) == ["connector:" + connector],
                  let definition = definitions[entry.entry] else { return [] }
            return matchingNodes(in:definition)
        }

        var columns = [String:CJ](), choices = [String:CJ](), arrays = [String:CJ]()
        for path in fields {
            let parts = path.split(separator: ".").map(String.init)
            guard let leaf = parts.last else { continue }
            var shape = output
            for (offset, key) in parts.enumerated() {
                if shape["type"] == .string("array") {
                    arrays[path] = .string(parts.prefix(offset).joined(separator: "."))
                    shape = shape["items"] ?? .null
                }
                shape = shape["properties"]?[key] ?? .null
            }
            let parent = parts.dropLast().joined(separator: ".")
            let candidates = nodes.filter { $0["columns"]?[leaf] != nil }
            func matchesPath(_ node: CJ) -> Bool {
                if let key = node["itemsKey"]?.stringValue { return key == parent }
                let collection = ["list","table","calendar","chart"].contains(node["type"]?.stringValue ?? "")
                return parent == (collection ? "items" : "")
            }
            let exact = candidates.first(where: matchesPath)
            // A date or amount can be reused in a repeated series. Never
            // borrow from a different named collection with the same leaf.
            let shared = candidates.filter { node in
                node["itemsKey"] == nil && !["list","table","calendar","chart"].contains(node["type"]?.stringValue ?? "")
            }
            let node = exact ?? (shared.count == 1 ? shared.first : nil)
            if let column = node?["columns"]?[leaf] { columns[path] = column }
            else {
                var spec = [String:CJ]()
                spec["label"] = fixed("field." + leaf)
                if shape["type"] == .string("string") {
                    let formats = peers.filter(matchesPath).compactMap { $0["columns"]?[leaf] }
                    if let first = formats.first, formats.allSatisfy({
                        $0["format"] == first["format"] && $0["timeZone"] == first["timeZone"]
                    }) {
                        if first["format"] == .string("date") {
                            spec["format"] = .string("date")
                        } else if first["format"] == .string("dateTime"),
                                  let zone = first["timeZone"]?.stringValue, ["local","UTC"].contains(zone) {
                            spec["format"] = .string("dateTime")
                            spec["timeZone"] = .string(zone)
                        }
                    }
                }
                if !spec.isEmpty { columns[path] = .object(spec) }
            }

            var options = [String:CJ]()
            // Only literal schema enums (never service text) may select a
            // localized value. An explicit editor label takes precedence.
            for value in shape["enum"]?.strings ?? [] where value.wholeMatch(of: /[A-Za-z0-9_-]+/) != nil {
                options[value] = fixed("ui." + leaf + "." + value)
            }
            for child in node?["children"]?.list ?? [] where child["initialField"] == .string(leaf) {
                for (value, label) in zip(child["options"]?.strings ?? [], child["optionLabels"]?.list ?? []) {
                    options[value] = label
                }
            }
            if !options.isEmpty { choices[path] = .object(options) }
        }
        var metadata: [String:CJ] = ["columns":.object(columns), "choices":.object(choices), "arrays":.object(arrays)]
        metadata["title"] = connector.flatMap { fixed("connector." + $0 + ".name") } ?? name.map(CJ.string) ?? page["title"]
        metadata["component"] = fixed("component.name")
        metadata["operation"] = fixed("op." + operation)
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
