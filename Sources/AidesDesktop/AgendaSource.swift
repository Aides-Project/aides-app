import AidesCore
import Foundation

/// A native, read-only composition. No combined binding or component receives
/// another component page's data. The destination is the original bound View.
struct AgendaSource: Identifiable, Equatable {
    enum Provider: String {
        case calendar, applecalendar, googlecalendar, outlookcalendar
        case tasks, googletasks, mstodo

        var isTask: Bool { [.tasks, .googletasks, .mstodo].contains(self) }
        var operation: String {
            switch self {
            case .calendar, .applecalendar, .tasks: "list"
            case .googlecalendar, .outlookcalendar: "events"
            case .googletasks, .mstodo: "tasks"
            }
        }
        var service: String? {
            switch self {
            case .googlecalendar: "Google Calendar"
            case .outlookcalendar: "Outlook Calendar"
            case .googletasks: "Google Tasks"
            case .mstodo: "Microsoft To Do"
            default: nil
            }
        }

        func accepts(_ operation: ComponentJSON) -> Bool {
            guard operation.fieldID == self.operation, operation.strings("availability").contains("view"),
                  operation.strings("effects").contains("read"),
                  Set(operation.strings("effects")).isSubset(of: ["read","outbound"]),
                  let execution = operation["execution"] else { return false }
            if self == .calendar || self == .tasks {
                return execution.text("adapter") == "storage" && execution.text("action") == "list"
                    && execution.text("slot") == rawValue
                    && execution.text("collection") == (isTask ? "tasks" : "events")
            }
            let apple = self == .applecalendar
            return execution.text("adapter") == "host" && execution["version"]?.intValue == 1
                && execution.text("action") == "read" && execution.text("capability") == (apple ? "apple" : "service")
                && execution["profile"]?.fieldID == (apple ? "apple.calendar" : rawValue)
        }
    }

    let epoch: UUID
    let binding: ComponentJSON
    let connector: ComponentJSON
    let provider: Provider
    let readable: Bool
    let label: String
    var id: String { binding.fieldID }
    var resource: String { connector.strings("resources").first ?? "" }

    /// Display labels can be translated while a sheet is open. Match a read
    /// against the whole grant, including both versions, never just the page ID.
    struct Access: Equatable {
        let epoch: UUID
        let binding, connector: ComponentJSON
        let provider: Provider
        let readable: Bool
    }

    var access: Access {
        Access(epoch: epoch, binding: binding, connector: connector, provider: provider, readable: readable)
    }

