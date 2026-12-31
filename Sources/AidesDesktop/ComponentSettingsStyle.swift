import SwiftUI

extension View {
    /// Only the component setup surfaces opt in. Native control selection
    /// and the owner of the expanded binding stay at the call site.
    func componentSettingsStyle() -> some View {
        environment(\.componentSettingsPicker, true)
            .disclosureGroupStyle(ComponentSettingsDisclosureStyle())
    }

    func componentSecondaryDisclosure(identifier: String? = nil) -> some View {
        disclosureGroupStyle(ComponentSettingsDisclosureStyle(secondary: true, identifier: identifier))
    }

    // Applying accessibilityIdentifier to the entire group overrides the
    // identifiers of its expanded switches and their individual actions.
    func componentDisclosure(identifier: String) -> some View {
        disclosureGroupStyle(ComponentSettingsDisclosureStyle(identifier: identifier))
    }
}

struct ComponentSettingText: View {
    enum Role { case group, source, name, detail, date, number, unit }

    let text: String
    let role: Role

    init(_ text: String, _ role: Role = .name) {
        self.text = text
        self.role = role
    }

    @ViewBuilder var body: some View {
        let label = Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        switch role {
        case .group:
            DesktopSectionHeader(text)
        case .source:
            label.desktopUIFont(.callout, weight: .medium).foregroundStyle(DesktopSecondary())
        case .name:
            label.desktopUIFont(.body, weight: .regular)
        case .detail, .unit:
            label.desktopUIFont(.callout, weight: .regular).foregroundStyle(DesktopSecondary())
        case .date, .number:
            label.desktopUIFont(.body, weight: .regular, monospacedDigit: true)
        }
    }
}

struct ComponentSettingRow<Label: View, Control: View>: View {
    @Environment(\.desktopTypography) private var typography
    private let label: Label
    private let detail: String?
    private let control: Control

    init(_ name: String, detail: String? = nil, @ViewBuilder control: () -> Control)
        where Label == ComponentSettingText {
        label = ComponentSettingText(name)
        self.detail = detail
        self.control = control()
    }

    init(@ViewBuilder label: () -> Label, @ViewBuilder control: () -> Control) {
        self.label = label()
        detail = nil
        self.control = control()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingsPairLayout(labelWidthLimit: typography.uiSize * 10, stackedSpacing: 8) {
                VStack(alignment: .leading, spacing: 4) { label }
                VStack(alignment: .leading, spacing: 4) { control }
            }
            .frame(minHeight: 24)
            if let detail, !detail.isEmpty { ComponentSettingText(detail, .detail) }
        }
        .desktopUIFont(.body, weight: .regular)
    }
}

struct ComponentSettingSeparator: View {
    var betweenGroups = false

    var body: some View {
        SettingsSeparator(betweenGroups: betweenGroups)
            .padding(.vertical, betweenGroups ? 0 : 1)
    }
}

struct ComponentDisclosureLabel: View {
    let title: String
    let summary: String

    init(_ title: String, summary: String) {
        self.title = title
        self.summary = summary
    }

    var body: some View {
        SettingsPairLayout(stackedSpacing: 4) {
            ComponentSettingText(title)
            ComponentSettingText(summary, .detail)
        }
    }
}

private extension EnvironmentValues {
    @Entry var componentSettingsIndented = false
}

private struct ComponentSettingsDisclosureStyle: DisclosureGroupStyle {
    var secondary = false
    var identifier: String?

    func makeBody(configuration: Configuration) -> some View {
        ComponentDisclosureBody(configuration: configuration, secondary: secondary, identifier: identifier)
    }
}

private struct ComponentDisclosureBody: View {
    let configuration: DisclosureGroupStyleConfiguration
    let secondary: Bool
    let identifier: String?
    @Environment(\.componentSettingsIndented) private var indented

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ComponentDisclosureButton(isExpanded: configuration.$isExpanded, secondary: secondary) {
                configuration.label
            }
            .accessibilityIdentifier(identifier ?? "", isEnabled: identifier != nil)
            if configuration.isExpanded {
                VStack(alignment: .leading, spacing: 8) { configuration.content }
                    .disclosureGroupStyle(ComponentSettingsDisclosureStyle())
                    .environment(\.componentSettingsIndented, true)
                    .padding(.leading, indented ? 0 : 20)
            }
        }
    }
}

/// This same control can sit alongside a separate switch. Its compact hit
/// area never extends over the adjacent switch or the row label.
struct ComponentDisclosureButton<Label: View>: View {
    @Binding private var isExpanded: Bool
    private let secondary: Bool
    private let fill: Bool
    private let label: Label

    init(title: String, isExpanded: Binding<Bool>) where Label == Text {
        self.init(isExpanded: isExpanded, secondary: true, fill: false) { Text(verbatim: title) }
    }

    fileprivate init(isExpanded: Binding<Bool>, secondary: Bool, fill: Bool = true,
                     @ViewBuilder label: () -> Label) {
        _isExpanded = isExpanded
        self.secondary = secondary
        self.fill = fill
        self.label = label()
    }

    @Environment(\.layoutDirection) private var direction
    @Environment(\.isEnabled) private var enabled
    @Environment(\.desktopPalette) private var palette
    @FocusState private var focused: Bool
    @ViewState private var hovered = false

    var body: some View {
        Button {
            isExpanded.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.forward")
                    .desktopUIFont(.callout, weight: .regular)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                label
                    .desktopUIFont(secondary ? .callout : .body, weight: .regular)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(enabled && (!secondary || focused || hovered) ? palette.link : palette.secondary.color)
            .frame(maxWidth: fill ? .infinity : nil, minHeight: 28, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovered = $0 }
        .accessibilityValue(isExpanded ? ccText("Expanded", "已展开") : ccText("Collapsed", "已收起"))
        .onKeyPress(keys: [.leftArrow, .rightArrow, .return, .space], phases: .down) { key in
            guard enabled, key.modifiers.intersection([.option, .control, .command, .shift]).isEmpty else { return .ignored }
            if key.key == .return || key.key == .space {
                isExpanded.toggle()
            } else {
                isExpanded = (key.key == .rightArrow) == (direction == .leftToRight)
            }
            return .handled
        }
    }
}
