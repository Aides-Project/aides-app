import AppKit
import SwiftUI

struct DesktopOption<Value: Hashable> {
    let value: Value
    let title: String
    let systemImage: String?
    let swatch: Color?
    let detail: String?
    let disabled: Bool
    let accessibilityIdentifier: String?

    init(_ value: Value, _ title: String, systemImage: String? = nil, swatch: Color? = nil,
         detail: String? = nil, disabled: Bool = false, accessibilityIdentifier: String? = nil) {
        self.value = value
        self.title = title
        self.systemImage = systemImage
        self.swatch = swatch
        self.detail = detail
        self.disabled = disabled
        self.accessibilityIdentifier = accessibilityIdentifier
    }
}

struct DesktopPicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [DesktopOption<Value>]
    let placeholder: String?
    let showsLabel: Bool
    let allowsReselection: Bool

    init(_ title: String, selection: Binding<Value>, options: [DesktopOption<Value>],
         placeholder: String? = nil, showsLabel: Bool = true, allowsReselection: Bool = false) {
        self.title = title
        _selection = selection
        self.options = options
        self.placeholder = placeholder
        self.showsLabel = showsLabel
        self.allowsReselection = allowsReselection
    }

    fileprivate var identifier: String?

    func accessibilityIdentifier(_ identifier: String) -> Self {
        var copy = self
        copy.identifier = identifier
        return copy
    }

    var body: some View {
        if showsLabel, !title.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    label.fixedSize()
                    Spacer(minLength: 0)
                    control.fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    label.fixedSize(horizontal: false, vertical: true)
                    control
                }
            }
        } else {
            control
        }
    }

    private var label: some View {
        Text(verbatim: title).desktopUIFont(.body, weight: .regular)
            .fontWeight(.regular).accessibilityHidden(true)
    }

    private var control: some View {
        DesktopPickerBridge(picker: self)
    }
}

/// Type erasure stops at the display boundary. In particular Optional.none is
/// a real selectable ID and is distinct from the absence of a matching row.
struct DesktopPickerItem: Equatable {
    let id: AnyHashable
    let title: String
    let systemImage: String?
    let swatch: Color?
    let detail: String?
    let disabled: Bool
    let accessibilityIdentifier: String?

    init<Value>(_ option: DesktopOption<Value>) {
        id = AnyHashable(option.value)
        title = option.title
        systemImage = option.systemImage
        swatch = option.swatch
        detail = option.detail
        disabled = option.disabled
        accessibilityIdentifier = option.accessibilityIdentifier
    }
}

private struct DesktopPickerBridge<Value: Hashable>: NSViewRepresentable {
    let picker: DesktopPicker<Value>

    func makeNSView(context: Context) -> DesktopPickerTrigger { DesktopPickerTrigger() }

    func updateNSView(_ view: DesktopPickerTrigger, context: Context) {
        let environment = context.environment
        let options = picker.options
        let style = DesktopPickerStyle(palette: environment.desktopPalette,
                                       typography: environment.desktopTypography,
                                       rtl: environment.layoutDirection == .rightToLeft)
        if let id = picker.identifier { view.setAccessibilityIdentifier(id) }
        view.configure(title: picker.title, placeholder: picker.placeholder ?? picker.title,
                       items: options.map { DesktopPickerItem($0) }, selection: AnyHashable(picker.selection),
                       enabled: environment.isEnabled, style: style) { id in
            guard let option = options.first(where: { AnyHashable($0.value) == id }),
                  !option.disabled, picker.allowsReselection || option.value != picker.selection else { return }
            picker.selection = option.value
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DesktopPickerTrigger, context: Context) -> CGSize? {
        let size = nsView.intrinsicContentSize
        return CGSize(width: min(size.width, proposal.width ?? size.width), height: size.height)
    }

    static func dismantleNSView(_ view: DesktopPickerTrigger, coordinator: ()) {
        view.detach()
    }
}
