import SwiftUI

/// An explicit label stays with the complete value when a widget or a
/// narrow window cannot fit both on the same line.
struct NativePanelFact: View {
    let name: String
    let value: String

    init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }

    var body: some View {
        if !value.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) { parts }.fixedSize()
                VStack(alignment: .leading, spacing: 2) { parts }
            }
            .fixedSize(horizontal: false, vertical: true)
            .desktopUIFont(.callout)
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private var parts: some View {
        Text(verbatim: name).foregroundStyle(DesktopSecondary())
        Text(verbatim: value)
    }
}

struct NativePanelActions<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { content() }.fixedSize()
            VStack(alignment: .leading, spacing: 6) { content() }
        }.buttonStyle(.desktopFlat)
    }
}
