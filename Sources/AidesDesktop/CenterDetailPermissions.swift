import AidesCore
import SwiftUI

/// These describe the signed offer, not a grant. Keep every distinct target and
/// effect visible even when many operations share the same declaration.
struct CenterDeclarationFacts {
    struct Fact: Identifiable {
        let id, label, value: String
    }

    let rows: [Fact]

    init(_ operations: [ComponentJSON], detailed: Bool = false) {
        var facts = [Fact]()
        func add(_ id: String, _ label: String, _ values: [String]) {
            var seen = Set<String>()
            let list = values.filter { !$0.isEmpty && seen.insert($0).inserted }
            guard !list.isEmpty else { return }
            facts.append(.init(id: id, label: label, value: list.joined(separator: L10n.text(", ", id: "list.separator"))))
        }
        let impact = ComponentImpact(operations)
        add("effects", L10n.text("Data access"), impact.dataActions)
        add("destination", impact.effects.contains("outbound") ? L10n.text("Send data to")
            : L10n.text("Network destinations"), impact.outboundTargets)
        add("program", L10n.text("Run programs"), impact.executionTargets)
        add("resources", L10n.text("Resources", id: "centerDetailPermissions.resources"), detailed ? impact.resourceTypes : impact.resourceNames)
        if detailed {
            add("connection", L10n.text("Connections"), operations.map { $0.text("connection") })
        } else if operations.contains(where: { !$0.text("connection").isEmpty }) {
            add("connection", L10n.text("Accounts"), [L10n.text("Requires an account connection")])
        }
        rows = facts
    }
}

/// Potential access comes from the catalog. Actual grants must be read from
/// the workspace and matched to the installed generation in CenterAccess.
struct CenterDetailPermissions: View {
    let item: CenterItem
    let width: CGFloat
    @Environment(CenterModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if item.installation != nil { CenterAccess(item: item) }
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.text("Declared access")).desktopUIFont(.title3, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                if let entry = item.entry, let operations = entry["capabilities"]?.arrayValue {
                    Text(verbatim: L10n.text("Signed catalog version ") + entry.text("version"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    if operations.isEmpty {
                        Text(L10n.text("No connector operations declared."))
                    } else {
                        facts(operations)
                        DisclosureGroup(L10n.text("Operation details")) {
                            ForEach(Array(operations.enumerated()), id: \.offset) { index, operation in
                                if index > 0 { Divider() }
                                Text(verbatim: operationLabel(operation)).desktopUIFont(.body, weight: .medium)
                                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.top, 10)
                                facts([operation], detailed: true)
                            }
                        }
                    }
                } else {
                    Text(L10n.text("Signed declarations are unavailable. Check access before installing or updating."))
                        .foregroundStyle(DesktopWarning())
                }
                CenterDetailFact(label: L10n.text("Workspace host"), value: model.hostName, width: width)
            }
            if item.installation == nil { CenterAccess(item: item) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func facts(_ operations: [ComponentJSON], detailed: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(CenterDeclarationFacts(operations, detailed: detailed).rows) { fact in
                CenterDetailFact(label: fact.label, value: fact.value, width: width)
            }
        }
    }

    private func operationLabel(_ op: ComponentJSON) -> String {
        let connector = op.text("connector"), action = op.text("operation")
        if connector == action || connector.isEmpty { return action }
        return connector + "." + action
    }
}
