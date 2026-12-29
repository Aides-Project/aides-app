import AidesCore
import SwiftUI

/// Ordinary lookup approval alone must never grant cloud subtask calls.
struct ChatSubagentConsent: View {
    @Binding var selection: TurnSelection
    let compatible: Bool

    private var available: Bool { compatible && selection.permitsSubagents(local: false) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(ccText("Allow read-only subtasks for this message", "仅本条允许按需分配只读子任务"),
                   isOn: Binding(get: { selection.subagents == true }, set: { on in
                       if !on || available { selection.subagents = on ? true : nil }
                   }))
                .disabled(!available && selection.subagents != true)
                .accessibilityIdentifier("chat-context-subagents")
            Text(verbatim: ccText(
                "This model can split the work into up to 3 subtasks. Beyond the 3 ordinary lookups, it can make up to 6 more requests, including coordination and follow-ups. Subtasks use only this message and selected material approved for this model.",
                "此模型可按需分配最多 3 项子任务。除上述 3 次检索外，还可向同一模型发送最多 6 次请求，含协调和追问。子任务仅使用本条消息和已选且允许发给此模型的材料。"))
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
