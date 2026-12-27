import AidesCore
import SwiftUI

/// The add control stays visible and clickable without hover. Reserve its
/// full width so the material transition never obscures a component name.
struct AreaComponentCard: View {
    enum Kind { case add, added }
    let name: String
    let detail: String
    let icon: String
    let kind: Kind
    let invalid: Bool
    var package: ComponentJSON?
    var focusID = "card"
    var selection: FocusState<String?>.Binding?
    var action: () -> Void
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovering = false
    #if DEBUG
    var previewInteraction: Interaction?
    var previewProgress: Double?
    var previewReduced = false
    enum Interaction { case hover, focus }
    #endif
    @FocusState private var localSelection: String?
    private var focus: FocusState<String?>.Binding { selection ?? $localSelection }
    private var canChange: Bool { kind == .add && !invalid }
    private var focusRing: Bool {
        #if DEBUG
        if previewInteraction == .focus { return true }
        #endif
        return focus.wrappedValue == focusID
    }
    private var active: Bool {
        #if DEBUG
        if previewInteraction == .hover && canChange && enabled { return true }
        #endif
        return canChange && enabled && (hovering || focusRing)
    }

    private var opaqueMaterial: Bool {
        #if DEBUG
        if previewReduced { return true }
        #endif
        return reduceTransparency
    }

    private var reveal: Double {
        #if DEBUG
        if let previewProgress { return previewProgress }
        #endif
        return active ? 1 : 0
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let background = palette.surface.mix(palette.text, 0.06).color
        HStack(spacing: 12) {
            if let package {
                InstalledComponentIcon(item: package, size: 31, kind: "color")
            } else {
                ComponentSymbol(icon, size: 26).frame(width: 31)
            }
            labels.mask { fade(.sharp) }
                .overlay { labels.blur(radius: 2.4).mask { fade(.blur) }.accessibilityHidden(true).allowsHitTesting(false) }
                .overlay(alignment: .trailing) {
                    if canChange {
                        Group {
                            if opaqueMaterial { background }
                            else { Rectangle().fill(.regularMaterial) }
                        }
                        .frame(width: 76)
                        .mask { fade(.surface) }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .trailing) {
                    if canChange {
                        Button(action: action) {
                            Image(systemName: "plus")
                                .desktopUIFont(.title3, weight: .medium)
                                .frame(width: 32, height: 32)
                                .background(active ? palette.selection.background : palette.hover.background, in: .circle)
                                .foregroundStyle(active ? palette.selection.foreground : palette.link)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .focusable().focusEffectDisabled()
                        .focused(focus, equals: focusID)
                        .onKeyPress(keys: [.return, .space], phases: .down) { _ in
                            guard enabled, focus.wrappedValue == focusID else { return .ignored }
                            action()
                            return .handled
                        }
                        .accessibilityLabel(L10n.text("Add \(name) to this Area"))
                        .accessibilityHint(detail)
                    }
                }
        }
        .frame(minHeight: 3.9 * typography.uiSize + 12)
        .padding(14)
        .background(background, in: shape)
        .overlay {
            shape.strokeBorder(focusRing ? palette.focus : palette.text.color.opacity(palette.increased ? 0.55 : 0.10),
                               lineWidth: focusRing || palette.increased ? 1.5 : 1).allowsHitTesting(false)
        }
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: active)
        .help(name + "\n" + detail)
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(verbatim: name).desktopUIFont(.body, weight: .semibold).fixedSize(horizontal: false, vertical: true)
                if kind == .added {
                    Label(L10n.text("Added"), systemImage: "checkmark")
                        .desktopUIFont(.caption, weight: .medium).foregroundStyle(palette.link)
                        .fixedSize()
                }
            }
            Text(verbatim: detail).desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).lineLimit(2)
        }
        .padding(.trailing, canChange ? 42 : 0)
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
        .accessibilityHidden(canChange)
    }

    private enum Layer { case sharp, blur, surface }

    private func fade(_ layer: Layer) -> some View {
        // The last 32 pt contain the button. Leave a 10 pt clear strip
        // between its leading edge and the last visible glyph.
        let colors: [Color] = switch layer {
        case .sharp: [.white, .white, .white.opacity(1 - 0.75 * reveal), .white.opacity(1 - reveal), .white.opacity(1 - reveal)]
        case .blur: [.clear, .clear, .white.opacity(0.65 * reveal), .clear, .clear]
        case .surface: [.clear, .clear, .white.opacity(0.12 * reveal), .white.opacity(reveal), .white.opacity(reveal)]
        }
        return GeometryReader { box in
            let w = max(1, box.size.width)
            let locations = [0, max(0, 1 - 76 / w), max(0, 1 - 58 / w), max(0, 1 - 42 / w), 1]
            LinearGradient(stops: zip(colors, locations).map { .init(color: $0, location: $1) },
                           startPoint: .leading, endPoint: .trailing)

        }
    }
}
