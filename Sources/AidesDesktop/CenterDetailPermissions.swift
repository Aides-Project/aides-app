import AidesCore
import SwiftUI

/// These describe the signed offer, not a grant. Keep every distinct target and
/// effect visible even when many operations share the same declaration.
struct CenterDeclarationFacts {
    struct Fact: Identifiable {
        let id, label, value: String
    }

    let rows: [Fact]

    init(_ operations: [ComponentJSON]) {
        var facts = [Fact]()
        func add(_ id: String, _ label: String, _ values: [String]) {
            var seen = Set<String>()
            let list = values.filter { !$0.isEmpty && seen.insert($0).inserted }
            guard !list.isEmpty else { return }
            facts.append(.init(id: id, label: label, value: list.joined(separator: ccText(", ", "、"))))
        }
        add("effects", ccText("Actions", "操作"), ComponentImpact.labels(operations.flatMap { $0.strings("effects") }))
        var destinations = operations.map { $0.text("destination") }
        if operations.contains(where: { $0.strings("effects").contains("outbound") && $0.text("destination").isEmpty }) {
            destinations.append(ccText("Check the destination during review.", "请在复核时核对外发目标。"))
        }
        add("destination", ccText("External destinations", "外发目标"), destinations)
        add("program", ccText("Programs", "程序"), operations.map { $0.text("program") })
        add("resources", ccText("Resources", "资源"), operations.flatMap { $0.strings("resources") })
        add("connection", ccText("Connections", "连接"), operations.map { $0.text("connection") })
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
                Text(ccText("Declared access", "声明的访问范围")).desktopUIFont(.title3, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                if let entry = item.entry, let operations = entry["capabilities"]?.arrayValue {
                    Text(verbatim: ccText("Signed catalog version ", "签名目录版本 ") + entry.text("version"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    if operations.isEmpty {
                        Text(ccText("No connector operations declared.", "未声明连接器操作。"))
                    } else {
                        facts(operations)
                        DisclosureGroup(ccText("Operation details", "操作详情")) {
                            ForEach(Array(operations.enumerated()), id: \.offset) { index, operation in
                                if index > 0 { Divider() }
                                Text(verbatim: operationLabel(operation)).desktopUIFont(.body, weight: .medium)
                                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.top, 10)
                                facts([operation])
                            }
                        }
                    }
                } else {
                    Text(ccText("Signed declarations are unavailable. Check access before installing or updating.",
                                "暂无签名目录中的权限声明。安装或更新前请核对权限。"))
                        .foregroundStyle(DesktopWarning())
                }
                CenterDetailFact(label: ccText("Workspace host", "工作区主机"), value: model.hostName, width: width)
            }
            if item.installation == nil { CenterAccess(item: item) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func facts(_ operations: [ComponentJSON]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(CenterDeclarationFacts(operations).rows) { fact in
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
