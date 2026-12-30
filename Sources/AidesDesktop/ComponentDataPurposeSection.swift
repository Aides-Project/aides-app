import AidesCore
import SwiftUI

extension ComponentDataPurposeSelection.Use {
    var label: String {
        switch self {
        case .display: L10n.text("Show in Aides")
        case .localModel: L10n.text("Send to the server’s local model")
        case .cloudModel: L10n.text("Send to a cloud model")
        case .storage: L10n.text("Keep a copy in this workspace")
        case .index: L10n.text("Index for search")
        case .vector: L10n.text("Create vectors for similarity search")
        case .automation: L10n.text("Use in background automations")
        }
    }
}

struct ResourceUseResetReview: Identifiable {
    let id = UUID()
    let connector: ComponentJSON
    let selection: ComponentDataPurposeSelection

    var added: [(resource: String, uses: [ComponentDataPurposeSelection.Use])] {
        selection.resources.compactMap { resource in
            let previous = selection.choices(for: resource)
            let extra = ComponentDataPurposeSelection.Use.allCases.filter {
                selection.selected.contains($0) && !previous.contains($0)
            }
            return extra.isEmpty ? nil : (resource, extra)
        }
    }

    func removingLimits(connector: ComponentJSON, draft: ComponentJSON) -> ComponentJSON? {
        guard self.connector == connector, selection.draft == draft, selection.scoped else { return nil }
        return selection.scope(false)
    }
}

/// Both local and paired clients edit the same draft. The host rechecks the
/// revision, resource scope and current permissions on save and on every use.
struct ComponentDataPurposeSection: View {
    typealias Selection = ComponentDataPurposeSelection
    let connector: ComponentJSON
    @Binding var draft: ComponentJSON
    let selectingSource: Bool
    @ViewState private var reset: ResourceUseResetReview?

    private var current: Selection? { Selection(connector: connector, draft: draft) }

    var body: some View {
        if let selection = current {
            Section {
                if selectingSource {
                    note("New sources start with display only. After setup, edit the connector to change how its data can be used.")
                } else {
                    note("Choose how this workspace can use data from this source. Each operation still needs service access and any required approvals.")
                    switches(selection, resource: nil)
                    VStack(alignment: .leading, spacing: 6) {
                        requirements(selection)
                        operationLimits(selection)
                    }
                    resourceLimits(selection)
                    SettingsPairLayout {
                        note("Save to apply changes on all devices. Review linked pages, widgets and automations if they stop working.")
                        Button(L10n.text("Revoke all data uses"), role: .destructive) {
                            if let current { draft = current.revokingAll() }
                        }
                        .buttonStyle(.desktopFlat)
                        .accessibilityIdentifier("component-purpose-revoke")
                        .disabled(selection.selected.isEmpty && !draft.flag("eligible"))
                    }
                }
            } header: {
                DesktopSectionHeader(L10n.text("Source data use"))
            }
        }
    }

