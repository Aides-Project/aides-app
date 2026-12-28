import AidesCore
import SwiftUI

/// A draft from a previous version may outlive its selection or connection.
/// Removing the restriction is explicit and never submits the message.
struct NameDraftWarning: View {
    let workspace: Workspace
    let draft: UUID
    let model: ModelProfile?

    private var nextSend: String {
        guard let model, ChatSession(workspace) != nil else {
            return ccText("Check the model and context before sending.", "发送前请核对模型和上下文。")
        }
        if model.kind.isLocal {
            return ccText("After unlinking, sending uses the workspace host’s local model and its usual context.",
                          "取消选用后，点击发送将使用工作区主机的本地模型和常规上下文。")
        }
        let destination = workspace.state.billingLabel(for: model)
        return ccText("After unlinking, sending shares the message and its usual context with \(destination) in the cloud.",
                      "取消选用后，点击发送将把消息和常规上下文交给云端 \(destination)。")
    }

    static var reason: String {
        ccText("Saved names are no longer used for new replies. Your draft hasn’t been sent.",
               "新回复不再使用已存称呼。草稿已保留，尚未发送。")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Self.reason).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("name-draft-reselect")
            Text(verbatim: nextSend)
                .fixedSize(horizontal: false, vertical: true)
            Button(ccText("Unlink saved name from draft", "取消本稿的称呼选用")) {
                workspace.clearSources(in: draft)
            }
            .disabled(workspace.isWorking)
            .accessibilityIdentifier("name-draft-remove")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .desktopUIFont(.callout)
    }
}
