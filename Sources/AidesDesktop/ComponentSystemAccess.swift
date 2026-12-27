import AidesCore
import SwiftUI

extension Workspace {
    /// Local revocation takes effect before registration reaches the host.
    /// Never count an obsolete board row as consent from this Mac.
    var systemMonitorProfiles: [DeviceProfile] {
        files.board.profiles.filter { $0.id != deviceID || $0.systemGrant == files.systemGrant }
    }
}

extension SystemSelection {
    static func operation(in definition: ComponentJSON?) -> ComponentJSON? {
        definition?.items("operations").first { operation in
            guard let execution = operation["execution"] else { return false }
            return execution.text("adapter") == "host" && execution.text("capability") == "system"
                && execution["version"] == .number(1) && execution.text("action") == "sample"
        }
    }

    init?(binding: ComponentJSON) {
        let resources = binding.items("resources")
        guard resources.count == 1, let selector = resources.first?.stringValue else { return nil }
        self.init(selector)
    }

    var local: Self { Self(device: device, grant: grant, cloud: false) }

    func available(in profiles: [DeviceProfile]) -> Bool {
        let matches = profiles.filter { $0.id == device }
        return matches.count == 1 && matches[0].systemGrant == grant && matches[0].systemAvailable
    }

    static func choices(_ profiles: [DeviceProfile]) -> [Self] {
        let groups = Dictionary(grouping: profiles, by: \.id)
        return profiles.compactMap { profile in
            guard groups[profile.id]?.count == 1, profile.systemAvailable, let grant = profile.systemGrant
            else { return nil }
            return Self(device: profile.id, grant: grant, cloud: false)
        }
    }
}

extension BindingDraft {
    var systemSelection: SystemSelection? { SystemSelection(binding: value) }

    /// Bind the exact grant the user saw. Re-authorizing even the same device
    /// issues a different grant and never inherits its previous cloud consent.
    mutating func selectSystem(_ id: String, profiles: [DeviceProfile]) {
        let next = SystemSelection.choices(profiles).first { $0.selector == id }
        guard next != systemSelection?.local else { return }
        value = value.updating("resources", .array(next.map { [.string($0.selector)] } ?? []))
            .updating("eligible", .bool(false))
    }

    mutating func allowSystemCloud(_ allow: Bool, profiles: [DeviceProfile]) {
        guard let selection = systemSelection, !allow || selection.available(in: profiles) else { return }
        let next = SystemSelection(device: selection.device, grant: selection.grant, cloud: allow)
        value = value.updating("resources", .array([.string(next.selector)]))
            .updating("eligible", .bool(allow))
    }

    func canSaveSystem(profiles: [DeviceProfile]) -> Bool {
        guard let selection = systemSelection, selection.cloud == value.flag("eligible") else { return false }
        return selection.available(in: profiles) || (!value.flag("enabled") && !value.fieldID.isEmpty)
    }
}

struct ComponentSystemPicker: View {
    let workspace: Workspace
    @Binding var draft: BindingDraft

    private var profiles: [DeviceProfile] { workspace.systemMonitorProfiles }

    var body: some View {
        let choices = SystemSelection.choices(profiles)
        let target = draft.systemSelection?.local
        let available = target.map(choices.contains) == true
        VStack(alignment: .leading, spacing: 5) {
            DesktopPicker(L10n.text("Device to monitor"), selection: Binding(
                get: { draft.systemSelection?.local.selector ?? "" },
                set: { draft.selectSystem($0, profiles: profiles) }
            ), options: Self.options(choices: choices, target: target, label: { workspace.deviceLabel($0) }))
            .accessibilityIdentifier("system-monitor-device")
            if !available {
                Text(L10n.text("Open Settings → Devices, select the Mac to monitor and allow system monitoring. Then select it here."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
            }
        }
        VStack(alignment: .leading, spacing: 5) {
            Toggle(L10n.text("Share system metrics with cloud models"), isOn: Binding(
                get: { draft.systemSelection?.cloud == true && draft.value.flag("eligible") },
                set: { draft.allowSystemCloud($0, profiles: profiles) }
            ))
            .toggleStyle(.switch)
            .disabled(!available && draft.systemSelection?.cloud != true)
            .accessibilityIdentifier("system-monitor-cloud")
            Text(L10n.text("Cloud models can receive CPU, memory and startup disk usage only when you explicitly reference this connector in chat. Changing the device turns sharing off."))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
        }
    }

    static func options(choices: [SystemSelection], target: SystemSelection?, label: (UUID) -> String) -> [DesktopOption<String>] {
        var options = [DesktopOption("", L10n.text("None"))]
        if let target, !choices.contains(target) {
            options.append(.init(target.selector, label(target.device) + " (" + L10n.text("Unavailable") + ")", disabled: true))
        }
        options += choices.map { .init($0.selector, label($0.device)) }
        return options
    }
}

extension ComponentClient {
    func systemConnector(for row: ComponentJSON) -> ComponentJSON? {
        guard let package = installations.first(where: { $0.fieldID == row.text("installation") }),
              let connector = row.text("kind") == "connector" ? row :
                bindings.first(where: { $0["id"] == row["connector"] }),
              connector.text("kind") == "connector", connector["installation"] == row["installation"],
              SystemSelection.operation(in: package["connectors"]?[connector.text("entry")]) != nil
        else { return nil }
        return connector
    }

    func systemTarget(for row: ComponentJSON) -> SystemSelection? {
        guard let connector = systemConnector(for: row),
              row.text("kind") == "connector" || !pagePresentation(row).needsReview else { return nil }
        return SystemSelection(binding: connector)
    }
}
