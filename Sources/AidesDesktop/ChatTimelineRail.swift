import AidesCore
import SwiftUI

struct ChatTimelineScale: Equatable {
    let count: Int
    let height: CGFloat

    private var span: CGFloat { min(max(0, height - 16), CGFloat(max(0, count - 1)) * 11) }
    private var start: CGFloat { (height - span) / 2 }

    func position(of index: Int) -> CGFloat {
        guard count > 1 else { return height / 2 }
        return start + CGFloat(index) / CGFloat(count - 1) * span
    }

    func nearest(to y: CGFloat) -> Int {
        guard count > 1, span > 0 else { return 0 }
        return Int((fraction(at: y) * CGFloat(count - 1)).rounded())
    }

    func fraction(at y: CGFloat) -> CGFloat {
        guard span > 0 else { return 0 }
        return min(1, max(0, (y - start) / span))
    }

    func contains(_ y: CGFloat) -> Bool {
        (start - 8)...(start + span + 8) ~= y
    }

    var tickCount: Int {
        min(count, 1 + Int(span / 8))
    }

    // A single short turn has no other reading position. Keep the hit
    // area and accessibility actions so it can still be bookmarked.
    func showsTicks(canScrollTranscript: Bool, focused: Bool, bookmarked: Bool) -> Bool {
        count > 1 || canScrollTranscript || focused || bookmarked
    }

    func tick(for messageIndex: Int) -> Int {
        guard count > 1, tickCount > 1 else { return 0 }
        return Int((CGFloat(messageIndex) / CGFloat(count - 1) * CGFloat(tickCount - 1)).rounded())
    }

    func position(ofTick tick: Int) -> CGFloat {
        guard tickCount > 1 else { return height / 2 }
        return start + CGFloat(tick) / CGFloat(tickCount - 1) * span
    }
}

struct ChatTimelineViewport {
    let windowHeight: CGFloat
    let availableHeight: CGFloat
    let count: Int

    var contentHeight: CGFloat { CGFloat(max(0, count - 1)) * 11 + 16 }
    var height: CGFloat { min(contentHeight, availableHeight, windowHeight * 4 / 9) }
    var maxOffset: CGFloat { max(0, contentHeight - height) }
    var scrollContentHeight: CGFloat { height + scrollOffset(for: maxOffset) }

    func scrollOffset(for tickOffset: CGFloat) -> CGFloat {
        tickOffset * 2
    }

    func tickOffset(for scrollOffset: CGFloat) -> CGFloat {
        if scrollOffset < 0 { return scrollOffset }
        let maxScrollOffset = self.scrollOffset(for: maxOffset)
        // Keep native overscroll displacement intact even though in-range ticks move at half speed.
        if scrollOffset > maxScrollOffset { return maxOffset + scrollOffset - maxScrollOffset }
        return scrollOffset / 2
    }

    func reveal(_ y: CGFloat, from offset: CGFloat) -> CGFloat? {
        let inset: CGFloat = 8
        if y < offset + inset { return max(0, y - inset) }
        if y > offset + height - inset { return min(maxOffset, y - height + inset) }
        return nil
    }

    func pull(at y: CGFloat, offset: CGFloat) -> CGFloat {
        if y < 0, offset <= 0 { return min(12, -y * 0.23) }
        if y > height, offset >= maxOffset { return -min(12, (y - height) * 0.23) }
        return 0
    }
}

private struct ChatTimelineWindowHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var chatTimelineWindowHeight: CGFloat? {
        get { self[ChatTimelineWindowHeightKey.self] }
        set { self[ChatTimelineWindowHeightKey.self] = newValue }
    }
}

struct ChatTimelineTurns {
    let userMessages: [Message]
    private(set) var indices: [UUID: Int] = [:]
    private let userIDByMessage: [UUID: UUID]

    init(_ transcript: [Message]) {
        var userMessages: [Message] = []
        var userIDByMessage: [UUID: UUID] = [:]
        var currentUserID: UUID?
        for message in transcript {
            if message.isUser {
                if indices[message.id] == nil { indices[message.id] = userMessages.count }
                userMessages.append(message)
                currentUserID = message.id
            }
            userIDByMessage[message.id] = currentUserID
        }
        self.userMessages = userMessages
        self.userIDByMessage = userIDByMessage
    }

