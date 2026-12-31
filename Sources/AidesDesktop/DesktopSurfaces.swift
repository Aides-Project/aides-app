import AppKit
import SwiftUI

enum DesktopSurface {
    static let pageInset: CGFloat = 24
    static let modalRadius: CGFloat = 17
    static let rowRadius: CGFloat = 8
    static let formWidth: CGFloat = 720

    // Defaults for standalone rendering without a SwiftUI environment.
    // Live views use the corresponding desktopPalette role.
    static func sidebar(in scheme: ColorScheme) -> Color {
        DesktopTheme.sunlitIsle.palette(dark: scheme == .dark).sidebar.color
    }

    static func chat(in scheme: ColorScheme) -> Color {
        DesktopTheme.sunlitIsle.palette(dark: scheme == .dark).chat.color
    }

    static func content(in scheme: ColorScheme) -> Color {
        DesktopTheme.sunlitIsle.palette(dark: scheme == .dark).surface.color
    }

    static func modalBackdrop(in scheme: ColorScheme) -> Color {
        .gray.opacity(scheme == .dark ? 0.27 : 0.24)
    }
}

struct DesktopButtonStyle: ButtonStyle {
    @Environment(\.desktopPalette) private var palette
    @Environment(\.appearsActive) private var active
    @Environment(\.desktopTypography) private var typography
    @Environment(\.keyboardShortcut) private var shortcut
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled

    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var hovered = false
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        let compact = controlSize == .mini || controlSize == .small
        let pair = palette.action(hovered: active && hovered, pressed: configuration.isPressed, enabled: isEnabled,
                                  prominent: prominent, destructive: configuration.role == .destructive,
                                  isDefault: active && shortcut == .defaultAction)
        let outline = RoundedRectangle(cornerRadius: compact ? 6 : 7, style: .continuous)
        configuration.label
            .foregroundStyle(pair.foreground)
            .padding(.horizontal, compact ? 8 : 11)
            .frame(minHeight: typography.controlHeight(compact ? 24 : 28))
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
    @Environment(\.desktopPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale

    func body(content: Content) -> some View {
        let outline = RoundedRectangle(cornerRadius: DesktopSurface.modalRadius, style: .continuous)
        content
            .buttonStyle(.desktopFlat)
            .background {
                if let material, !reduceTransparency, !palette.increased {
                    Rectangle().fill(material).overlay(palette.surface.color.opacity(0.8))
                } else {
                    Rectangle().fill(palette.surface.color)
                }
            }
            .clipShape(outline)
            .overlay {
                outline.strokeBorder(palette.edge.color,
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
    @Environment(\.appearsActive) private var active
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @ViewState private var hovered = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let side = typography.controlHeight(32)
        let shape = RoundedRectangle(cornerRadius: DesktopSurface.rowRadius, style: .continuous)
        configuration.label
            .foregroundStyle(enabled ? palette.glyph.color : palette.action(enabled: false).foreground)
            .frame(width: side, height: side)
            .background(enabled && configuration.isPressed ? palette.selection.background :
                        enabled && active && hovered ? palette.hover.background : .clear, in: shape)
            .overlay {
                if contrast == .increased, enabled, active, hovered {
                    shape.strokeBorder(palette.focus).allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

/// A single material spans the rail and list. AppKit handles activation,
/// screen changes and live resize without a SwiftUI notification observer.
private struct DesktopNavigationMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

struct DesktopNavigationBackground: View {
    let expanded: Bool
    let reduceTransparency: Bool
    let palette: DesktopPalette

    var body: some View {
        Group {
            if !expanded {
                palette.surface.color
            } else if reduceTransparency || palette.increased {
                palette.sidebar.color
            } else {
                DesktopNavigationMaterial()
                    .overlay {
                        if !palette.dark { Color.white.opacity(0.63) }
                    }
                    .transition(.identity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct DesktopLinkStyle: ButtonStyle {
    @Environment(\.desktopPalette) private var palette

    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(enabled ? palette.link : palette.action(enabled: false).foreground)
            .underline(enabled && (hovered || configuration.isPressed))
            .contentShape(.rect)
            .onHover { hovered = $0 }
    }
}

extension View {
    func desktopLink() -> some View { buttonStyle(DesktopLinkStyle()) }
}
