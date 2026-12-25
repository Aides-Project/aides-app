import AidesCore
import SwiftUI

/// Signed package declarations describe potential behavior. Actual grants
/// belong to the installed generation and are read separately in CenterAccess.
struct CenterDetailPermissions: View {
    let item: CenterItem
    let width: CGFloat
    @Environment(CenterModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 10) {
                Text(ccText("Declared access", "可能使用的操作")).desktopUIFont(.title3, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                if let entry = item.entry, let operations = entry["capabilities"]?.arrayValue {
                    Text(verbatim: ccText("Signed catalog · Version ", "官方签名目录 · 版本 ") + entry.text("version"))
                        .desktopUIFont(.body).foregroundStyle(CenterDetailSecondary())
                    if operations.isEmpty {
                        Text(ccText("No connector operations declared.", "未声明连接器操作。"))
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(operations.enumerated()), id: \.offset) { index, operation in
                                if index > 0 { Divider() }
                                CenterDetailFact(label: operationLabel(operation),
                                                 value: declaration(operation), width: width)
                            }
                        }
                    }
                } else {
                    Text(ccText("Signed declarations are unavailable. Check the installation review before proceeding.",
                                "暂无签名目录中的权限声明。安装前请在复核页核对。"))
                }
                CenterDetailFact(label: ccText("Workspace host", "工作区主机"), value: model.hostName, width: width)
            }
            CenterAccess(item: item)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func operationLabel(_ op: ComponentJSON) -> String {
        let connector = op.text("connector"), action = op.text("operation")
        if connector == action || connector.isEmpty { return ccText("Operation · ", "操作 · ") + action }
        return connector + " · " + action
    }

    private func declaration(_ op: ComponentJSON) -> String {
        let effects = op.strings("effects")
        var lines = [ComponentImpact.labels(effects).joined(separator: " · ")]
        let resources = op.strings("resources")
        if !resources.isEmpty {
            lines.append(ccText("Resources · ", "资源 · ") + resources.joined(separator: ", "))
        }
        if let account = op["connection"]?.stringValue {
            lines.append(ccText("Connection · ", "连接 · ") + account)
        }
        if let program = op["program"]?.stringValue {
            lines.append(ccText("Program · ", "程序 · ") + program)
        }
        if let destination = op["destination"]?.stringValue {
            lines.append(ccText("External destination · ", "外发目标 · ") + destination)
        } else if effects.contains("outbound") {
            lines.append(ccText("Check the destination during review.", "请在复核时核对外发目标。"))
        }
        return lines.joined(separator: "\n")
    }
}
