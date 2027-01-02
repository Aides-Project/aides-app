import AppKit
import SwiftUI

extension EnvironmentValues {
    /// Component settings need to show the full distinguishing suffix of a
    /// resource name. Keep the compact, single-line treatment everywhere else.
    @Entry var componentSettingsPicker = false
}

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
    @Environment(\.componentSettingsPicker) private var componentSettings
    let title: String
    @Binding var selection: Value
    let options: [DesktopOption<Value>]
    let placeholder: String?
    let showsLabel: Bool
    let allowsReselection: Bool
    let compactSource: Bool

    init(_ title: String, selection: Binding<Value>, options: [DesktopOption<Value>],
         placeholder: String? = nil, showsLabel: Bool = true, allowsReselection: Bool = false,
         compactSource: Bool = false) {
        self.title = title
        _selection = selection
        self.options = options
        self.placeholder = placeholder
        self.showsLabel = showsLabel
        self.allowsReselection = allowsReselection
        self.compactSource = compactSource
    }

    fileprivate var identifier: String?

    func accessibilityIdentifier(_ identifier: String) -> Self {
        var copy = self
        copy.identifier = identifier
        return copy
    }

    var body: some View {
        if showsLabel, !title.isEmpty {
            DesktopPickerLayout(columnGap: componentSettings ? 16 : 12, rowGap: componentSettings ? 8 : 6) {
                label
                control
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

/// A short value can become a long one on confirmation. Keep the same
/// first responder when that change moves the control below its label.
private struct DesktopPickerLayout: Layout {
    let columnGap: CGFloat
    let rowGap: CGFloat

    private func sizes(width: CGFloat?, subviews: Subviews) -> (CGSize, CGSize, Bool) {
        let proposal = ProposedViewSize(width: width, height: nil)
        let label = subviews[0].sizeThatFits(.unspecified)
        let value = subviews[1].sizeThatFits(.unspecified)
        let stacked = width.map { $0 < label.width + columnGap + value.width } ?? false
        if stacked {
            return (subviews[0].sizeThatFits(proposal), subviews[1].sizeThatFits(proposal), true)
        }
        return (label, value, false)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (label, value, stacked) = sizes(width: proposal.width, subviews: subviews)
        let ideal = stacked ? max(label.width, value.width) : label.width + columnGap + value.width
        let height = stacked ? label.height + rowGap + value.height : max(label.height, value.height)
        return CGSize(width: proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ideal, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (label, value, stacked) = sizes(width: bounds.width, subviews: subviews)
        let top = stacked ? bounds.minY : bounds.midY - label.height / 2
        subviews[0].place(at: CGPoint(x: bounds.minX, y: top), proposal: ProposedViewSize(label))
        let x = stacked ? bounds.minX : bounds.maxX - value.width
        let y = stacked ? top + label.height + rowGap : bounds.midY - value.height / 2
        subviews[1].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(value))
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
                                       rtl: environment.layoutDirection == .rightToLeft,
                                       componentSettings: environment.componentSettingsPicker || picker.compactSource,
                                       compactSource: picker.compactSource)
        view.setAccessibilityIdentifier(picker.identifier)
        view.configure(title: picker.title, placeholder: picker.placeholder ?? picker.title,
                       items: options.map { DesktopPickerItem($0) }, selection: AnyHashable(picker.selection),
                       enabled: environment.isEnabled, style: style) { id in
            guard let option = options.first(where: { AnyHashable($0.value) == id }),
                  !option.disabled, picker.allowsReselection || option.value != picker.selection else { return }
            picker.selection = option.value
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DesktopPickerTrigger, context: Context) -> CGSize? {
        nsView.fittingSize(forWidth: proposal.width)
    }

    static func dismantleNSView(_ view: DesktopPickerTrigger, coordinator: ()) {
        view.detach()
    }
}