    @MainActor
    static func candidates(_ client: ComponentClient, from selected: ComponentJSON) -> [Self] {
        guard client.project == nil, client.chatProject == nil, client.areaEnabled,
              let item = client.members.first(where: { $0.fieldID == selected.text("installation") }),
              item.canJoinArea, let manifest = item["manifest"], ["calendar","tasks"].contains(manifest.fieldID)
        else { return [] }
        let views = client.pages("view").filter { $0["installation"] == selected["installation"] }
        guard views.contains(selected) else { return [] }
        var seen = Set<String>()
        let sources = ([selected] + views.filter { $0 != selected }).compactMap { page -> Self? in
            guard let connector = client.bindings.first(where: { $0.fieldID == page.text("connector") }),
                  connector.items("projects").isEmpty, let provider = Provider(rawValue: connector.text("entry")),
                  manifest.fieldID == (provider.isTask ? "tasks" : "calendar"),
                  page.text("entry") == (provider == .applecalendar ? "systemcalendar" : provider.rawValue),
                  let definition = item["connectors"]?[provider.rawValue],
                  let op = definition.items("operations").first(where: provider.accepts),
                  seen.insert(connector.fieldID).inserted else { return nil }
            var readable = connector.strings("operations").contains(op.fieldID)
            if provider.service != nil {
                let resources = connector.strings("resources")
                let policy = ComponentDataPurposeSelection(connector: definition, draft: connector)
                let configured = page["configuration"]?["resource"]?.stringValue
                readable = readable && !connector.text("connection").isEmpty && resources.count == 1
                    && configured.map { $0.utf8.elementsEqual(resources[0].utf8) } != false
                    && policy?.limit(for: op).contains(.display) == true
                    && policy?.choices(for: resources[0]).contains(.display) == true
            }
            let summary = client.pagePresentation(page).sourceSummary
            let apple = connector["apple"]?["label"]?.stringValue
            let name = provider.service ?? client.entryTitle(page)
            return Self(epoch: client.epoch, binding: page, connector: connector, provider: provider,
                        readable: readable, label: [name, apple, summary].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"))
        }
        return sources.first?.binding == selected ? sources : []
    }

    @MainActor
    func current(in client: ComponentClient) -> Bool {
        epoch == client.epoch && Self.candidates(client, from: binding).first?.access == access
    }

    struct Result {
        let items: [ComponentJSON]
        let partial: Bool
    }

    /// Every page, including continuations, uses the host's normal page gate.
    /// Never retry as an action, use an Agent profile or promote a pending read.
    @MainActor
    func load(_ client: ComponentClient, start day: Date, filter: String = "all") async throws -> Result {
        guard readable, current(in: client),
              let item = client.installations.first(where: { $0.fieldID == binding.text("installation") })
        else { throw ExternalServiceState.insufficientPermissions }
        let response = try await client.pageRequest("page", binding: binding)
        let page = try ComponentPage(response["page"] ?? .null, tables: item["locales"]?.objectValue ?? [:],
                                     preferences: client.componentPreferences)
        guard let source = page.sources.first(where: { $0.text("operation") == provider.operation }) else {
            throw ComponentPage.Invalid.unsupported
        }
        var offset = 0
        var revision: ComponentJSON?
        var rows = [ComponentJSON]()
        var ids = Set<Data>()
        var incomplete = false
        for _ in 0..<20 {
            try Task.checkCancellation()
            guard current(in: client) else { throw CancellationError() }
            let input = try parameters(day: day, filter: filter, offset: offset, revision: revision)
            let reply = try await client.pageRequest("invoke", binding: binding, fields: [
                "input": input, "requestID": .string(UUID().uuidString), "readOnly": .bool(true),
                "source": .string(source.fieldID), "operation": .string(provider.operation)
            ])
            try Task.checkCancellation()
            guard current(in: client) else { throw CancellationError() }
            if reply.text("status") == "waiting" { throw ExternalServiceState.intervention }
            if reply.text("status") == "denied" { throw ExternalServiceState.insufficientPermissions }
            guard ["ok","success","empty"].contains(reply.text("status")), let data = reply["data"] else {
                throw ServerError.invalidResponse
            }
            if !["","ok","partial","empty"].contains(data.text("status")) {
                throw ExternalServiceState.resolve(data.text("status")) ?? .unavailable
            }
            guard let items = data["items"]?.arrayValue, items.count <= 500,
                  data["resource"] == nil || data.text("resource").utf8.elementsEqual(resource.utf8)
            else { throw ServerError.invalidResponse }
            for row in items {
                guard !row.fieldID.isEmpty, row["title"]?.stringValue != nil else { throw ServerError.invalidResponse }
                if let service = provider.service {
                    guard row.text("source") == service, row.text("resource").utf8.elementsEqual(resource.utf8)
                    else { throw ServerError.invalidResponse }
                }
                guard ids.insert(Data(row.fieldID.utf8)).inserted else { incomplete = true; continue }
                if !row.flag("deleted") && !row.flag("cancelled") { rows.append(row) }
            }
            incomplete = incomplete || data.flag("partial") || data.text("status") == "partial"
            let next: Int?
            switch provider {
            case .tasks, .calendar:
                guard let total = data["total"]?.intValue, let stamp = data["revision"],
                      stamp.intValue != nil, revision == nil || revision == stamp else { throw ServerError.invalidResponse }
                revision = stamp
                next = offset + items.count < total ? offset + items.count : nil
            case .applecalendar:
                next = data["next"]?.intValue
            case .mstodo, .googletasks:
                guard let text = data["next"]?.stringValue, text.isEmpty || Int(text) != nil else {
                    throw ServerError.invalidResponse
                }
                next = Int(text)
            case .googlecalendar, .outlookcalendar:
                guard let value = data["next"]?.intValue else { throw ServerError.invalidResponse }
                next = value == -1 ? nil : value
            }
            guard let next else {
                return Result(items: rows, partial: incomplete)
            }
            guard next > offset, next <= 10_000, rows.count < 2_000 else { break }
            offset = next
        }
        return Result(items: rows, partial: true)
    }

    func parameters(day: Date, filter: String, offset: Int, revision: ComponentJSON?) throws -> ComponentJSON {
        let calendar = CivilDate.calendar
        let start = calendar.startOfDay(for: day)
        func shift(_ days: Int) throws -> Date {
            guard let date = calendar.date(byAdding: .day, value: days, to: start) else {
                throw ComponentPage.Invalid.missingValue
            }
            return date
        }
        let index = ComponentJSON.number(Double(offset))
        switch provider {
        case .tasks, .calendar:
            var fields: [String: ComponentJSON] = ["sort": .string(provider.isTask ? "due" : "date"),
                                                  "offset": index, "limit": .number(500)]
            fields["revision"] = revision
            if !provider.isTask {
                // Include adjacent civil dates before converting zoned events.
                fields["where"] = .array([
                    .object(["field": .string("date"), "op": .string("gte"), "value": .string(CivilDate.key(try shift(-2)))]),
                    .object(["field": .string("date"), "op": .string("lte"), "value": .string(CivilDate.key(try shift(8)))])
                ])
            }
            return .object(fields)
        case .googletasks, .mstodo:
            guard ["all","overdue","scheduled","undated"].contains(filter) else { throw ComponentPage.Invalid.unsupported }
            return .object(["resource": .string(resource), "filter": .string(filter), "offset": .string(String(offset))])
        case .applecalendar, .googlecalendar, .outlookcalendar:
            // Floating all-day events can start on another civil date in UTC.
            var input: [String: ComponentJSON] = ["start": .string(try shift(-2).formatted(.iso8601)),
                                                "end": .string(try shift(9).formatted(.iso8601)), "offset": index]
            if provider == .applecalendar { input["limit"] = .number(50) }
            else { input["resource"] = .string(resource) }
            return .object(input)
        }
    }
}