    @ViewBuilder private func operationLimits(_ selection: Selection) -> some View {
        if selection.operations.isEmpty {
            note("Select an operation above to see which uses it supports.")
        } else {
            DisclosureGroup(L10n.text("Service limits by operation")) {
                ForEach(selection.operations, id: \.fieldID) { operation in
                    let limits = selection.limit(for: operation)
                    let labels = Selection.Use.allCases.filter(limits.contains).map(\.label)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: operation.permissionLabel).desktopUIFont(.callout, weight: .medium)
                        if labels.isEmpty {
                            note("No approved uses are available. Check the service setup and update the App Server.")
                        } else {
                            ForEach(labels, id: \.self) { label in
                                Text(verbatim: label).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var cloudRequirement: some View {
        Text(ccText("This setting alone doesn’t authorize a cloud request. The source must be eligible for cloud use, and the host checks permissions for each request.",
                    "仅开启这项用途不会授权云端请求。来源还须具备云端使用资格，主机会逐次核对权限。"))
            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func requirements(_ selection: Selection) -> some View {
        if !selection.selected.contains(.display) {
            note("Pages, widgets and model replies need permission to show results.")
        }
        if selection.selected.contains(.cloudModel) {
            cloudRequirement
        }
        if selection.selected.contains(.automation) && !selection.selected.contains(.storage) {
            note("Background sync also needs permission to keep a workspace copy.")
        }
        if selection.selected.contains(.vector) && !selection.selected.contains(.index) {
            note("Similarity search also needs search indexing.")
        }
        note("Changing accounts or adding resources or operations clears uses beyond display. Review your choices before saving.")
    }

    private func switches(_ selection: Selection, resource: String?) -> some View {
        let selected = resource.map(selection.choices(for:)) ?? selection.selected
        let available = resource == nil ? selection.available : selection.available.intersection(selection.selected)
        return ForEach(Selection.Use.allCases, id: \.self) { use in
            let checked = selected.contains(use)
            let supported = available.contains(use)
            Toggle(isOn: Binding(get: { checked }, set: { on in
                if let current { draft = current.setting(use, enabled: on, resource: resource) }
            })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: use.label)
                    if !supported && checked {
                        note("Unavailable for the selected operations. You can still revoke this choice.")
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.switch)
            .disabled(!supported && !checked)
            .accessibilityIdentifier((resource == nil ? "component-purpose-" : "component-resource-purpose-") + use.rawValue)
        }
    }

    @ViewBuilder private func resourceLimits(_ selection: Selection) -> some View {
        if !selection.canScopeResources {
            note("These resource identifiers cannot be distinguished or are too long. Use a smaller selection or separate connectors to set individual limits.")
        }
        if selection.scoped {
            note("A resource can only use permissions enabled above. Combined results use the permissions shared by all selected resources.")
            if selection.canScopeResources && selection.resources.isEmpty {
                note("No resource is selected. Select a resource or remove its limits to allow data use.")
            }
            ForEach(selection.resources, id: \.self) { resource in
                DisclosureGroup {
                    switches(selection, resource: resource)
                } label: {
                    Text(verbatim: resource).fixedSize(horizontal: false, vertical: true)
                }
            }
            Button(L10n.text("Remove resource limits…")) {
                reset = ResourceUseResetReview(connector: connector, selection: selection)
            }
            .buttonStyle(.desktopFlat)
            .sheet(item: $reset) { review in
                resetReview(review)
            }
            .onChange(of: draft) { reset = nil }
            .onChange(of: connector) { reset = nil }
        } else if !selection.resources.isEmpty {
            Button(L10n.text("Limit use by resource")) {
                if let current { draft = current.scope(true) }
            }
            .buttonStyle(.desktopFlat)
        }
    }

    private func resetReview(_ review: ResourceUseResetReview) -> some View {
        let changes = review.added
        return VStack(alignment: .leading, spacing: 12) {
            DesktopSectionHeader(L10n.text("Apply the source choices to every resource?"))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    Text(L10n.text("This removes individual restrictions, including any permissions you turned off for one resource."))
                    if !review.selection.canScopeResources {
                        note("These resource identifiers cannot be distinguished or are too long. Use a smaller selection or separate connectors to set individual limits.")
                    } else if !changes.isEmpty {
                        DesktopSectionHeader(ccText("Additional uses by resource", "各项资源新增的用途"))
                        ForEach(changes.indices, id: \.self) { index in
                            let change = changes[index]
                            SettingsDetail(change.resource, value: change.uses.map(\.label).joined(separator: "\n"))
                        }
                    }
                    if review.selection.selected.contains(.cloudModel) {
                        cloudRequirement
                    }
                    note("Save to apply changes on all devices. Review linked pages, widgets and automations if they stop working.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel"), role: .cancel) { reset = nil }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.text("Remove resource limits"), role: .destructive) {
                    if reset?.id == review.id, let next = review.removingLimits(connector: connector, draft: draft) {
                        draft = next
                    }
                    reset = nil
                }
                .accessibilityIdentifier("resource-use-reset-confirm")
            }
        }
        .padding(DesktopSurface.pageInset)
        .privacySensitive()
        .desktopUIFont(.body)
        .managementSheetSize(CGSize(width: 520, height: 395))
    }

    private func note(_ text: LocalizedText) -> some View {
        Text(L10n.text(text)).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            .fixedSize(horizontal: false, vertical: true)
    }
}
