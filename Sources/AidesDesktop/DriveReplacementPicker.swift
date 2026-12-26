import AidesCore
import SwiftUI

struct DriveReplacementPicker: View {
    struct Target: Identifiable, Equatable {
        let id, name, version: String
    }
    let targets: [Target]
    @Binding var state: ComponentJSON

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            if targets.isEmpty {
                Text(L10n.text("No files on this page can be replaced."))
                    .desktopUIFont(.caption).foregroundStyle(.secondary)
            } else {
                Menu(L10n.text("Select a file to replace…")) {
                    ForEach(targets) { item in
                        Button {
                            state = state.updating("replaceid",.string(item.id))
                                .updating("replaceversion",.string(item.version))
                        } label: { Text(verbatim:item.name) }
                    }
                }.desktopSelectionControl().accessibilityIdentifier("drive-replacement-picker")
                if let item = targets.first(where:{ $0.id == state.text("replaceid") && $0.version == state.text("replaceversion") }) {
                    Text(verbatim:item.name).desktopUIFont(.headline)
                    Text(verbatim:item.id + " · " + item.version)
                        .desktopUIFont(.caption).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    Text(L10n.text("Review the local file with this exact name before replacing it."))
                        .desktopUIFont(.caption).foregroundStyle(.secondary)
                } else if !state.text("replaceid").isEmpty {
                    Text(L10n.text("The destination changed. Select the current file again."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
            }
        }.privacySensitive()
    }
}
