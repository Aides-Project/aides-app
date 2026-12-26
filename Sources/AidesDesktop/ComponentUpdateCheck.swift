import AidesCore
import Foundation

/// A manual scan belongs to a particular paired session. Never retarget an
/// in-flight request or render its results for a different workspace.
struct ComponentUpdateHost: Equatable {
    let workspace: UUID?
    let device: UUID
    let address: String
    let reset: Int
    // A rollback or rebuilt sync log replaces the lease without changing any
    // of the identifiers above. Synthetic hosts have no connection lifecycle.
    let connection: Int

    init(workspace: UUID?, device: UUID, address: String, reset: Int, connection: Int = 0) {
        self.workspace = workspace
        self.device = device
        self.address = address
        self.reset = reset
        self.connection = connection
    }

    @MainActor static func current(_ workspace: Workspace) -> Self? {
        guard workspace.isConnected, workspace.connectionError == nil,
              !workspace.hasPendingTransition, let device = workspace.deviceID else { return nil }
        return Self(workspace: workspace.currentWorkspaceID, device: device,
                    address: workspace.address, reset: workspace.workspaceResetRevision,
                    connection: workspace.connectionRevision)
    }
}

enum ComponentUpdateResult: Equatable {
    case idle, checking, disconnected, changed, unsupported, failed
    case checked([ComponentJSON])

    @MainActor static func fresh(_ host: ComponentUpdateHost, client: ComponentClient) async -> Self {
        guard let id = host.workspace else { return .unsupported }
        do {
            // Older hosts ignore fresh and omit manual installations. Do not
            // mistake an empty list of their cached notices for a full check.
            guard try await client.request("revision").flag("backgroundUpdates") else { return .unsupported }
            let reply = try await client.request("updates", ["workspaceID": .string(id.uuidString), "fresh": .bool(true)])
            guard reply.flag("backgroundUpdates"), UUID(uuidString: reply.text("workspaceID")) == id,
                  let rows = reply["updates"]?.arrayValue,
                  rows.allSatisfy({ !$0.text("installation").isEmpty }),
                  Set(rows.map { $0.text("installation") }).count == rows.count else { return .failed }
            return .checked(rows)
        } catch { return .failed }
    }

    // A full check may combine today's background results with a previous
    // manual check. Never display a newer timestamp than the oldest row.
    static func checkedAt(_ rows: [ComponentJSON]) -> Date? {
        let dates = rows.compactMap { try? Date($0.text("checkedAt"), strategy: .iso8601) }
        return dates.count == rows.count ? dates.min() : nil
    }

    @MainActor static func cached(_ client: ComponentClient, includeManual: Bool = false) async throws -> [ComponentJSON] {
        guard let catalog = client.catalog, catalog.flag("backgroundUpdates"),
              let workspace = catalog["workspaceID"]?.stringValue,
              client.installations.contains(where: { $0.isOfficial && (includeManual || $0.componentUpdatePolicy != "manual") })
        else { return [] }
        let reply = try await client.request("updates", ["workspaceID": .string(workspace), "cachedOnly": .bool(true)])
        guard reply.text("workspaceID") == workspace, reply["revision"]?.intValue == client.revision else {
            await client.refresh(force: true)
            return []
        }
        guard let rows = reply["updates"]?.arrayValue,
              rows.allSatisfy({ !$0.text("installation").isEmpty }),
              Set(rows.map { $0.text("installation") }).count == rows.count else { throw ServerError.invalidResponse }
        return rows
    }
}

extension ComponentJSON {
    var componentUpdatePolicy: String { self["updatePolicy"]?.stringValue ?? "auto" }

    var componentUpdatePolicyDescription: String {
        switch componentUpdatePolicy {
        case "auto": L10n.text("Compatible updates install in the background. Changes to permissions or behavior require review.")
        case "notify": L10n.text("Check in the background and show available updates here. You choose when to install.")
        default: L10n.text("Check only when you select Check for Updates… or review this component.")
        }
    }

    var updateDescription: String {
        let label: String
        switch text("status") {
        case "current": label = L10n.text("Up to date")
        case "available": label = L10n.text("Update available")
        case "installed": label = L10n.text("Updated automatically")
        case "review": label = L10n.text("Review required before updating")
        case "incompatible": label = L10n.text("Update the App Server before installing this version.")
        case "withdrawn": label = L10n.text("No longer listed. Your existing data is unchanged.")
        case "blocked": label = L10n.text("Update blocked. Check the component source and release integrity.")
        default: label = L10n.text("Could not check for updates.")
        }
        return text("version").isEmpty ? label : label + " · " + text("version")
    }

    var updateNeedsAttention: Bool {
        !["current", "available", "installed"].contains(text("status"))
    }
}
