import AidesCore
import CryptoKit
import Foundation
import Vapor

extension ServerState {
    func readingLocator(task: UUID) -> UUID? {
        guard let request = context.requests[task], request.taskID == task,
              request.selection?.analysisConnector != nil, let attempt = request.attemptID,
              let stamp = request.basis?.displayWidgetStamp else { return nil }
        return try? OperationGateway.operationID(TaskBasis.fingerprint([
            "reading-widget-v1", task.uuidString, attempt.uuidString, stamp
        ]))
    }

    func readingAuthority(task: UUID, id: UUID, device: UUID) throws -> ChatReadingAuthority {
        guard ChatProjection.available, ChatProjection.turnEnabled, readingLocator(task: task) == id,
              let request = context.requests[task],
              let run = runs.first(where: { $0.id == task && $0.status == .completed }),
              let chat = app.chats.first(where: { $0.id == run.chatID }),
              let message = chat.messages.first(where: { $0.id == task && $0.role == .assistant }),
              message.presentation?.blocks.contains(.componentChat(id)) == true else {
            throw ComponentAdapterError.denied
        }
        _ = try Policy().page(device, in: self)
        try run.checkAuthority(request)
        let grant = try selectedAnalysisWidget(request)
        let widget = try ChatReadingWidget(grant.page, binding: grant.binding, in: self)
        return ChatReadingAuthority(id: id, device: device, request: request, binding: grant.binding,
                                    widget: widget, created: message.createdAt)
    }
}

/// One authenticated read. No request, script result or record is retained
/// in the reply, trace, approval ledger, general card store or model input.
struct ChatReadingAuthority: Sendable {
    let id: UUID
    let device: UUID
    let request: ContextRequest
    let binding: ComponentBinding
    let widget: ChatReadingWidget
    let created: Date
    private static let key = SymmetricKey(size: .bits256)

    func read(service: AidesService, state: ServerState, delivery: ComponentDelivery) async throws -> CJ {
        let page = widget.page
        let registry = ComponentRegistry(workspace: service.host.directory)
        guard let package = state.installed?[binding.component],
              let entry = package.manifest.widgets?.first(where: { $0.id == page.entry }),
              let connector = package.manifest.connectors?.first(where: { $0.id == binding.entry }),
              let settings = state.components.settings[binding.id] else { throw ComponentAdapterError.denied }
        for path in ["component.json", entry.entry, connector.entry] {
            _ = try ComponentRead.entry(package, path: path, registry: registry)
        }
        let operation = try widget.operation.field("id")
        let call = UUID()
        var payload: [String:CJ] = [
            "action": .string("invoke"), "requestID": .id(call), "readOnly": .bool(true),
            "area": .id(binding.area), "binding": .id(page.id), "version": .int(page.version),
            "workspaceID": .id(request.scope.workspaceID), "hostCapabilities": HostCapability.advertisement,
            "operation": .string(operation), "source": .string(try widget.source.field("id")), "input": .object([:])
        ]
        payload["presentationVersion"] = widget.definition["presentationVersion"]
        payload["project"] = request.scope.projectID.map(CJ.id)
        payload["timeZone"] = request.componentTimeZone.map(CJ.string)
        payload["locale"] = request.componentLocale.map(CJ.string)
        // Bind the original page, epoch and settings before the first await.
        // A rebind must not dispatch the GET against a replacement account.
        let invocation = ComponentInvocation(device: device, source: .page(page), binding: binding,
            payload: .object(payload), settings: settings, id: call, store: service.store,
            gateway: OperationGateway(registry: registry), host: service.host, areaEpoch: state.componentEpoch(binding),
            delivery: delivery)
        let result = try await invocation.dispatch()
        guard result["status"] == .string("ok"), let data = result["data"] else { throw ComponentAdapterError.denied }
        return data
    }

    private func target(in state: ServerState, package: InstalledComponent) -> (UUID?, String?) {
        guard let entry = widget.definition["target"]?.stringValue, let basis = request.basis else { return (nil, nil) }
        let matches = (state.bindings ?? []).filter { page in
            page.kind == .view && page.entry == entry && page.area == binding.area &&
            page.component == binding.component && page.generation != nil &&
            (page.projects.isEmpty || page.projects.contains(where: { $0 == request.scope.projectID })) &&
            basis.allows(page, package: package) && (try? state.activeBinding(page.id)) != nil &&
            (try? state.pageConnector(page).id) == binding.id
        }
        guard matches.count == 1, let view = matches.first,
              let page = package.definition(view), let sources = page["dataSources"]?.arrayValue,
              sources.count == 1, let source = sources.first,
              let name = source["operation"]?.stringValue,
              let read = package.definition(binding)?["operations"]?.list.first(where: { $0["id"] == .string(name) }),
              OperationEligibility.permits(read, "view"),
              read["execution"]?["reads"] == widget.operation["execution"]?["reads"],
              (try? ServiceDisplayUse(read, binding: binding, input: .object([:]), in: state)) != nil
        else { return (nil, nil) }
        let row = read["output"]?["properties"]?["items"]?["items"]?["properties"]
        guard source["input"]?["stage"] == .string("$state.stage"),
              source["input"]?["page"] == .string("$state.page"),
              read["input"]?["properties"]?["stage"]?["enum"]?.strings.contains("reading") == true,
              row?["id"]?["type"] == .string("string"), row?["version"]?["type"] == .string("integer")
        else { return (view.id, nil) }
        return (view.id, name)
    }

