import AidesCore
import SwiftUI

/// The gallery, developer preview and live dashboard all propose the outer
/// dimensions from WidgetGridGeometry. Only their containers own interaction.
struct WidgetFace<Controls: View>: View {
    let model: WidgetFaceModel
    @Environment(\.desktopPalette) private var palette

    private let reservesBadge: Bool
    private let controls: Controls?
    private let open: (() -> Void)?

    /// Both previews use this initializer, with no actions or child controls.
    init(model: WidgetFaceModel, reservesBadge: Bool = false) where Controls == EmptyView {
        self.model = model
        self.reservesBadge = reservesBadge
        controls = nil
        open = nil
    }

    init(model: WidgetFaceModel, open: (() -> Void)?) where Controls == EmptyView {
        self.model = model
        self.open = open
        controls = nil
        reservesBadge = false
    }

    /// Access and navigation remain in the live panel. Controls are siblings
    /// of the static data label so assistive technologies can reach each one.
    init(model: WidgetFaceModel, open: (() -> Void)? = nil, @ViewBuilder controls: () -> Controls) {
        self.model = model
        self.open = open
        self.controls = controls()
        reservesBadge = false
    }

    var body: some View {
        if controls == nil && open == nil {
            face
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: model.accessibilityLabel))
                .accessibilityAddTraits(.isStaticText)
                .accessibilityValue(Text(verbatim: ""))
        } else {
            face.accessibilityElement(children: .contain)
        }
    }

    private var heading: some View {
        Text(verbatim: model.title)
            .desktopUIFont(.headline)
            .lineLimit(model.size == .large ? 2 : 1).truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var tools: some View {
        if let controls {
            controls
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .fixedSize()
        }
    }

    private var face: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let open {
                    Button(action: open) {
                        HStack(spacing: 3) {
                            heading
                            Image(systemName: "chevron.forward").desktopUIFont(.caption).accessibilityHidden(true)
                        }
                        .foregroundStyle(palette.link)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.text("Open view"))
                    .accessibilityHint(L10n.text("Open view"))
                } else {
                    heading
                }
                if model.size != .small { tools }
            }
            .padding(.trailing, reservesBadge ? 28 : 0)
            .frame(minHeight: 24)
            .layoutPriority(1)
            WidgetFaceContent(model: model)
            if model.size == .small, controls != nil {
                HStack(spacing: 6) { tools }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .multilineTextAlignment(.leading)
        .foregroundStyle(palette.text.color)
        .padding(14)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.shade.color)
        .clipShape(.rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14).strokeBorder(palette.edge.color)
                .allowsHitTesting(false)
        }
    }
}

