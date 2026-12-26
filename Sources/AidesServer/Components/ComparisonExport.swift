import AidesCore
import Foundation
import Vapor

/// A comparison action authorizes display only. A later, deliberate Save
/// gesture can request storage for that exact result on the originating Mac.
/// Retain only a bounded, volatile digest and the host's source pins.
struct ComparisonExport: Sendable {
    let display: ServiceDisplayUse
    let digest: String
    let expires: Date

    func valid(in state: ServerState, now: Date = .now) -> Bool {
        guard expires > now, display.valid(in: state),
              let binding = try? state.activeBinding(display.bindingID),
              let live = try? DataPurposePolicy.grant(for: display.operation, binding: binding,
                                                       state: state, resource: display.resource) else { return false }
        return live.permits(.storage, current: display.grant.sources, now: now)
    }
}

extension ServerState {
    mutating func offerComparisonExport(_ result: CJ, id: UUID, display: ServiceDisplayUse) {
        guard let source = ComparisonReport.Source(operation: display.operation),
              let row = components.receipts[id], row["status"] == .string("ok"),
              row["serviceView"] == .bool(true), row["source"] == .string("view"),
              row["binding"] == .id(display.bindingID), row["operation"] == .string("compare"),
              row["chatGesture"] == nil, row["pageGrant"] != nil,
              let binding = try? activeBinding(display.bindingID), display.valid(in: self),
              let live = try? DataPurposePolicy.grant(for: display.operation, binding: binding,
                                                       state: self, resource: display.resource),
              live.permits(.storage, current: display.grant.sources),
              let report = ComparisonReport(source: source, result: result,
                  resources: components.settings[display.bindingID]?["resources"]?.strings ?? []),
              let bytes = report.csv()
        else { return }
        context.comparisonExports = context.comparisonExports.filter { $0.value.expires > .now }
        guard context.comparisonExports.count < 32 else { return }
        context.comparisonExports[id] = ComparisonExport(display: display, digest: LocalImport.digest(bytes),
            expires: min(.now.addingTimeInterval(300), display.grant.expiresAt, live.expiresAt))
    }

    mutating func authorizeComparisonExport(_ payload: CJ, device: UUID) throws -> CJ {
        guard let request = payload["comparisonExport"], request.objectValue?.count == 2,
              let id = request["approval"]?.uuid, let permit = context.comparisonExports[id],
              request["digest"] == .string(permit.digest), permit.valid(in: self)
        else { throw Abort(.forbidden) }
        let row = try pageReceipt(id, payload: payload, device: device)
        guard row["device"] == .id(device), row["status"] == .string("ok"),
              row["serviceView"] == .bool(true), row["source"] == .string("view"),
              row["binding"] == .id(permit.display.bindingID), row["operation"] == .string("compare"),
              row["pageGrant"] != nil, let actor = row["approver"]?.uuid,
              actor == device || context.pageResults[id] == nil else { throw Abort(.forbidden) }
        try requirePairedDevice(actor)
        context.comparisonExports[id] = nil
        return .object(["approval": .id(id), "digest": .string(permit.digest)])
    }
}
