import SwiftUI

/// A draft from a previous version may outlive its selection or connection.
/// Removing the restriction is explicit and never submits the message.
struct NameDraftWarning: View {
    let workspace: Workspace
    let draft: UUID

    static var reason: String {
        ccText("Saved names are no longer used for new replies. Your draft hasn’t been sent.",
               "新回复不再使用已存称呼。草稿已保留，尚未发送。")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Self.reason).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("name-draft-reselect")
            Text(ccText("Removing the selection restores the current model and its usual context. Review before sending.",
                        "移除选用后将恢复当前模型及其常规上下文。请核对后再发送。"))
                .fixedSize(horizontal: false, vertical: true)
            Button(ccText("Remove selection from this draft", "仅从这份草稿移除选用")) {
                workspace.clearSources(in: draft)
            }
            .disabled(workspace.isWorking)
            .accessibilityIdentifier("name-draft-remove")
        }
        .desktopUIFont(.callout)
    }
}