/// A separately gated native panel can retain its own heading and controls.
struct WidgetFaceContent: View {
    let model: WidgetFaceModel
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let message = model.message {
                status(message)
                    .foregroundStyle(statusColor)
                    .layoutPriority(1)
            }
            if let first = model.rows.first {
                ViewThatFits(in: .vertical) {
                    if !model.trend.isEmpty {
                        if model.size == .medium {
                            // Give the series its own column, so a larger text
                            // preference never squeezes the chart under a label.
                            HStack(spacing: 16) {
                                listing(detailed: false)
                                trend.frame(maxWidth: 100)
                            }
                        } else {
                            summary(first, chart: true)
                        }
                    }
                    if model.rows.count > 1 {
                        if model.size == .large { listing(detailed: true) }
                        listing(detailed: false)
                    }
                    summary(first, chart: false)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: first.value).desktopUIFont(.title3, weight: .semibold, monospacedDigit: true)
                            .foregroundStyle(palette.link).lineLimit(2).truncationMode(.middle)
                            .layoutPriority(1)
                        Text(verbatim: first.title).desktopUIFont(.body).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .multilineTextAlignment(.leading)
        .foregroundStyle(palette.text.color)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .leading)
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: model.accessibilityLabel))
        .accessibilityAddTraits(.isStaticText)
        .accessibilityValue(Text(verbatim: ""))
    }

    private func status(_ message: String) -> some View {
        Label {
            if let caption = model.statusCaption {
                // Measure in the actual column, including a live panel's controls
                // and the user's type size. Never show a clipped instruction.
                ViewThatFits(in: .vertical) {
                    Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
                    if let first = model.firstStatusSentence {
                        Text(verbatim: first).fixedSize(horizontal: false, vertical: true)
                            .help(Text(verbatim: message))
                    }
                    Text(verbatim: caption).help(Text(verbatim: message))
                }
                .desktopUIFont(.body)
            } else {
                // In a populated card the notice shares space with readings.
                Text(verbatim: message).desktopUIFont(.callout).lineLimit(2)
                    .help(Text(verbatim: message))
            }
        } icon: {
            if let statusIcon { Image(systemName: statusIcon) }
        }
        .labelStyle(.titleAndIcon)
    }

    private var statusIcon: String? {
        switch model.state {
        case .normal, .error: "exclamationmark.triangle"
        case .denied: "lock"
        case .empty: "tray"
        case .offline: "wifi.slash"
        case .setup: nil
        case .expired: "clock.badge.exclamationmark"
        case .loading: "hourglass"
        }
    }

    private var statusColor: Color {
        switch model.state {
        case .normal, .error, .expired: palette.warning
        default: palette.secondary.color
        }
    }

    private func summary(_ first: WidgetFaceRow, chart: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            value(first.value)
                .foregroundStyle(palette.link)
                .layoutPriority(2)
            Text(verbatim: first.title).desktopUIFont(.headline)
                .lineLimit(model.size == .large ? 3 : 2).layoutPriority(1)
            if let detail = first.detail {
                Text(verbatim: detail).desktopUIFont(.callout)
                    .foregroundStyle(DesktopSecondary()).lineLimit(model.size == .large ? 3 : 1)
            }
            if chart {
                trend
                if model.size == .large { supportingRows(detailed: false) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var trend: some View {
        WidgetFaceTrend(values: model.trend)
            .stroke(palette.focus, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            .frame(height: model.size == .large ? 72 : 42)
            .padding(.horizontal, 2)
            .accessibilityHidden(true)
    }

    /// Pick a readable type role for the actual width. Long figures wrap
    /// before any secondary detail takes space. Never scale the entire face.
    private func value(_ text: String) -> some View {
        ViewThatFits(in: .horizontal) {
            Text(verbatim: text).desktopUIFont(.largeTitle, weight: .semibold, monospacedDigit: true)
                .fixedSize(horizontal: true, vertical: true)
            Text(verbatim: text).desktopUIFont(.title2, weight: .semibold, monospacedDigit: true)
                .fixedSize(horizontal: true, vertical: true)
            Text(verbatim: text).desktopUIFont(.title3, weight: .semibold, monospacedDigit: true)
                .lineLimit(2).truncationMode(.middle)
        }
    }

    private func listing(detailed: Bool) -> some View {
        VStack(alignment: .leading, spacing: detailed ? 10 : 6) {
            if let first = model.rows.first {
                if detailed {
                    summary(first, chart: false)
                } else {
                    pair(first, primary: true)
                }
                supportingRows(detailed: detailed)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func supportingRows(detailed: Bool) -> some View {
        ForEach(model.rows.indices.dropFirst(), id: \.self) { index in
            Rectangle().fill(palette.edge.color).frame(height: 1)
            let row = model.rows[index]
            VStack(alignment: .leading, spacing: 2) {
                pair(row, primary: false)
                if detailed, let detail = row.detail {
                    Text(verbatim: detail).desktopUIFont(.callout)
                        .foregroundStyle(DesktopSecondary()).lineLimit(1)
                }
            }
        }
    }

    private func pair(_ row: WidgetFaceRow, primary: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: row.title).desktopUIFont(primary ? .headline : .body)
                .lineLimit(2).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: row.value)
                .desktopUIFont(primary ? .title3 : .body, weight: .semibold, monospacedDigit: true)
                .foregroundStyle(primary ? palette.link : palette.text.color)
                .multilineTextAlignment(.trailing)
                .lineLimit(2).truncationMode(.middle).layoutPriority(1)
        }
    }
}

/// Normalize before subtracting to keep even extreme finite ranges bounded.
struct WidgetFaceTrend: Shape {
    let values: [Double]

    func path(in rect: CGRect) -> Path {
        guard values.count > 1, let low = values.min(), let high = values.max(),
              low.isFinite, high.isFinite, values.allSatisfy(\.isFinite) else { return Path() }
        let scale = max(abs(low), abs(high), Double.leastNormalMagnitude)
        let span = high / scale - low / scale
        var line = Path()
        for (index, value) in values.enumerated() {
            let y = span > 0 ? (high / scale - value / scale) / span : 0.5
            let x = CGFloat(index) / CGFloat(values.count - 1)
            let point = CGPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * CGFloat(y))
            if index == 0 { line.move(to: point) } else { line.addLine(to: point) }
        }
        return line
    }
}
