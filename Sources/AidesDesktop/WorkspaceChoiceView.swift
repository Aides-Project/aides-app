import SwiftUI

struct WorkspaceChoiceView: View {
    let item: SavedWorkspace
    let target: String
    let decide: (WorkspaceChoice?) -> Void
    @ViewState private var deleting = false

    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Text(L10n.text("Switch workspace")).desktopUIFont(.title2,weight:.semibold)
            Text(verbatim:item.name + " → " + target).textSelection(.enabled)
            Text(verbatim:item.identity.path).desktopUIFont(.caption).foregroundStyle(.secondary)
            Picker(L10n.text("Local workspace"),selection:$deleting) {
                Text(L10n.text("Keep on this Mac")).tag(false)
                Text(L10n.text("Permanently delete")).tag(true)
            }.pickerStyle(.radioGroup)
            Text(L10n.text("Chats, projects, documents, memories, components, credentials and schedules stay separate. Saved workspaces stop running. External files and shared models are kept. Unsaved drafts will close."))
                .desktopUIFont(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                Spacer()
                Button(L10n.text("Cancel")) { decide(nil) }.keyboardShortcut(.cancelAction)
                if deleting {
                    Button(L10n.text("Review deletion…"),role:.destructive) { decide(.delete(item.identity)) }
                } else {
                    Button(L10n.text("Keep and switch")) { decide(.keep) }.keyboardShortcut(.defaultAction)
                }
            }
        }.padding(24).frame(minWidth:360,idealWidth:460,maxWidth:520)
    }
}
