import AidesCore
import Foundation
import SwiftUI

extension ComponentClient {
    var supportsMembership: Bool {
        catalog?.flag("memberships") == true && UUID(uuidString: catalog?.text("workspaceID") ?? "") != nil
    }

    nonisolated static var hostUpdateHint: String {
        ccText("Check component access again or update Aides on the workspace host.",
               "请重新核验组件访问权限，或更新工作区主机上的 Aides。")
    }

    var componentsAlwaysOn: Bool {
        supportsMembership && catalog?["componentsAlwaysOn"] == .number(1)
    }

    // Read-only compatibility. A binding-only host predates both switches.
    // Once hosts advertise membership we need a verifiable Area projection.
    var areaEnabled: Bool {
        guard let catalog else { return false }
        if catalog["componentsAlwaysOn"] != nil {
            guard componentsAlwaysOn, catalog["componentPause"] == nil else { return false }
        }
        if catalog["componentPause"] != nil && !hasLegacyPauseProjection { return false }
        if catalog["areaEnabled"] == nil { return !catalog.flag("memberships") }
        return catalog["areaEnabled"] == .bool(true)
    }

    var hasLegacyPauseProjection: Bool {
        supportsMembership && catalog?["componentsAlwaysOn"] == nil && catalog?["componentPause"] == .number(1)
    }

    /// A legacy or contradictory restriction is a veto, never a switch.
    /// Older hosts may project only the combined list on workspace reads.
    func isPaused(_ package: ComponentJSON) -> Bool {
        guard let area else { return false }
        if hasLegacyPauseProjection && package["pausedComponentAreas"] == nil { return true }
        for key in ["pausedComponentAreas", "pausedMemberAreas"] {
            guard let value = package[key] else { continue }
            guard let values = value.arrayValue else { return true }
            for member in values {
                guard let id = UUID(uuidString: member.stringValue ?? ""), id != area else { return true }
            }
        }
        return false
    }

    /// This is only the host-level prerequisite. Membership, individual
    /// grants and the source still have to be checked by the caller.
    func canUseComponents(for item: ComponentJSON) -> Bool {
        areaEnabled && !isPaused(item)
    }

    func migrationNotice(for item: ComponentJSON) -> UUID? {
        guard componentsAlwaysOn, project == nil, canUseComponents(for: item),
              isMember(item), installations.contains(item) else { return nil }
        return UUID(uuidString: item.text("pauseMigrationNotice"))
    }

    var supportsComponentPause: Bool { hasLegacyPauseProjection }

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

    /// Capture before confirmation. Revalidate before sending and verify the
    /// refreshed projection even when a committed request lost its reply.
    struct PauseChange: Equatable {
        let package: ComponentJSON
        let workspace: ComponentJSON
        let area: UUID
        let epoch: UUID
        let revision: Int
        let resume: Bool
    }

    func pauseChange(for package: ComponentJSON) -> PauseChange? {
        guard supportsComponentPause, let workspace = catalog?["workspaceID"],
              !busy, let area, project == nil, areaEnabled, let revision,
              package.canJoinArea, isMember(package),
              UUID(uuidString: package.text("generation")) != nil,
              CenterAreaStatus.current(package, in: self) == package,
              let paused = package["pausedComponentAreas"]?.arrayValue,
              paused.allSatisfy({ UUID(uuidString: $0.stringValue ?? "") != nil })
        else { return nil }
        return PauseChange(package: package, workspace: workspace, area: area, epoch: epoch,
                           revision: revision, resume: isPaused(package))
    }

    func applyPauseChange(_ change: PauseChange) async throws {
        guard pauseChange(for: change.package) == change else {
            throw ServerError.response(status: 409, message: "Reload before saving.")
        }
        func verified() -> Bool {
            guard catalog?["workspaceID"] == change.workspace,
                  let current = CenterAreaStatus.current(change.package, in: self),
                  let next = pauseChange(for: current) else { return false }
            return next.revision > change.revision && next.resume != change.resume
        }
        do {
            try await changeArea("componentEnabled", [
                "installation": .string(change.package.fieldID),
                "generation": .string(change.package.text("generation")),
                "enabled": .bool(change.resume)
            ], at: change.revision)
        } catch {
            guard !(error is CancellationError), !Task.isCancelled, verified() else { throw error }
            return
        }
        guard verified() else { throw ServerError.invalidResponse }
    }

    private func changeArea(_ action: String, _ fields: Payload, at revision: Int) async throws {
        guard supportsMembership, let area, let id = catalog?["workspaceID"] else { throw ServerError.invalidResponse }
        var body = fields
        body["workspaceID"] = id
        body["area"] = .string(area.uuidString)
        try await change(action, body, at: revision)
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

/// The host assigns one opaque token per affected membership. Only consume
/// it on presentation in the settings view, never when listing components.
struct ComponentMigrationNotice: View {
    let client: ComponentClient
    let item: ComponentJSON
    @ViewState private var visible: UUID?

    private static func key(_ token: UUID) -> String {
        "aides.componentMigration.v1." + token.uuidString
    }

    @MainActor
    static func claim(_ token: UUID, in store: UserDefaults) -> Bool {
        let key = Self.key(token)
        guard !store.bool(forKey: key) else { return false }
        store.set(true, forKey: key)
        return true
    }

    var body: some View {
        let token = client.migrationNotice(for: item)
        if let token, visible == token || !UserDefaults.standard.bool(forKey: Self.key(token)) {
            Text(ccText("Previously paused features are off. Turn them on as needed.",
                        "此前暂停的功能已关闭，可按需开启。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
                .onAppear {
                    if Self.claim(token, in: .standard) { visible = token }
                }
                .id(token)
        }
    }
}
