import AidesCore
import SwiftUI

/// Ordinary lookup approval alone must never grant cloud subtask calls.
struct ChatSubagentConsent: View {
    @Binding var selection: TurnSelection
    let compatible: Bool

    private var available: Bool { compatible && selection.permitsSubagents(local: false) }

    static var scope: String {
        ccText(
            "Up to 3 subtasks can use only this message and selected material approved for this model. Ordinary lookups are limited to 3 requests. All subtasks, coordination and follow-ups can make up to 6 additional requests in total to the same model.",
            "最多 3 项，只使用本条消息和已选且获准发给此模型的材料。常规检索最多 3 次。所有子任务连同协调和追问，合计最多再向同一模型请求 6 次。")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(ccText("Allow read-only subtasks for this message", "仅本条允许按需分配只读子任务"),
                   isOn: Binding(get: { selection.subagents == true }, set: { on in
                       if !on || available { selection.subagents = on ? true : nil }
                   }))
                .fixedSize(horizontal: false, vertical: true)
                .disabled(!available && selection.subagents != true)
                .accessibilityIdentifier("chat-context-subagents")
            Text(verbatim: Self.scope)
                .desktopUIFont(.caption)
                .foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: hint)
                .desktopUIFont(.caption)
                .foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var hint: String {
        if !selection.lookup { return ccText("Allow lookup requests above first.", "请先在上方允许检索请求。") }
        if !available {
            return ccText("Use subtasks separately from document analysis, attachments and other special actions.",
                          "请将子任务与逐份文档分析、附件及其他专项操作分开使用。")
        }
        return ccText("Changing the selected sources turns off subtasks.", "更改所选来源后需重新开启子任务。")
    }
}