    func visibleUserIDs(for visibleIDs: Set<UUID>) -> Set<UUID> {
        Set(visibleIDs.compactMap { userIDByMessage[$0] })
    }
}

struct ChatTimelineRail: View {
    @Environment(\.desktopPalette) private var palette
    static let gutter: CGFloat = 39

    let messages: [Message]
    let visibleIDs: Set<UUID>
    let canScrollTranscript: Bool
    let bookmarkedIDs: Set<UUID>
    let jump: (UUID, Bool) -> Void
    let scrub: (CGFloat) -> Void
    let toggleBookmark: (UUID) -> Void

    @Environment(\.desktopTypography) private var typography
    @Environment(\.chatTimelineWindowHeight) private var windowHeight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveredID: UUID?
    @State private var overRail = false
    @State private var overPreview = false
    @State private var lastScrubUpdate: ContinuousClock.Instant?
    @State private var lastScrollUpdate: ContinuousClock.Instant?
    @State private var isScrubbing = false
    @State private var accessibilityID: UUID?
    @State private var railPosition = ScrollPosition()
    @State private var railOffset: CGFloat = 0
    @State private var edgePull: CGFloat = 0
    @State private var pointerY: CGFloat?

    private let indices: [UUID: Int]

    init(
        turns: ChatTimelineTurns, visibleIDs: Set<UUID>, canScrollTranscript: Bool, bookmarkedIDs: Set<UUID>,
        jump: @escaping (UUID, Bool) -> Void, scrub: @escaping (CGFloat) -> Void,
        toggleBookmark: @escaping (UUID) -> Void
    ) {
        self.messages = turns.userMessages
        self.visibleIDs = visibleIDs
        self.canScrollTranscript = canScrollTranscript
        self.bookmarkedIDs = bookmarkedIDs
        self.jump = jump
        self.scrub = scrub
        self.toggleBookmark = toggleBookmark
        indices = turns.indices
    }

