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

    static var selection: Color { Color.accentColor.opacity(0.25) }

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

    static func accentLabel(in scheme: ColorScheme) -> Color {
        var accent: NSColor?
        let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        appearance?.performAsCurrentDrawingAppearance {
            accent = NSColor.controlAccentColor.usingColorSpace(.sRGB)
        }
        guard let accent else { return .white }
        func linear(_ component: CGFloat) -> CGFloat {
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        let luminance = linear(accent.redComponent) * 0.2126
            + linear(accent.greenComponent) * 0.7152
            + linear(accent.blueComponent) * 0.0722
        return luminance > 0.179 ? .black : .white
    }
}

struct DesktopButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled

    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var hovered = false
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        let compact = controlSize == .mini || controlSize == .small
        let accent: Color = configuration.role == .destructive ? .red : .accentColor
        let fill: Color = prominent && isEnabled ? accent : .primary
        let foreground: Color = if !isEnabled {
            .secondary
        } else if prominent {
            configuration.role == .destructive ? .white : DesktopSurface.accentLabel(in: colorScheme)
        } else {
            configuration.role == .destructive ? .red : .primary
        }

        let outline = RoundedRectangle(cornerRadius: compact ? 6 : 7, style: .continuous)
        let intensity: Double = !isEnabled ? 0.04 : (hovered ? 0.125 : 0.075)
        configuration.label
            .foregroundStyle(foreground)
            .padding(.horizontal, compact ? 8 : 11)
            .frame(minHeight: compact ? 24 : 28)
            .background(fill.opacity(prominent && isEnabled ? 1 : intensity), in: outline)
            .overlay {
                outline.fill(.black.opacity(configuration.isPressed ? 0.12 : 0))
                    .overlay(outline.strokeBorder(.primary.opacity(contrast == .increased ? 0.5 : 0)))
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
    @ViewState private var hovered = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesktopSurface.rowRadius, style: .continuous)
        configuration.label
            .foregroundStyle(enabled ? Color.primary : Color.secondary)
            .frame(width: 32, height: 32)
            .background(.primary.opacity(configuration.isPressed ? 0.16 : (hovered && enabled ? 0.085 : 0)), in: shape)
            .overlay { shape.strokeBorder(.primary.opacity(contrast == .increased && hovered ? 0.6 : 0)).allowsHitTesting(false) }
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
