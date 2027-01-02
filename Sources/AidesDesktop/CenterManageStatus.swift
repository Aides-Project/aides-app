import AidesCore
import Foundation

/// Only the Area projection knows effective grants. Neither a dataset owner nor
/// an online catalog entry establishes access to an installation.
@MainActor
enum CenterAreaStatus: Equatable {
    case unknown, notAdded, legacyRestriction, unconfigured, retired, account, resource, missingStorage, pending, review, available, partial, unavailable, disabled

    var label: String {
        switch self {
        case .unknown: L10n.text("Unknown")
        case .notAdded: L10n.text("Not added")
        case .legacyRestriction: ComponentClient.hostUpdateHint
        case .unconfigured: L10n.text("Added. Continue setup.")
        case .retired: L10n.text("New permissions unavailable")
        case .account: L10n.text("Check account access")
        case .resource: L10n.text("Check resource access")
        case .missingStorage: L10n.text("Workspace data not linked. Repair setup.")
        case .pending: L10n.text("Awaiting approval", id: "centerManageStatus.awaitingApproval")
        case .review: L10n.text("Review required")
        case .partial: L10n.text("Some features enabled")
        case .available: L10n.text("Enabled")
        case .unavailable: L10n.text("Unavailable")
        case .disabled: L10n.text("Disabled", id: "centerManageStatus.disabled")
        }
    }

    static func pending(_ client: ComponentClient) async throws -> [ComponentJSON] {
        guard let area = client.area, let workspace = client.catalog?["workspaceID"],
              UUID(uuidString: workspace.stringValue ?? "") != nil else {
            throw ServerError.invalidResponse
        }
        let stamp = client.reviewStamp
        var fields: ComponentClient.Payload = ["workspaceID": workspace, "area": .string(area.uuidString)]
        if let project = client.project { fields["project"] = .string(project.uuidString) }
        let response = try await client.request("componentPending", fields)
        guard stamp == client.reviewStamp, client.catalog?["workspaceID"] == workspace,
              let items = response["items"]?.arrayValue else {
            throw ServerError.invalidResponse
        }
        // The settings projection describes risk per binding. It contains
        // no approval identifiers, operation arguments or results.
        return try items.map { row in
            guard row.text("area") == area.uuidString, row["project"] == fields["project"],
                  UUID(uuidString: row.text("binding")) != nil, row["version"]?.intValue != nil,
                  (row.text("status") == "waiting" && row["expires"]?.intValue != nil) ||
                  (row.text("status") == "unknown" && row["modelRunning"]?.boolValue != nil)
            else { throw ServerError.invalidResponse }
            let keys: Set<String> = ["area", "project", "binding", "version", "status", "expires", "modelRunning"]
            return .object((row.objectValue ?? [:]).filter { keys.contains($0.key) })
        }
    }

    static func current(_ package: ComponentJSON, in client: ComponentClient) -> ComponentJSON? {
        let rows = client.installations.filter { $0.fieldID == package.fieldID }
        guard rows.count == 1, let row = rows.first, UUID(uuidString: row.fieldID) != nil,
              ["generation","digest","source","ownerID","repositoryID","official","repository"].allSatisfy({
                  row[$0] == package[$0]
              }),
              row["manifest"]?["id"] == package["manifest"]?["id"],
              row["manifest"]?["version"] == package["manifest"]?["version"] else { return nil }
        return row
    }

    static func resolve(_ package: ComponentJSON, client: ComponentClient,
                        pending: [ComponentJSON] = []) -> Self {
        verified(package, client: client, pending: pending)
    }

    /// Missing approval status is not an empty list. A host restriction or
    /// explicitly disabled choice remains visible even while approvals load.
    static func verified(_ package: ComponentJSON, client: ComponentClient,
                         pending: [ComponentJSON]?) -> Self {
        guard let row = current(package, in: client), client.area != nil, client.project == nil,
              client.supportsMembership, row["memberAreas"]?.arrayValue != nil else { return .unknown }
        guard client.isMember(row) else { return .notAdded }
        guard client.catalog?["areaEnabled"]?.boolValue != nil else { return .unknown }
        guard client.canUseComponents(for: row) else { return .legacyRestriction }
        guard package.canJoinArea, row.canJoinArea else { return .unavailable }
        guard client.catalog?["bindings"]?.arrayValue != nil else { return .unknown }
        let grants = client.bindings.filter { $0.text("installation") == row.fieldID }
        guard !grants.isEmpty else { return row.isRetiredInstallation ? .retired : .unconfigured }
        let statuses = grants.map { bindingStatus($0, package: row, client: client, pending: pending) }
        // Keep approvals actionable. Report partial coverage only across
        // different service connectors, never from an unrelated ready page.
        if statuses.contains(.pending) { return .pending }
        let services = row.serviceEntries
        if services.count > 1 {
            var working = Set<String>(), blocked = Set<String>()
            for (grant, status) in zip(grants, statuses) where grant.text("kind") == "connector" {
                let id = grant.text("entry")
                guard services.contains(id) else { continue }
                if status == .available { working.insert(id) }
                else if status != .disabled { blocked.insert(id) }
            }
            if working.contains(where: { !blocked.subtracting([$0]).isEmpty }) { return .partial }
        }
        // A working connector is no evidence that a dependent view is ready.
        for state in [Self.account, .resource, .missingStorage, .review, .unknown, .unavailable] {
            if statuses.contains(state) { return state }
        }
        guard statuses.contains(.available) else { return .disabled }
        if statuses.contains(.disabled) { return .partial }
        // A working skill does not imply that a page or an external
        // service has a matching grant. Never infer why a grant is absent.
        let enabledEntries = Set(grants.filter { $0.items("projects").isEmpty }.map(\.activationKey))
        for kind in ["skill", "connector", "view", "widget"] {
            for entry in row["manifest"]?.items(kind + "s") ?? [] {
                if !enabledEntries.contains(kind + ":" + entry.fieldID) { return .partial }
            }
        }
        return .available
    }

