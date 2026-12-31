import SwiftUI

struct DesktopSectionHeader: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(verbatim: title)
            .desktopUIFont(.body, weight: .semibold)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Settings pages supply real sections, so visibility, order and identity
/// follow the same conditions as their controls and preference publishers.
struct DesktopSettingsFormStyle: FormStyle {
    @Environment(\.desktopPalette) private var palette

    func makeBody(configuration: Configuration) -> some View {
        ScrollView {
            Group(sections: configuration.content) { sections in
                DesktopSettingsGroups {
                    ForEach(sections) { section in
                        if !section.content.isEmpty {
                            VStack(alignment: .leading, spacing: 0) {
                                if !section.header.isEmpty {
                                    section.header
                                        .desktopUIFont(.body, weight: .semibold)
                                        .padding(.bottom, 12)
                                }
                                SettingsItems(items: section.content)
                                if !section.footer.isEmpty {
                                    section.footer
                                        .desktopUIFont(.callout, weight: .regular)
                                        .foregroundStyle(palette.secondary.color)
                                        .padding(.top, 6)
                                }
                            }
                        }
                    }
                }
            }
            .padding(DesktopSurface.pageInset)
        }
        .desktopUIFont(.body, weight: .regular)
        .labeledContentStyle(SettingsControlStyle())
    }
}

extension FormStyle where Self == DesktopSettingsFormStyle {
    static var desktopSettings: Self { .init() }
}

extension Form {
    // Form resolves the original sections in its caller's environment.
    // Reapplying a style to the extracted rows alone misses direct buttons.
    @MainActor func formStyle(_ style: DesktopSettingsFormStyle) -> some View {
        buttonStyle(.desktopFlat).formStyle(style)
    }
}

/// Use inside an existing scroll view for adjacent standalone groups.
struct DesktopSettingsGroups<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        Group(subviews: content) { groups in
            VStack(alignment: .leading, spacing: 0) {
                ForEach(groups) { group in
                    if group.id != groups.first?.id {
                        SettingsSeparator(betweenGroups: true)
                    }
                    group.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .buttonStyle(.desktopFlat)
    }
}

/// Each direct child is a complete setting. Put related explanatory text
/// and actions in the same stack as the value they describe.
struct DesktopSettingsGroup<Content: View>: View {
    let title: String?
    let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        Group(subviews: content) { items in
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    if let title { DesktopSectionHeader(title) }
                    SettingsItems(items: items)
                }
            }
        }
        .buttonStyle(.desktopFlat)
        .desktopUIFont(.body, weight: .regular)
        .labeledContentStyle(SettingsControlStyle())
    }
}

private struct SettingsItems: View {
    let items: SubviewsCollection

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { item in
                if item.id != items.first?.id {
                    SettingsSeparator(betweenGroups: false)
                }
                item.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Native switches, steppers and date pickers use LabeledContent to lay out
/// their label and control. Preserve their behavior in the custom form.
private struct SettingsControlStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        SettingsPairLayout {
            VStack(alignment: .leading) { configuration.label }
            VStack(alignment: .leading) { configuration.content }
        }
    }
}

struct SettingsSeparator: View {
    @Environment(\.desktopPalette) private var palette
    @Environment(\.displayScale) private var scale
    let betweenGroups: Bool

