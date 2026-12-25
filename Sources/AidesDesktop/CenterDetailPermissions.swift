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
                        .desktopUIFont(.body).foregroundStyle(.secondary)
                    if operations.isEmpty {
                        Text(ccText("No connector operations declared.", "未声明连接器操作。"))
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(operations.enumerated()), id: \.offset) { index, operation in
                                if index > 0 { Divider() }
                                CenterDetailFact(label: operation.text("connector") + " · " + operation.text("operation"),
                                                 value: declaration(operation), width: width)
                            }
                        }
                    }
                } else {
                    Text(ccText("Signed declarations are unavailable. Check the installation review before proceeding.",
                                "暂无签名目录中的权限声明。安装前请在复核页核对。"))
                }
                Text(ccText("Installation grants no access. Choose resources and accounts separately in each Area. Its approval rules still apply.",
                            "安装不会授予访问权限。请在每个领域分别选择资源、连接账户。执行时仍需遵守该领域的审批规则。"))
                    .desktopUIFont(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                CenterDetailFact(label: ccText("Workspace host", "工作区主机"), value: model.hostName, width: width)
            }
            if item.installation != nil {
                CenterAccess(item: item)
            } else {
                Text(ccText("Review the specific resources and destinations before installing. After setup, you can check each Area’s access here.",
                            "安装前请复核具体资源与外发目标。配置完成后，可在此查看每个领域的实际权限。"))
                    .desktopUIFont(.body)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
