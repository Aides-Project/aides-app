import AidesCore
import SwiftUI

/// A lookup or a local route alone never grants permission to delegate.
struct ChatSubagentConsent: View {
    @Binding var selection: TurnSelection
    let compatible: Bool
    var local = false
    var supported = true
    var showingFullMessage = false

    private var available: Bool {
        supported && compatible && selection.grantingSubagents(local: local) != nil
    }

    var consent: Binding<Bool> {
        Binding(get: { selection.subagents == true }, set: { on in
            if !on {
                selection.clearSubagentConsent(local: local)
            } else if supported && compatible, let next = selection.grantingSubagents(local: local) {
                selection = next
            }
        })
    }

    static var scope: String {
        ccText(
            "Up to 3 subtasks can use only this message and selected material approved for this model. Ordinary lookups are limited to 3 requests. All subtasks, coordination and follow-ups can make up to 6 additional requests in total to the same model.",
            "最多 3 项，只使用本条消息和已选且获准发给此模型的材料。常规检索最多 3 次。所有子任务连同协调和追问，合计最多再向同一模型请求 6 次。")
    }

    static var unavailable: String {
        ccText("Subtasks are unavailable. Update the host or check that this connection supports review before sending.",
               "子任务不可用。请更新主机或检查当前连接是否支持发送前复核。")
    }

    static var finalReview: String {
        ccText("For two originals, start separate lines with I1: and I2: and review recipients for each part. Otherwise review the full message or go back to edit it. Tool permissions and approval rules stay the same.",
               "两份原文请分行用 I1: 和 I2: 开头，发送前复核每段发给谁。未分段时可核对整条消息或返回编辑。工具权限和审批规则不变。")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(local
                   ? ccText("Allow read-only subtasks on the local model for this message", "仅本条允许本地模型按需分配只读子任务")
                   : ccText("Allow read-only subtasks for this message", "仅本条允许按需分配只读子任务"),
                   isOn: consent)
                .fixedSize(horizontal: false, vertical: true)
                .disabled(!available && selection.subagents != true)
                .accessibilityIdentifier("chat-context-subagents")
            if supported {
                if local {
                    note(ccText("This also enables lookups on the workspace host for this turn. The same local model handles the checks.",
                                "同时开启本次检索。核对由工作区主机上的同一本地模型完成。"))
                }
                note(Self.scope)
                if selection.subagents == true && !showingFullMessage {
                    note(Self.finalReview)
                        .accessibilityIdentifier("chat-context-subagents-final-review")
                }
                note(hint)
            } else {
                note(Self.unavailable)
                    .accessibilityIdentifier("chat-context-subagents-unavailable")
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .desktopUIFont(.caption)
            .foregroundStyle(DesktopSecondary())
            .fixedSize(horizontal: false, vertical: true)
    }

    private var hint: String {
        if !local && !selection.lookup {
            return ccText("Allow lookup requests above first.", "请先在上方允许检索请求。")
        }
        if !available {
            return ccText("Use subtasks separately from document analysis, attachments and other special actions.",
                          "请将子任务与逐份文档分析、附件及其他专项操作分开使用。")
        }
        return ccText("Changing the selected sources turns off subtasks.", "更改所选来源后需重新开启子任务。")
    }
}