    var body: some View {
        let amount = betweenGroups ? 0.13 : 0.09
        palette.surface.mix(palette.text, palette.increased ? amount * 4 : amount).color
            .frame(height: 1 / scale)
            .padding(.vertical, betweenGroups ? 20 : 11)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Keep a single instance of each control across resizes, including focused
/// text fields and controls with open popovers.
struct SettingsPairLayout: Layout {
    /// Long descriptions can wrap in a bounded label column before the
    /// control group needs to move below it.
    var labelWidthLimit: CGFloat? = nil
    var stackedSpacing: CGFloat = 6

    private func frames(_ width: CGFloat?, _ views: Subviews) -> [CGRect] {
        guard views.count == 2 else { return stackedFrames(width, views) }
        let title = views[0].sizeThatFits(.unspecified)
        let value = views[1].sizeThatFits(.unspecified)
        let required = min(title.width, labelWidthLimit ?? title.width) + 16 + value.width
        let available = width.flatMap { $0.isFinite ? $0 : nil } ?? required
        if available >= required {
            let label = views[0].sizeThatFits(ProposedViewSize(width: available - value.width - 16, height: nil))
            let height = max(label.height, value.height)
            return [
                CGRect(origin: CGPoint(x: 0, y: (height - label.height) / 2), size: label),
                CGRect(origin: CGPoint(x: available - value.width, y: (height - value.height) / 2), size: value)
            ]
        }
        return stackedFrames(available, views)
    }

    private func stackedFrames(_ width: CGFloat?, _ views: Subviews) -> [CGRect] {
        let proposal = ProposedViewSize(width: width, height: nil)
        var top: CGFloat = 0
        return views.map { view in
            let size = view.sizeThatFits(proposal)
            defer { top += size.height + stackedSpacing }
            return CGRect(origin: CGPoint(x: 0, y: top), size: size)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let boxes = frames(proposal.width, subviews)
        return CGSize(width: boxes.map(\.maxX).max() ?? 0, height: boxes.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, box) in zip(subviews, frames(bounds.width, subviews)) {
            view.place(at: CGPoint(x: bounds.minX + box.minX, y: bounds.minY + box.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(box.size))
        }
    }
}

struct SettingsField<Control: View>: View {
    let title: String
    @ViewBuilder var control: () -> Control

    init(_ title: String, @ViewBuilder control: @escaping () -> Control) {
        self.title = title
        self.control = control
    }

    var body: some View {
        SettingsPairLayout {
            Text(verbatim: title)
                .desktopUIFont(.body, weight: .regular)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                control().accessibilityLabel(title)
            }
            .desktopUIFont(.body, weight: .regular)
        }
    }
}

struct SettingsDetail: View {
    @Environment(\.desktopPalette) private var palette
    let title: String
    let value: String

    init(_ title: String, value: String) {
        self.title = title
        self.value = value
    }

    var body: some View {
        SettingsPairLayout {
            Text(verbatim: title)
                .desktopUIFont(.body, weight: .regular)
            Text(verbatim: value)
                .desktopUIFont(.body, weight: .regular)
                .foregroundStyle(palette.secondary.color)
                .textSelection(.enabled)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

struct SettingsActions<Actions: View>: View {
    var alignment: HorizontalAlignment = .leading
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        SettingsActionLayout(alignment: alignment, spacing: 8) { actions() }
            .buttonStyle(.desktopFlat)
            .frame(maxWidth: .infinity, alignment: alignment == .trailing ? .trailing : .leading)
    }
}

/// Pick a stack layout, keeping a single control tree. A menu selection can
/// change the ideal width while its trigger is still first responder.
private struct SettingsActionLayout: Layout {
    let alignment: HorizontalAlignment
    let spacing: CGFloat

    private func stack(_ proposal: ProposedViewSize, _ views: Subviews) -> (AnyLayout, ProposedViewSize) {
        let gaps = CGFloat(max(0, views.count - 1)) * spacing
        let ideal = views.reduce(gaps) { $0 + $1.sizeThatFits(.unspecified).width }
        if let width = proposal.width, width < ideal {
            return (AnyLayout(VStackLayout(alignment: alignment, spacing: spacing)), proposal)
        }
        return (AnyLayout(HStackLayout(spacing: spacing)), ProposedViewSize(width: nil, height: proposal.height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (layout, size) = stack(proposal, subviews)
        var state = layout.makeCache(subviews: subviews)
        return layout.sizeThatFits(proposal: size, subviews: subviews, cache: &state)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (layout, size) = stack(proposal, subviews)
        var state = layout.makeCache(subviews: subviews)
        layout.placeSubviews(in: bounds, proposal: size, subviews: subviews, cache: &state)
    }
}

struct SettingsDraftKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}
