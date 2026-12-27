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

    static func options(_ targets: [Target]) -> [DesktopOption<Target?>] {
        targets.map { item in
            let duplicate = targets.contains {
                $0.id != item.id && $0.name.caseInsensitiveCompare(item.name) == .orderedSame
            }
            return DesktopOption<Target?>(item, item.name, detail: duplicate ? item.id : nil)
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            if targets.isEmpty {
                Text(L10n.text("No files on this page can be replaced."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            } else {
                DesktopPicker(L10n.text("Select a file to replace…"), selection: selectedTarget,
                              options: Self.options(targets),
                              showsLabel: false)
                    .accessibilityIdentifier("drive-replacement-picker")
                if let item = selectedTarget.wrappedValue {
                    if targets.contains(where: { $0.id != item.id && $0.name.caseInsensitiveCompare(item.name) == .orderedSame }) {
                        SettingsDetail(ccText("File ID", "文件编号"), value: item.id)
                    }
                    DisclosureGroup(ccText("Verify file version", "核对文件版本")) {
                        SettingsDetail(L10n.text("Version"), value: item.version)
                        SettingsDetail(ccText("File ID", "文件编号"), value: item.id)
                    }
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
