import AidesCore
import SwiftUI

struct HomeAgentRow: View {
    enum Event {
        case source, queuedMessage, reply, expand
        case change(HomeAgentAction.Action, Date? = nil)
    }

    let item: HomeAgentItem
    let heading: String
    let source: String
    let showSource: Bool
    let showQueueLink: Bool
    let impact: String
    let primary: Bool
    let replying: Bool
    let expanded: Bool
    let event: (Event) -> Void
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var type
    private var metrics: ChatReadingMetrics { ChatReadingMetrics(type) }

    var body: some View {
        VStack(alignment: .leading, spacing: primary ? 12 : 8) {
            VStack(alignment: .leading, spacing: primary ? 8 : 4) {
                Text(verbatim: heading)
                    .font(.system(size: primary ? metrics.headingSize(level: 1) : metrics.bodySize, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if primary || expanded || showQueueLink || (item.kind == .waiting && item.interrupted == true) {
                    Text(verbatim: impact)
                        .desktopContentFont()
                        .lineSpacing(ChatReadingMetrics.extraLineSpacing(font: .systemFont(ofSize: metrics.bodySize),
                                                                        target: metrics.bodyLineHeight))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(item.isRead ? L10n.text("Read, still pending") : L10n.text("Unread"))
            .help(item.isRead ? L10n.text("Read, still pending") : L10n.text("Unread"))

            if showQueueLink {
                Button { event(.queuedMessage) } label: {
                    Label(L10n.text("View queued message"), systemImage: "arrow.up.right")
                        .multilineTextAlignment(.leading)
                }
                .desktopLink()
                .desktopUIFont(.body)
                .accessibilityValue(source)
                .accessibilityIdentifier("home-agent-queued")
            }
            if primary || expanded || item.snoozedUntil != nil {
                sourceLine
            }
            if expanded { evidence }
            if let until = item.snoozedUntil {
                SettingsActions {
                    Text(L10n.text("Checking again at \(HomeAgentCopy.date(until))"))
                    Button(L10n.text("Show now")) { event(.change(.resume)) }
                        .accessibilityIdentifier("home-agent-resume-item")
                }
            } else {
                actions
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home-agent-item")
    }

    private var sourceLine: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                if showSource || !item.isRead { sourceLabel.fixedSize() }
                metadata.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 4) {
                if showSource || !item.isRead { sourceLabel }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { metadata.fixedSize(horizontal: true, vertical: false) }
                    VStack(alignment: .leading, spacing: 4) { metadata }
                }
            }
        }
        .desktopUIFont(.callout)
        .foregroundStyle(palette.secondary.color)
    }

    private var sourceLabel: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if !item.isRead {
                Image(systemName: "circle.fill")
                    .font(.system(size: min(11, type.uiSize * 0.58)))
                    .foregroundStyle(palette.link)
                    .help(L10n.text("Unread"))
                    .accessibilityHidden(true)
            }
            if showSource { Text(verbatim: source).fixedSize(horizontal: false, vertical: true) }
        }
    }

    static func compactDeadline(for item: HomeAgentItem) -> String? {
        guard let expires = item.expiresAt else { return nil }
        let date = HomeAgentCopy.date(expires)
        if item.kind == .meeting || item.kind == .approval { return L10n.text("Reminder ends \(date)") }
        return L10n.text("Expires \(date)")
    }

    @ViewBuilder private var metadata: some View {
        let deadlineInSummary = (primary || expanded) && (item.kind == .meeting || item.kind == .approval)
        if !deadlineInSummary, let deadline = Self.compactDeadline(for: item) {
            Text(verbatim: deadline).fixedSize(horizontal: false, vertical: true)
        }
        if !expanded, item.snoozedUntil == nil, let end = item.followUntil {
            Text(L10n.text("Following changes until \(HomeAgentCopy.when(end))"))
                .fixedSize(horizontal: false, vertical: true)
        }
        if item.snoozedUntil == nil {
            Button(expanded ? L10n.text("Hide details") : L10n.text("Why now?")) { event(.expand) }
                .desktopLink()
                .accessibilityValue(source)
                .accessibilityIdentifier("home-agent-why")
        }
    }

