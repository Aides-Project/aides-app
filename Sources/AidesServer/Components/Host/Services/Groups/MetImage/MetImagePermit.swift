import AidesCore
import Foundation

/// An ephemeral continuation of a successfully delivered manual detail. It
/// authorizes no other client or item, and holds neither image data nor a URL.
struct MetImagePermit: Sendable {
    let display: ServiceDisplayUse
    let expires: Date
    let origin: UUID
    let approver: UUID
    let fetch: MetImageFetch
    var flight: UUID?

    func valid(_ key: UUID, in state: ServerState) -> Bool {
        guard expires > .now, display.valid(in: state),
              let receipt = state.components.receipts[key], receipt["status"] == .string("ok"),
              receipt["source"] == .string("view"), receipt["serviceView"] == .bool(true),
              receipt["chatGesture"] == nil, receipt["operation"] == .string("object"),
              receipt["device"] == .id(origin), receipt["approver"] == .id(approver),
              receipt["binding"] == .id(display.bindingID), let id = receipt["page"]?.uuid,
              let page = try? state.activeBinding(id), page.kind == .view, page.entry == "met",
              let binding = try? state.pageConnector(page), binding.id == display.bindingID,
              binding.entry == "met", let package = state.installed?[page.component],
              package.manifest.id == "art",
              package.definition(page)?["actions"]?.list.contains(where: {
                  $0["operation"] == .string("object")
              }) == true,
              let grant = try? state.pageGrant(page, binding), receipt["pageGrant"] == .string(grant),
              (try? state.requirePairedDevice(origin)) != nil, (try? state.requirePairedDevice(approver)) != nil
        else { return false }
        return true
    }
}

extension ServerState {
    mutating func offerMetImage(_ result: CJ, id: UUID, display: ServiceDisplayUse, until: Date) {
        let op = display.operation
        guard op["id"] == .string("object"), op["availability"]?.strings == ["view"],
              op["connection"] == nil, Set(op["effects"]?.strings ?? []) == ["read", "outbound"],
              let execution = op["execution"], execution["adapter"] == .string("host"),
              execution["capability"] == .string("service"), execution["action"] == .string("read"),
              execution["profile"]?["id"] == .string("met"),
              result["source"] == .string("met"), result["status"] == .string("ok"),
              let rows = result["items"]?.arrayValue, rows.count == 1,
              let item = rows.first, item["openImage"] == .bool(true),
              let object = item["objectID"]?.stringValue, object.wholeMatch(of: /[1-9][0-9]{0,9}/) != nil,
              let revision = MetRights.revision(item),
              let citation = item["citation"]?.stringValue, (1...2048).contains(citation.utf8.count),
              let row = components.receipts[id], let origin = row["device"]?.uuid,
              let actor = row["approver"]?.uuid, let page = row["page"]?.uuid
        else { return }
        var expiry = min(until, Date.now.addingTimeInterval(300), display.grant.expiresAt)
        for binding in [display.bindingID, page] {
            if let seconds = components.settings[binding]?["expires"]?.intValue {
                expiry = min(expiry, Date(timeIntervalSince1970: Double(seconds)))
            }
        }
        let fetch = MetImageFetch(objectID: object, revision: revision,
                                  citationDigest: ComponentAdapterHost.digest(Data(citation.utf8)))
        let permit = MetImagePermit(display: display, expires: expiry, origin: origin, approver: actor, fetch: fetch)
        pruneMetImages()
        guard context.metImages[id] == nil, permit.valid(id, in: self) else { return }
        if context.metImages.count >= 32 {
            guard let oldest = context.metImages.filter({ $0.value.flight == nil })
                .min(by: { $0.value.expires < $1.value.expires }) else { return }
            context.metImages[oldest.key] = nil
        }
        context.metImages[id] = permit
    }

    mutating func pruneMetImages() {
        for (key, permit) in context.metImages where !permit.valid(key, in: self) {
            context.metImages[key] = nil
        }
    }
}

extension OperationGateway {
    /// Check the live device, project and package independently of the client.
    /// No image passes through a component result, persisted journal or model.
    func metImage(_ p: CJ, device: UUID, service: AidesService,
                  transport: ServiceTransport = .init()) async throws -> CJ {
        let keys: Set<String> = ["action", "approval", "binding", "version", "workspaceID", "area", "project", "objectID"]
        guard p["action"] == .string("metImage"), let fields = p.objectValue, keys.isSuperset(of: fields.keys),
              let key = p["approval"]?.uuid, registry.workspace == service.host.directory
        else { throw ComponentAdapterError.invalid }
        let flight = UUID()
        @Sendable func authorize(_ state: ServerState, expected: UUID?) throws -> MetImagePermit {
            let scope = try policy.page(device, in: state)
            guard p["workspaceID"] == .id(scope.workspace), let permit = state.context.metImages[key],
                  permit.flight == expected, permit.origin == device, p["objectID"] == .string(permit.fetch.objectID),
                  permit.valid(key, in: state), state.context.pageResults[key] == nil
            else { throw ComponentAdapterError.denied }
            let receipt = try state.pageReceipt(key, payload: p, device: device)
            guard receipt["binding"] == .id(permit.display.bindingID) else { throw ComponentAdapterError.denied }
            return permit
        }
        let permit = try await service.store.update { state in
            let grant = try authorize(state, expected: nil)
            state.context.metImages[key]?.flight = flight
            return grant
        }
        do {
            let check: @Sendable () async throws -> Void = {
                let state = await service.store.snapshot()
                _ = try authorize(state, expected: flight)
                let binding = try state.activeBinding(permit.display.bindingID)
                guard let package = state.installed?[binding.component],
                      let connector = package.manifest.connectors?.first(where: { $0.id == "met" }),
                      let view = package.manifest.views?.first(where: { $0.id == "met" })
                else { throw ComponentAdapterError.denied }
                for path in ["component.json", connector.entry, view.entry] {
                    _ = try ComponentRead.entry(package, path: path, registry: registry)
                }
                _ = try authorize(await service.store.snapshot(), expected: flight)
            }
            let result = try await permit.fetch.load(using: transport, check: check)
            let png = result.png.base64EncodedString()
            let digest = ComponentAdapterHost.digest(result.png)
            let expiry = try await service.store.update { state in
                let live = try authorize(state, expected: flight)
                state.context.metImages[key] = nil
                return live.expires
            }
            try Task.checkCancellation()
            guard permit.valid(key, in: await service.store.snapshot()) else { throw ComponentAdapterError.denied }
            let remaining = Int(min(60, expiry.timeIntervalSinceNow) * 1000)
            guard remaining > 0 else { throw ComponentAdapterError.denied }
            return .object(["status": .string("ok"), "objectID": .string(permit.fetch.objectID),
                            "revision": .string(permit.fetch.revision), "citation": .string(result.citation),
                            "milliseconds": .int(remaining), "mediaType": .string("image/png"),
                            "width": .int(result.width), "height": .int(result.height),
                            "digest": .string(digest), "png": .string(png)])
        } catch {
            // A failed rights check, interrupted read or uncertain delivery
            // cannot be replayed by restoring an earlier detail.
            try? await service.store.update { state in
                if state.context.metImages[key]?.flight == flight { state.context.metImages[key] = nil }
            }
            if error is CancellationError { throw CancellationError() }
            throw ComponentAdapterError.unavailable
        }
    }
}
