import AidesCore
import SwiftUI

struct DriveReplacementPicker: View {
    struct Target: Identifiable, Hashable {
        let id, name, version: String
    }
    let targets: [Target]
    @Binding var state: ComponentJSON

    var selectedTarget: Binding<Target?> {
        Binding(get: {
            targets.first { $0.id == state.text("replaceid") && $0.version == state.text("replaceversion") }
        }, set: { choice in
            guard let choice, targets.contains(choice) else { return }
            state = state.updating("replaceid", .string(choice.id)).updating("replaceversion", .string(choice.version))
        })
    }

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            if targets.isEmpty {
                Text(L10n.text("No files on this page can be replaced."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            } else {
                DesktopPicker(L10n.text("Select a file to replace…"), selection: selectedTarget,
                              options: targets.map { DesktopOption<Target?>($0, $0.name, detail: $0.id + " · " + $0.version) },
                              showsLabel: false)
                    .accessibilityIdentifier("drive-replacement-picker")
                if let item = selectedTarget.wrappedValue {
                    Text(verbatim:item.name).desktopUIFont(.body)
                    Text(verbatim:item.id + " · " + item.version)
                        .desktopUIFont(.caption).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    Text(L10n.text("Review the local file with this exact name before replacing it."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                } else if !state.text("replaceid").isEmpty {
                    Text(L10n.text("The destination changed. Select the current file again."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
            }
        }.privacySensitive()
    }
}
