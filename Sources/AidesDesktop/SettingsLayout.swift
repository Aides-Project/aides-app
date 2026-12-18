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

struct SettingsField<Control: View>: View {
    let title: String
    @ViewBuilder var control: () -> Control

    init(_ title: String, @ViewBuilder control: @escaping () -> Control) {
        self.title = title
        self.control = control
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .desktopUIFont(.callout, weight: .medium)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            control()
                .accessibilityLabel(title)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct SettingsDetail: View {
    let title: String
    let value: String

    init(_ title: String, value: String) {
        self.title = title
        self.value = value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .desktopUIFont(.callout, weight: .medium)
            Text(value)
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
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8, content: actions)
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: alignment, spacing: 8, content: actions)
        }
        .frame(maxWidth: .infinity, alignment: alignment == .trailing ? .trailing : .leading)
    }
}

struct SettingsDraftKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}
