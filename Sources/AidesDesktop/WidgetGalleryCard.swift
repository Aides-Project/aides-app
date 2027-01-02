import AidesCore
import SwiftUI

/// Fit a complete row when the samples remain legible. Otherwise wrap at size
/// boundaries, never by scaling a rendered face or clipping a two-cell sample.
struct WidgetGalleryMetrics {
    let geometry: WidgetGridGeometry
    let width: CGFloat
    let inset: CGFloat
    let scrollsHorizontally: Bool

    init(width viewport: CGFloat, scale: CGFloat, font: CGFloat, inset usualInset: CGFloat = 0) {
        // Give the preview row the space between the text margins before
        // enabling horizontal scrolling. Keep the actual tile size intact.
        inset = min(usualInset, max(3, (viewport - 384) / 2))
        let width = viewport - 2 * inset
        let smallest: CGFloat = font <= 15 ? 150 : 184
        let cell = (width - 4 * 16) / 5
        let edge = cell >= smallest ? min(184, cell) : 184
        geometry = WidgetGridGeometry(width: 2 * edge + 16, scale: scale, minimumCell: smallest)
        self.width = max(width, geometry.size(for: .large).width)
        scrollsHorizontally = self.width > width
    }

    func rows(_ sizes: [WidgetGridSize]) -> [[WidgetGridSize]] {
        var result = [[WidgetGridSize]]()
        var x: CGFloat = 0
        for size in sizes {
            let w = geometry.size(for: size).width
            if result.isEmpty || x + w > width {
                result.append([])
                x = 0
            }
            result[result.count - 1].append(size)
            x += w + geometry.gap
        }
        return result
    }
}

/// The sample subtree has no reference to a client or binding. Its inputs
/// include the package generation, template and resolved language, so a queue
/// update or hover need not re-parse localization tables or the presentation.
struct WidgetGallerySample: View, Equatable {
    let generation: String
    let title: String
    let size: WidgetGridSize
    let component: String
    let entry: String
    let template: ComponentJSON?
    let preferences: [String]
    let tables: [String: ComponentJSON]

    var copy: ComponentCopy { ComponentCopy(tables: tables, preferences: preferences) }

    var body: some View {
        WidgetFace(model: .sample(title: title, size: size, component: component, entry: entry,
                                  template: template, copy: copy), reservesBadge: true)
    }
}

struct WidgetGalleryCard: View {
    enum Kind: Equatable {
        case add, configure, choose, added, pending, unavailable, preview

        var interactive: Bool {
            switch self {
            case .add, .configure, .choose: true
            default: false
            }
        }

        var glyph: String {
            switch self {
            case .add: "plus"
            case .configure: "gearshape"
            case .choose: "list.bullet"
            case .added: "checkmark"
            case .pending: "clock"
            case .unavailable: "exclamationmark.triangle"
            case .preview: "eye"
            }
        }
    }

    let sample: WidgetGallerySample
    let geometry: WidgetGridGeometry
    let target: String
    let kind: Kind
    let status: String
    let identifier: String
    let action: () -> Void
    @Environment(\.desktopPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var active
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovered = false
    @FocusState private var focused: Bool
    @AccessibilityFocusState private var reader: Bool

    static func specification(_ size: WidgetGridSize, language: AppLanguage = DesktopLocalization.shared.language) -> String {
        let title = switch size {
        case .small: L10n.text("Small", id: "widgetGalleryCard.small", language: language)
        case .medium: L10n.text("Medium", id: "widgetGalleryCard.medium", language: language)
        case .large: L10n.text("Large", id: "widgetGalleryCard.large", language: language)
        }
        let dimensions = "\(size.columns) × \(size.rows)"
        return title + " " + (language.layoutDirection == .rightToLeft ? "\u{2066}\(dimensions)\u{2069}" : dimensions)
    }

    private var highlighted: Bool { enabled && active && (focused || reader || hovered) }

    private func activate() {
        if enabled && kind.interactive { action() }
    }

    var body: some View {
        let frame = geometry.size(for: sample.size)
        let size = Self.specification(sample.size)
        let summary = [sample.title, size, status, target].joined(separator: "\n")
        Button(action: activate) {
            VStack(spacing: 6) {
                sample.equatable()
                    .frame(width: frame.width, height: frame.height)
                    .overlay {
                        if active && (focused || reader) {
                            RoundedRectangle(cornerRadius: 14).strokeBorder(palette.focus, lineWidth: 2)
                        }
                    }
                    .overlay(alignment: .topTrailing) { badge }
                    // The badge follows the preview's reserved edge, even
                    // when the component falls back to a different script.
                    .environment(\.layoutDirection, sample.copy.direction)
                    .allowsHitTesting(false)
                Text(verbatim: size).desktopUIFont(.callout, weight: .medium)
                    .foregroundStyle(palette.text.color)
                Text(verbatim: status).desktopUIFont(.callout)
                    .foregroundStyle(kind.interactive || kind == .added ? palette.link : palette.secondary.color)
                    .multilineTextAlignment(.center)
                    .lineLimit(2, reservesSpace: true)
            }
            .frame(width: frame.width)
            .contentShape(.rect)
        }
        .buttonStyle(SampleButtonStyle())
        .focusable(kind.interactive && enabled)
        .focusEffectDisabled()
        .focused($focused)
        .accessibilityFocused($reader)
        .onKeyPress(keys: [.return, .space], phases: .down) { key in
            guard focused, active, enabled, kind.interactive, key.modifiers.isEmpty else { return .ignored }
            activate()
            return .handled
        }
        .onHover { hovered = $0 }
        .onChange(of: active) { if !active { hovered = false } }
        .help(summary)
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(Text(verbatim: [sample.title, size, target].joined(separator: "\n")))
        .accessibilityValue(Text(verbatim: status))
        .accessibilityRespondsToUserInteraction(kind.interactive && enabled)
        .disabled(!kind.interactive)
    }

    // A disabled button still presents a sample and its placement status.
    // PlainButtonStyle fades the whole preview, including the status text.
    private struct SampleButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.opacity(configuration.isPressed ? 0.9 : 1)
        }
    }

    private var badge: some View {
        let show = kind != .preview && (!kind.interactive || highlighted)
        return Image(systemName: kind.glyph)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(palette.surface.color)
            .frame(width: 28, height: 28)
            .background(kind == .unavailable ? palette.warning : palette.link, in: .circle)
            .padding(9)
            .opacity(show ? 1 : 0)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: show)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
