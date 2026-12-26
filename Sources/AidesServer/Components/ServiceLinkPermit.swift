import AidesCore
import Foundation
import Vapor

/// Ephemeral even for public results. A service link is a native display
/// handoff. No destination, digest or reusable ticket enters the journal.
struct ServiceLinkPermit: Sendable {
    let display: ServiceDisplayUse
    let expires: Date
    let origin: UUID
    let approver: UUID
    var remaining: Set<String>
}

extension ServerState {
    /// Called after a successful local reply or a verified one-shot pickup.
    /// For paired reviews the decision by itself must not enable any links.
    mutating func offerServiceLinks(_ result: CJ, id: UUID, display: ServiceDisplayUse, until: Date) {
        guard let row = components.receipts[id], row["source"] == .string("view"),
              row["status"] == .string("ok"), row["serviceView"] == .bool(true),
              row["binding"] == .id(display.bindingID), row["operation"] == display.operation["id"],
              row["chatGesture"] == nil, row["pageGrant"] != nil, row["page"]?.uuid != nil,
              let origin = row["device"]?.uuid, let actor = row["approver"]?.uuid,
              let settings = components.settings[display.bindingID],
              let links = ServiceLinks(operation: display.operation, result: result,
                                       resources: AppleSourceGrant.ordinaryResources(settings)),
              links.matches(resource: display.resource),
              display.valid(in: self), until > .now,
              (try? requirePairedDevice(origin)) != nil, (try? requirePairedDevice(actor)) != nil
        else { return }
        if links.source == .outlookCalendar {
            guard let accountID = settings["connection"]?.uuid, let connection = components.connections[accountID],
                  let account = try? HostAccount.decode(connection), account.id == accountID,
                  account.entry == "outlookcalendar", links.matchesOutlook(subject: account.subject) else { return }
        }
        if let group = links.group {
            guard let binding = try? activeBinding(display.bindingID), binding.entry == group.profile,
                  group.resource != nil || settings["connection"] == nil else { return }
        }
        if let group = links.group, group.resource != nil {
            guard let accountID = settings["connection"]?.uuid, let connection = components.connections[accountID],
                  let account = try? HostAccount.decode(connection), account.id == accountID,
                  account.entry == group.profile, account.declaration == group.profile, !account.expired,
                  !account.privateNetwork, group.matches(subject: account.subject, endpoint: account.endpoint)
            else { return }
        }
        context.serviceLinks = context.serviceLinks.filter { $0.value.expires > .now }
        guard context.serviceLinks.count < 32, context.serviceLinks[id] == nil else { return }
        context.serviceLinks[id] = ServiceLinkPermit(display: display,
            expires: min(until, Date.now.addingTimeInterval(300), display.grant.expiresAt),
            origin: origin, approver: actor, remaining: Set(links.destinations.map(\.serviceLinkDigest)))
    }

    mutating func authorizeServiceLink(_ payload: CJ, device: UUID) throws -> CJ {
        guard let claim = payload["serviceLink"], claim.objectValue?.count == 2,
              let id = claim["approval"]?.uuid, let digest = claim["digest"]?.stringValue,
              var permit = context.serviceLinks[id], permit.origin == device,
              permit.remaining.remove(digest) != nil, permit.expires > .now,
              permit.display.valid(in: self) else { throw Abort(.forbidden) }
        let row = try pageReceipt(id, payload: payload, device: device)
        guard row["status"] == .string("ok"), row["source"] == .string("view"),
              row["device"] == .id(device), row["approver"] == .id(permit.approver),
              row["binding"] == .id(permit.display.bindingID), row["operation"] == permit.display.operation["id"],
              row["serviceView"] == .bool(true), row["pageGrant"] != nil, row["chatGesture"] == nil
        else { throw Abort(.forbidden) }
        try requirePairedDevice(permit.approver)
        // Measure the entire round trip against the remaining validity. The
        // initiating Mac and workspace need not agree on wall clock time.
        let milliseconds = Int(min(5, permit.expires.timeIntervalSinceNow) * 1000)
        guard milliseconds > 0 else { throw Abort(.forbidden) }
        context.serviceLinks[id] = permit.remaining.isEmpty ? nil : permit
        return .object(["serviceLink": claim, "milliseconds": .int(milliseconds)])
    }
}