    /// Reconcile every displayed field, not a title alone, against the
    /// original slot and its field ceiling. Two matches disable navigation.
    private func record(_ item: CJ, in state: ServerState) throws -> ChatCardRecord.Row? {
        let denied = ComponentAdapterError.denied
        guard let fields = item.objectValue, Set(fields.keys) == Set(ChatReadingWidget.fields),
              let progress = item["progress"]?.intValue, (1...99).contains(progress) else { throw denied }
        let access = try state.storageAccess(binding, execution: widget.list)
        let canLink = access.projection?.isSuperset(of: ["id", "version"]) != false
        let requested = ChatReadingWidget.fields + (canLink ? ["id", "version"] : [])
        let result = try access.dataset.query(widget.list, input: .object([
            "revision": .int(access.dataset.revision), "filter": item, "limit": .int(2),
            "fields": .array(requested.map(CJ.string))
        ]), projection: access.projection)
        guard let row = result["items"]?.list.first, fields.allSatisfy({ row[$0.key] == $0.value }) else { throw denied }
        guard canLink, result["total"] == .int(1) else { return nil }
        return ChatCardRecord.Row(row)
    }

    func project(_ result: CJ, in state: ServerState) throws -> ChatReadingResult {
        let denied = ComponentAdapterError.denied
        guard widget.display.validResult(result, in: state),
              let package = state.installed?[binding.component], let installation = package.installation,
              let definitions = package.definitions, let output = widget.operation["output"],
              let items = result["items"]?.arrayValue, items.count <= 3 else { throw denied }
        let operation = try widget.operation.field("id")
        let fields = ChatReadingWidget.fields.map { "items." + $0 }
        let value = try ChatCardProjection(result, fields: fields, schema: output)
        guard !value.partial, value.rows.count == items.count,
              value.rows.allSatisfy({ $0.count == fields.count }) else { throw denied }
        let (target, focus) = self.target(in: state, package: package)
        var records = [ChatCardRecord.Row?]()
        var pins = [String?]()
        for (index, item) in items.enumerated() {
            let row = try record(item, in: state)
            guard let row, let focus, let target else { records.append(nil); pins.append(nil); continue }
            // Ephemeral and specific to this viewer, turn, row and destination.
            // An index alone cannot silently jump if the script reorders rows.
            let parts = [id.uuidString, device.uuidString, target.uuidString, focus, String(index), row.id, String(row.version)]
            let data = try AppJSON.encoder().encode(parts)
            let pin = HMAC<SHA256>.authenticationCode(for: data, using: Self.key)
            records.append(row)
            pins.append(Data(pin).base64EncodedString())
        }
        let labels = ServerState.chatLabels(widget.definition, definitions: definitions, operation: operation,
                                            fields: fields, output: output)
        var expiry = widget.display.grant.expiresAt
        for page in [widget.page.id, target].compactMap({ $0 }) {
            if let time = state.components.settings[page]?["expires"]?.intValue {
                expiry = min(expiry, Date(timeIntervalSince1970: Double(time)))
            }
        }
        guard expiry > .now else { throw denied }
        let card = ComponentChatCard(id: id, task: request.taskID, installation: installation,
            binding: binding.id, page: target, component: package.manifest.name, operation: operation,
            source: package.manifest.name, layout: "list", fields: fields, rows: value.rows, partial: false,
            createdAt: created, expires: expiry, action: nil, reading: .init(labels: labels, operation: focus, pins: pins))
        let revision = try state.grantedDataset(binding, execution: widget.list).revision
        return ChatReadingResult(card: card, records: records, revision: revision)
    }
}

struct ChatReadingResult: Sendable {
    let card: ComponentChatCard
    let records: [ChatCardRecord.Row?]
    let revision: Int

    func destination(_ index: Int) throws -> CJ {
        guard let view = card.page, records.indices.contains(index), let record = records[index],
              let pin = card.reading?.pins[index], let operation = card.reading?.operation else { throw Abort(.notFound) }
        return .object(["view": .id(view), "operation": .string(operation), "record": .string(record.id),
                        "recordVersion": .int(record.version), "readingPin": .string(pin), "readingRevision": .int(revision)])
    }
}

extension AidesService {
    private func liveReading(task: UUID, id: UUID, device: UUID, state: ServerState,
                             delivery: ComponentDelivery) async throws -> ChatReadingResult {
        do {
            let grant = try state.readingAuthority(task: task, id: id, device: device)
            let result = try await grant.read(service: self, state: state, delivery: delivery)
            let current = await store.snapshot()
            let checked = try current.readingAuthority(task: task, id: id, device: device)
            guard grant.widget.display.valid(in: current) else { throw ComponentAdapterError.denied }
            return try checked.project(result, in: current)
        } catch {
            throw Abort(.notFound, reason: "Component result unavailable.")
        }
    }

    func visibleChatCard(task: UUID, id: UUID, device: UUID,
                         delivery: ComponentDelivery = .init()) async throws -> ComponentChatCard {
        let state = await store.snapshot()
        guard state.readingLocator(task: task) == id else { return try state.chatCard(task: task, id: id, device: device) }
        return try await liveReading(task: task, id: id, device: device, state: state, delivery: delivery).card
    }

    func visibleChatCardDestination(task: UUID, id: UUID, device: UUID, index: Int,
                                    delivery: ComponentDelivery = .init()) async throws -> CJ {
        let state = await store.snapshot()
        guard state.readingLocator(task: task) == id else {
            return try state.chatCardDestination(task: task, id: id, device: device, index: index)
        }
        guard (0..<3).contains(index) else { throw Abort(.notFound) }
        return try await liveReading(task: task, id: id, device: device, state: state, delivery: delivery).destination(index)
    }
}