    var body: some View {
        GeometryReader { geometry in
            let viewport = ChatTimelineViewport(
                windowHeight: windowHeight ?? geometry.size.height, availableHeight: geometry.size.height,
                count: messages.count
            )
            let scale = ChatTimelineScale(count: messages.count, height: viewport.contentHeight)
            let hovered = hoveredID.flatMap { indices[$0] }
            let visible = Set(visibleIDs.compactMap { indices[$0] })
            let active = accessibilityID.flatMap { indices[$0] } ?? visible.min()
            let top = (geometry.size.height - viewport.height) / 2
            let offset = railOffset - edgePull

            ZStack(alignment: .topLeading) {
                rail(scale: scale, viewport: viewport, offset: offset, hovered: hovered, active: active, visible: visible)
                    .frame(width: Self.gutter, height: viewport.height)
                    .offset(y: top)
                if let hovered {
                    let tickY = scale.position(ofTick: scale.tick(for: hovered)) - offset
                    if (0...viewport.height).contains(tickY) || overPreview {
                        let width = min(295, max(1, geometry.size.width - Self.gutter - 12))
                        let height = max(104, 52 + 4 * typography.contentSize)
                        let proposedTop = top + tickY - height / 2
                        let cardTop = max(0, min(proposedTop, geometry.size.height - height))
                        preview(messages[hovered])
                            .frame(width: width, height: height)
                            .offset(x: Self.gutter, y: cardTop)
                            .onHover { overPreview = $0 }
                            .transition(.opacity)
                    }
                }
            }
            .onChange(of: active) {
                guard !overRail, !overPreview, !isScrubbing, let active,
                      let target = viewport.reveal(scale.position(of: active), from: railOffset) else { return }
                railPosition.scrollTo(y: viewport.scrollOffset(for: target))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: hoveredID != nil)
        .onChange(of: visibleIDs) { _, ids in
            if let accessibilityID, !ids.contains(accessibilityID) { self.accessibilityID = nil }
        }
        .task(id: overRail || overPreview || isScrubbing) {
            guard !overRail && !overPreview && !isScrubbing else { return }
            // Let the pointer cross from the rail to the bookmark button.
            try? await Task.sleep(for: .milliseconds(230))
            guard !Task.isCancelled else { return }
            hoveredID = nil
        }
    }

    private func rail(
        scale: ChatTimelineScale, viewport: ChatTimelineViewport, offset: CGFloat,
        hovered: Int?, active: Int?, visible: Set<Int>
    ) -> some View {
        // Several messages can share one drawn tick, but remain individual jump targets.
        let visibleTicks = Set(visible.map { scale.tick(for: $0) })
        let bookmarkedTicks = Set(bookmarkedIDs.compactMap { indices[$0] }.map { scale.tick(for: $0) })
        let focus = hovered.map { scale.tick(for: $0) }

        let first = max(0, scale.tick(for: scale.nearest(to: offset)) - 2)
        let last = min(scale.tickCount - 1, scale.tick(for: scale.nearest(to: offset + viewport.height)) + 2)

        return ScrollView(.vertical) {
            Color.clear
                .frame(width: Self.gutter, height: viewport.scrollContentHeight)
                .accessibilityHidden(true)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .scrollPosition($railPosition)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            viewport.tickOffset(for: geometry.contentOffset.y)
        } action: { _, value in
            railOffset = value
            if let pointerY, overRail, !isScrubbing {
                updateHover(at: pointerY + value, scale: scale)
            }
        }
        .overlay {
            ZStack {
                if scale.showsTicks(canScrollTranscript: canScrollTranscript, focused: focus != nil,
                                    bookmarked: !bookmarkedTicks.isEmpty) {
                    ChatTimelineTicks(scale: scale, range: first...last, offset: offset,
                                      visible: visibleTicks, bookmarks: bookmarkedTicks, marker: palette.focus,
                                      ink: palette.text.color)
                        .equatable()
                }
                if let focus {
                    ChatTimelineFocus(scale: scale, offset: offset, focus: focus, visible: visibleTicks)
                        .transition(.opacity)
                }
            }
            .mask {
                let fadeHeight = min(24, viewport.height / 4)
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(0.08), .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: fadeHeight)
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(0.08)], startPoint: .top, endPoint: .bottom)
                        .frame(height: fadeHeight)
                }
            }
            .allowsHitTesting(false)
        }
        .clipped()
        .animation(reduceMotion || isScrubbing ? nil : .easeOut(duration: 0.10), value: focus != nil)
        .contentShape(.rect)
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                pointerY = point.y
                updateHover(at: point.y + offset, scale: scale)
            case .ended:
                pointerY = nil
                overRail = false
            }
        }
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { drag in
                guard scale.contains(drag.startLocation.y + railOffset), abs(drag.translation.height) >= 4 else { return }
                edgePull = viewport.pull(at: drag.location.y, offset: railOffset)
                updateScrub(at: min(max(0, drag.location.y), viewport.height) + railOffset, scale: scale)
            }
            .onEnded { drag in
                guard scale.contains(drag.startLocation.y + railOffset) else { return }
                withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.76)) {
                    edgePull = 0
                }
                finishInteraction(at: min(max(0, drag.location.y), viewport.height) + railOffset, scale: scale)
            })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("Chat timeline"))
        .accessibilityValue("\((hovered ?? active ?? 0) + 1) / \(messages.count)")
        .accessibilityAdjustableAction { direction in
            let index = hovered ?? active ?? 0
            let target: Int
            switch direction {
            case .increment: target = min(index + 1, messages.count - 1)
            case .decrement: target = max(0, index - 1)
            @unknown default: return
            }
            accessibilityID = messages[target].id
            if let offset = viewport.reveal(scale.position(of: target), from: railOffset) {
                railPosition.scrollTo(y: viewport.scrollOffset(for: offset))
            }
            jump(messages[target].id, true)
        }
        .accessibilityActions {
            let id = messages[hovered ?? active ?? 0].id
            Button(bookmarkLabel(for: id)) { toggleBookmark(id) }
        }
        .accessibilityIdentifier("chat-timeline-rail")
    }

    private func updateHover(at y: CGFloat, scale: ChatTimelineScale) {
        overRail = scale.contains(y)
        if overRail { hoveredID = messages[scale.nearest(to: y)].id }
    }

    private func updateScrub(at y: CGFloat, scale: ChatTimelineScale) {
        let now = ContinuousClock.now
        if let lastScrubUpdate, now - lastScrubUpdate < .milliseconds(16) { return }
        if !isScrubbing {
            isScrubbing = true
            overPreview = false
        }
        lastScrubUpdate = now
        hoveredID = messages[scale.nearest(to: y)].id
        if lastScrollUpdate.map({ now - $0 >= .milliseconds(36) }) != false {
            lastScrollUpdate = now
            scrub(scale.fraction(at: y))
        }
    }

    private func finishInteraction(at y: CGFloat, scale: ChatTimelineScale) {
        defer {
            lastScrubUpdate = nil
            lastScrollUpdate = nil
            isScrubbing = false
        }
        let id = messages[scale.nearest(to: y)].id
        jump(id, !isScrubbing)
    }

    private func bookmarkLabel(for id: UUID) -> String {
        bookmarkedIDs.contains(id) ? L10n.text("Remove bookmark") : L10n.text("Bookmark message")
    }

    private func preview(_ message: Message) -> some View {
        let saved = bookmarkedIDs.contains(message.id)
        let name = bookmarkLabel(for: message.id)
        let excerpt = message.text.isEmpty
            ? (message.attachments ?? []).prefix(3).map(\.name).joined(separator: ", ")
            : String(message.text.prefix(420))
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button {
                    jump(message.id, true)
                } label: {
                    Text(L10n.text("Your message"))
                        .desktopUIFont(.callout, weight: .semibold)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                Spacer()
                Button {
                    toggleBookmark(message.id)
                } label: {
                    Image(systemName: saved ? "bookmark.fill" : "bookmark")
                        .foregroundStyle(saved ? palette.focus : palette.secondary.color)
                        .frame(width: 26, height: 24)
                }
                .buttonStyle(.plain)
                .help(name)
                .accessibilityLabel(name)
            }
            Button {
                jump(message.id, true)
            } label: {
                Text(excerpt)
                    .contentTransition(reduceMotion ? .identity : .opacity)
                    .animation(reduceMotion ? nil : .linear(duration: 0.06), value: message.id)
                    .desktopContentFont()
                    .lineLimit(3, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background {
            RoundedRectangle(cornerRadius: 12)
                .fill(palette.surface.color)
                .shadow(color: .black.opacity(0.10), radius: 6, y: 2)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(palette.edge.color)
                .allowsHitTesting(false)
        }
    }
}

private struct ChatTimelineTicks: View, Equatable {
    let scale: ChatTimelineScale
    let range: ClosedRange<Int>
    let offset: CGFloat
    let visible: Set<Int>
    let bookmarks: Set<Int>
    let marker: Color
    let ink: Color

    var body: some View {
        Canvas { context, _ in
            var regular = Path()
            var inView = Path()
            var saved = Path()
            for tick in range {
                let y = scale.position(ofTick: tick) - offset
                let bar = CGRect(x: 10, y: y - 1, width: 7, height: 2)
                if visible.contains(tick) {
                    inView.addRect(bar)
                } else {
                    regular.addRect(bar)
                }
                if bookmarks.contains(tick) {
                    saved.addEllipse(in: CGRect(x: 35, y: y - 1.5, width: 3, height: 3))
                }
            }
            context.fill(regular, with: .color(ink.opacity(0.25)))
            context.fill(inView, with: .color(ink.opacity(0.58)))
            context.fill(saved, with: .color(marker))
        }
    }
}

private struct ChatTimelineFocus: View {
    @Environment(\.desktopPalette) private var palette
    let scale: ChatTimelineScale
    let offset: CGFloat
    let focus: Int
    let visible: Set<Int>

    var body: some View {
        Canvas { context, _ in
            let start = max(0, focus - 3)
            let end = min(scale.tickCount - 1, focus + 3)
            for tick in start...end {
                let distance = abs(focus - tick)
                let width: CGFloat = switch distance {
                case 0: 27
                case 1: 21
                case 2: 15
                default: 11
                }
                let thickness: CGFloat = distance == 0 ? 3 : 2
                let y = scale.position(ofTick: tick) - offset
                // Extend neighbouring marks past their existing seven-point segment.
                let x: CGFloat = distance == 0 ? 10 : 17
                let bar = CGRect(x: x, y: y - thickness / 2, width: width - (x - 10), height: thickness)
                let opacity = distance == 0 ? 1.0 : visible.contains(tick) ? 0.58 : 0.25
                context.fill(Path(bar), with: .color(palette.text.color.opacity(opacity)))
            }
        }
    }
}
