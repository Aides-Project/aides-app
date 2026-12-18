import AppKit
import SwiftUI

enum DesktopSurface {
    static let pageInset: CGFloat = 24
    static let modalRadius: CGFloat = 17
    static let rowRadius: CGFloat = 8
    static let formWidth: CGFloat = 720

    static func sidebar(in scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(white: 0.145) : Color(white: 0.95)
    }

    static func content(in scheme: ColorScheme) -> Color {
        switch scheme {
        case .light: .white
        case .dark: Color(red: 0.10, green: 0.10, blue: 0.11)
        @unknown default: Color(nsColor: .windowBackgroundColor)
        }
    }

    static func modalBackdrop(in scheme: ColorScheme) -> Color {
        .gray.opacity(scheme == .dark ? 0.27 : 0.24)
    }
}

struct DesktopButtonStyle: ButtonStyle {
    @Environment(\.desktopPalette) private var palette
    @Environment(\.keyboardShortcut) private var shortcut
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled

    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var hovered = false
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        let compact = controlSize == .mini || controlSize == .small
        let pair = palette.action(hovered: hovered, pressed: configuration.isPressed, enabled: isEnabled,
                                  prominent: prominent, destructive: configuration.role == .destructive,
                                  isDefault: shortcut == .defaultAction)
        let outline = RoundedRectangle(cornerRadius: compact ? 6 : 7, style: .continuous)
        configuration.label
            .foregroundStyle(pair.foreground)
            .padding(.horizontal, compact ? 8 : 11)
            .frame(minHeight: compact ? 24 : 28)
            .background(pair.background, in: outline)
            .overlay {
                outline.strokeBorder(pair.foreground.opacity(contrast == .increased ? 0.7 : 0))
                    .allowsHitTesting(false)
            }
            .contentShape(outline)
            .onHover { hovered = $0 }
    }
}

extension ButtonStyle where Self == DesktopButtonStyle {
    static var desktopFlat: Self { .init(prominent: false) }
    static var desktopFlatProminent: Self { .init(prominent: true) }
}

/// Paint the complete split surface first. Only the outside perimeter is rounded.
/// Materials and opaque fills use the same mask as the inset stroke.
private struct ModalSurface: ViewModifier {
    let scheme: ColorScheme
    let material: Material?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale

    func body(content: Content) -> some View {
        let outline = RoundedRectangle(cornerRadius: DesktopSurface.modalRadius, style: .continuous)
        content
            .background {
                if let material, !reduceTransparency {
                    Rectangle().fill(material)
                } else {
                    Rectangle().fill(DesktopSurface.content(in: scheme))
                }
            }
            .clipShape(outline)
            .overlay {
                outline.strokeBorder(.primary.opacity(contrast == .increased ? 0.5 : 0.14),
                                     lineWidth: contrast == .increased ? 1 : 1 / scale)
                    .allowsHitTesting(false)
            }
            .compositingGroup()
            .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.18), radius: 20, y: 7)
    }
}

extension View {
    func desktopModalCard(in scheme: ColorScheme, material: Material? = nil) -> some View {
        modifier(ModalSurface(scheme: scheme, material: material))
    }
}

struct DesktopIconButtonStyle: ButtonStyle {
    @Environment(\.desktopPalette) private var palette
    @ViewState private var hovered = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesktopSurface.rowRadius, style: .continuous)
        configuration.label
            .foregroundStyle(enabled ? Color.primary : Color.secondary)
            .frame(width: 32, height: 32)
            .background(enabled && configuration.isPressed ? palette.selection.background :
                        enabled && hovered ? palette.hover.background : .clear, in: shape)
            .overlay { shape.strokeBorder(.primary.opacity(contrast == .increased && enabled && hovered ? 0.6 : 0)).allowsHitTesting(false) }
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

struct DesktopNavigationMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

private struct DesktopLinkStyle: ButtonStyle {
    @Environment(\.desktopPalette) private var palette

    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(enabled ? palette.link : Color.secondary)
            .underline(enabled && (hovered || configuration.isPressed))
            .contentShape(.rect)
            .onHover { hovered = $0 }
    }
}

extension View {
    func desktopLink() -> some View { buttonStyle(DesktopLinkStyle()) }
}