    private var evidence: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: item.explanation)
            ForEach(Array(item.sourceNames.enumerated()), id: \.offset) { _, name in
                Label { Text(verbatim: name) } icon: { Image(systemName: "arrow.turn.down.right") }
            }
            if let end = item.followUntil {
                Text(L10n.text("Following changes until \(HomeAgentCopy.date(end))"))
            }
        }
        .desktopUIFont(.body)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .padding(.leading, 12)
        .overlay(alignment: .leading) { palette.edge.color.frame(width: 2) }
    }

    @ViewBuilder private var primaryAction: some View {
        if let label = item.nextStep {
            Button(label) { event(.source) }
                .accessibilityValue(source)
                .accessibilityIdentifier("home-agent-open")
        }
    }

    private var actions: some View {
        HomeActionLayout {
            if !primary && !expanded {
                if showSource || !item.isRead {
                    sourceLabel.desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                }
                metadata.desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
            }
            if primary {
                primaryAction.buttonStyle(.desktopFlatProminent)
            } else {
                primaryAction.desktopLink()
            }
            if !replying {
                Button(L10n.text("Ask about this")) { event(.reply) }
                    .desktopLink()
                    .accessibilityValue(source)
                    .accessibilityIdentifier("home-agent-reply")
            }
            let choices = Self.snoozeDates(for: item, now: .now)
            if !choices.isEmpty {
                DesktopActionMenu(L10n.text("Later")) {
                    ForEach(choices.indices, id: \.self) { index in
                        HomeSnoozeChoice(item: item, index: index) { event(.change(.snooze, $0)) }
                    }
                }
                .accessibilityValue(source)
                .accessibilityIdentifier("home-agent-later")
            }
            DesktopActionMenu(iconOnly: true) {
                if !item.isRead {
                    Button(L10n.text("Mark as read")) { event(.change(.read)) }
                }
                if item.followUntil != nil {
                    Button(L10n.text("Stop following")) { event(.change(.unfollow)) }
                } else {
                    Button(L10n.text("Follow changes for one day")) { event(.change(.follow, .now.addingTimeInterval(86400))) }
                }
                Button(L10n.text("Ignore this update")) { event(.change(.dismiss)) }
            } label: {
                Label(L10n.text("More actions"), systemImage: "ellipsis")
            }
            .accessibilityLabel(L10n.text("More actions"))
            .accessibilityValue(source)
            .help(L10n.text("More actions"))
            .accessibilityIdentifier("home-agent-more")
        }
        .desktopUIFont(.body)
        // AppKit owns the menu key loop. Leave room for the reading edge and
        // the slightly taller ellipsis button when the row wraps.
        .environment(\.actionMenuFocusInset, 30)
    }

    /// Never offer a reminder after the last known opportunity to act.
    static func snoozeDates(for item: HomeAgentItem, now: Date) -> [Date] {
        let deadline = min(item.expiresAt ?? .distantFuture, item.eventDate ?? .distantFuture)
        return [1, 2, 15, 60, 240].map { now.addingTimeInterval(Double($0 * 60)) }.filter { $0 < deadline }
    }
}

/// The native popup mounts these rows only when opened. Calculate dates
/// here, even if the user spent several minutes reading the page first.
/// Closed menus and the rest of Home do not run a periodic timer.
private struct HomeSnoozeChoice: View {
    let item: HomeAgentItem
    let index: Int
    let choose: (Date) -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { context in
            let available = HomeAgentRow.snoozeDates(for: item, now: context.date)
            if available.indices.contains(index) {
                let date = available[index]
                Button(date.formatted(.dateTime.month().day().hour().minute().timeZone().locale(L10n.locale))) {
                    choose(date)
                }
            } else if index == 0 {
                Text(L10n.text("Too close to the deadline to snooze.")).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Keep each command mounted as the window changes width. A menu or keyboard
/// focus must survive a line wrap.
private struct HomeActionLayout: Layout {
    private func layout(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var height: CGFloat = 0
        return subviews.map { control in
            let size = control.sizeThatFits(.init(width: min(control.sizeThatFits(.unspecified).width, width), height: nil))
            let h = max(32, size.height)
            if x > 0 && x + size.width > width {
                x = 0
                y += height + 4
                height = 0
            }
            let rect = CGRect(x: x, y: y + (h - size.height) / 2, width: size.width, height: size.height)
            x += size.width + 14
            height = max(height, h)
            return rect
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = layout(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, layout(subviews, width: proposal.width ?? bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .init(frame.size))
        }
    }
}
