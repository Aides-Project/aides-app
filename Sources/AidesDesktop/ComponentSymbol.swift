import AidesCore
import AppKit
import SwiftUI

extension ComponentJSON {
    /// A catalog entry is flat. An installed component exposes the package
    /// manifest separately. Never infer an icon from an installation's name.
    var componentSymbol: String {
        ComponentSymbol.resolve((self["manifest"] ?? self).text("icon"))
    }
}

struct ComponentSymbol: View {
    nonisolated static let fallback = "shippingbox"
    nonisolated static func resolve(_ symbol: String?) -> String {
        guard let value = symbol?.trimmed, !value.isEmpty, value.utf8.count <= 128,
              NSImage(systemSymbolName: value, accessibilityDescription: nil) != nil
        else { return fallback }
        return value
    }

    let name: String
    let size: CGFloat

    init(_ name: String, size: CGFloat) {
        self.name = name
        self.size = size
    }

    var body: some View {
        Image(systemName: name)
            .symbolRenderingMode(.monochrome)
            .font(.system(size: size, weight: .regular))
            .foregroundStyle(.primary)
            .accessibilityHidden(true)
    }
}

struct ComponentSectionHeader: View {
    let item: ComponentJSON
    let title: String

    var body: some View {
        HStack(spacing: 7) {
            InstalledComponentIcon(item: item, size: 16)
            DesktopSectionHeader(title)
        }
    }
}
