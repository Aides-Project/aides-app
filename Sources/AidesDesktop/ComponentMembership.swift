import AidesCore
import Foundation

extension ComponentClient {
    var supportsMembership: Bool {
        catalog?.flag("memberships") == true && UUID(uuidString: catalog?.text("workspaceID") ?? "") != nil
    }

    var areaEnabled: Bool { catalog?["areaEnabled"]?.boolValue ?? !supportsMembership }

    func isMember(_ package: ComponentJSON) -> Bool {
        guard let area else { return false }
        if supportsMembership { return package.strings("memberAreas").contains(area.uuidString) }
        // Older hosts have no membership projection. Show only actual bindings,
        // never the broader list of Areas owning a package's datasets.
        return bindings.contains { $0.text("installation") == package.fieldID }
    }

    var members: [ComponentJSON] { installations.filter(isMember) }

    func setMembership(_ package: ComponentJSON, joined: Bool, at revision: Int) async throws {
        guard !busy, installations.contains(package), !joined || package.canJoinArea,
              UUID(uuidString: package.fieldID) != nil else { throw ServerError.invalidResponse }
        guard joined != isMember(package) else { return }
        var fields: Payload = ["installation": .string(package.fieldID)]
        if package["generation"]?.stringValue != nil { fields["generation"] = package["generation"] }
        try await changeArea(joined ? "join" : "leave", fields, at: revision)
        guard let current = installations.first(where: { $0.fieldID == package.fieldID }),
              current["generation"] == package["generation"], isMember(current) == joined
        else { throw ServerError.response(status: 409, message: "Reload before saving.") }
    }

    func setAreaEnabled(_ enabled: Bool, at revision: Int) async throws {
        guard enabled != areaEnabled else { return }
        try await changeArea("areaEnabled", ["enabled": .bool(enabled)], at: revision)
        guard areaEnabled == enabled else { throw ServerError.response(status: 409, message: "Reload before saving.") }
    }

    private func changeArea(_ action: String, _ fields: Payload, at revision: Int) async throws {
        guard supportsMembership, let area, let id = catalog?["workspaceID"] else { throw ServerError.invalidResponse }
        var body = fields
        body["workspaceID"] = id
        body["area"] = .string(area.uuidString)
        do {
            try await change(action, body, at: revision)
        } catch {
            // The host may have committed the write even if the response was lost.
            if !busy && !Task.isCancelled { await refresh(force: true) }
            throw error
        }
        guard catalog?["workspaceID"] == id, supportsMembership else { throw ServerError.invalidResponse }
    }
}

extension ComponentJSON {
    var componentName: String {
        componentCopy.message("component.name") ?? self["manifest"]?["name"]?.stringValue ?? fieldID
    }

    var canJoinArea: Bool { !flag("invalid") && !flag("incompatible") }

    var componentSummary: String {
        if flag("upgradeClient") { return L10n.text("This page requires a newer Aides client.") }
        if flag("incompatible") { return L10n.text("Update the App Server to use this component.") }
        if flag("invalid") { return L10n.text("Check this package in Components → Installed.") }
        return componentCopy.message("component.description") ?? self["manifest"]?["description"]?.stringValue ?? sourceLabel
    }
}
