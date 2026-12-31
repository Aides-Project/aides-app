import SwiftUI

/// The two controls share one draft. Neither has an execution callback.
struct IWorkTemplateControls {
    let source: IWorkTemplateSource
    let choice: IWorkTemplateChoice
    let select: (IWorkTemplateList.Row?) -> Void

    func permits(_ action: String) -> Bool {
        switch action {
        case "templates": source.browse
        case "create": source.create
        default: true
        }
    }
}

struct IWorkTemplateRows: View {
    let title: String
    let controls: IWorkTemplateControls
    @Environment(\.componentMessages) private var copy

    var body: some View {
        if controls.choice.source == controls.source, let list = controls.choice.list {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: title).desktopUIFont(.headline)
                if list.rows.isEmpty {
                    Text(verbatim: copy?.message("ui.no_results") ?? L10n.lookup("No results", language: copy?.controlLanguage ?? DesktopLocalization.shared.language)).foregroundStyle(DesktopSecondary())
                }
                ForEach(list.rows) { row in
                    let active = row == controls.choice.selected
                    Button { controls.select(row) } label: {
                        HStack(alignment: .firstTextBaseline) {
                            Image(systemName: active ? "checkmark.circle.fill" : "circle").accessibilityHidden(true)
                            Text(verbatim: row.title).desktopUIFont(.body)
                                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                    }
                    .buttonStyle(.desktopFlat)
                    .accessibilityIdentifier("component-template-row-\(row.position)")
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .disabled(!controls.source.create)
                }
                if let next = list.next {
                    Text(verbatim: (copy?.message("ui.template_next") ?? L10n.lookup("Next offset", language: copy?.controlLanguage ?? DesktopLocalization.shared.language)) + " \(next)")
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
            }
        }
    }
}

struct IWorkTemplateField: View {
    let title: String
    let controls: IWorkTemplateControls
    @Environment(\.componentMessages) private var copy

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title).desktopUIFont(.callout, weight: .medium).foregroundStyle(DesktopSecondary())
            if controls.choice.source == controls.source, let row = controls.choice.selected {
                Label { Text(verbatim: row.title).fixedSize(horizontal: false, vertical: true) }
                    icon: { Image(systemName: "checkmark.circle") }
                    .desktopUIFont(.body)
                    .accessibilityAddTraits(.isSelected)
                Button(copy?.message("ui.template_clear") ?? L10n.lookup("Clear selection", language: copy?.controlLanguage ?? DesktopLocalization.shared.language)) { controls.select(nil) }
                    .buttonStyle(.desktopFlat).accessibilityIdentifier("component-template-clear")
            } else {
                Text(verbatim: copy?.message("ui.template_default") ?? L10n.lookup("Default", language: copy?.controlLanguage ?? DesktopLocalization.shared.language)).desktopUIFont(.body)
            }
        }
        .accessibilityElement(children: .contain)
    }
}