    static func bindingStatus(_ row: ComponentJSON, package: ComponentJSON, client: ComponentClient,
                              pending: [ComponentJSON]?) -> Self {
        if row["configuredEnabled"] == .bool(false) { return .disabled }
        guard client.canUseComponents(for: package) else { return .legacyRestriction }
        guard let pending else { return .unknown }
        if client.accountIssue(for: row) != nil { return .account }
        if let id = row["connection"]?.stringValue {
            guard client.connections.contains(where: {
                $0.fieldID == id && $0["installation"] == row["installation"] && $0["entry"] == row["entry"]
            }), client.accountStatus(id) == .active else { return .account }
        }
        let sources = datasets(row)
        if !sources.isEmpty && !sources.isSubset(of: Set(client.datasets.filter { !$0.flag("quarantined") }.map(\.fieldID))) {
            return .resource
        }
        if row.text("kind") == "connector" {
            if let files = row["fileSelections"]?.objectValue, !files.isEmpty {
                guard let targets = client.catalog?["fileTargets"] else { return .unknown }
                for role in files.keys where targets[row.fieldID]?[role]?.stringValue.flatMap(UUID.init(uuidString:)) == nil {
                    return .resource
                }
            }
            let selected = Set(row.strings("operations"))
            let connector = package["connectors"]?[row.text("entry")]
            let operations = connector?.items("operations") ?? []
            if !operations.isEmpty && selected.isEmpty { return .review }
            if row["connection"]?.stringValue == nil &&
               operations.contains(where: { selected.contains($0.fieldID) && !$0.text("connection").isEmpty }) {
                return .account
            }
            if let allowed = row["availableOperations"]?.arrayValue,
               !selected.isSubset(of: Set(allowed.compactMap(\.stringValue))) { return .review }
            if let issue = storageIssue(row, package: package, client: client) { return issue }
        }
        guard row.flag("enabled") else { return .unavailable }
        guard row["version"]?.intValue != nil, UUID(uuidString: row.fieldID) != nil else { return .unknown }
        if ["view","widget"].contains(row.text("kind")) && client.pagePresentation(row).needsReview { return .review }
        let receipts = pending.filter {
            $0["area"] == row["area"] && $0["binding"] == row["id"] && $0["version"] == row["version"]
        }
        if receipts.contains(where: {
            $0.text("status") == "waiting" && Double($0["expires"]?.intValue ?? Int.max) > Date.now.timeIntervalSince1970
        }) { return .pending }
        if receipts.contains(where: { $0.text("status") == "unknown" && !$0.flag("modelRunning") }) { return .review }
        return .available
    }

    /// An unconfigured workspace slot is repairable. A previously selected
    /// source that is missing or revoked must go through access review instead.
    static func storageIssue(_ row: ComponentJSON, package: ComponentJSON, client: ComponentClient) -> Self? {
        guard row.text("kind") == "connector", row.flag("enabled"), row["configuredEnabled"] != .bool(false),
              let definition = package["connectors"]?[row.text("entry")] else { return nil }
        let selected = Set(row.strings("operations"))
        let slots = row["slots"]
        var missing = false
        for operation in definition.items("operations") where selected.contains(operation.fieldID) {
            guard let execution = operation["execution"], execution.text("adapter") == "storage" else { continue }
            let documents = execution.text("action") == "documents"
            let sources = documents ? definition.items("resources").filter { $0.text("type") == "documents" }
                                    : definition.items("datasets")
            guard let key = execution["slot"]?.stringValue ?? (sources.count == 1 ? sources.first?.fieldID : nil)
            else { return .review }
            // An empty slot map is an explicit revocation in the old editor.
            // A top-level dataset is only authoritative for pre-slot bindings.
            if let slots, slots.objectValue?.isEmpty != false { return .resource }
            let grant = slots?[key]
            guard let id = slots == nil ? row["dataset"] : grant?["dataset"] else {
                if grant != nil { return .resource }
                missing = true
                continue
            }
            guard let set = client.datasets.first(where: { $0["id"] == id && !$0.flag("quarantined") })
            else { return .resource }
            if ["commit","delete"].contains(execution.text("action")),
               set["manager"] != package["id"] || (grant != nil && grant?.strings("permissions").contains("manage") != true) {
                return .review
            }
        }
        return missing ? .missingStorage : nil
    }

    static func datasets(_ grant: ComponentJSON) -> Set<String> {
        let slots = grant["slots"]?.objectValue ?? [:]
        return Set((Array(slots.values) + [grant]).compactMap { $0["dataset"]?.stringValue })
    }
}
