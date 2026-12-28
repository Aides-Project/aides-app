import AidesCore
import SwiftUI

struct ChatReplyTail: Equatable {
    let id: UUID?
    let text: String?
    let revision: Int?
    let followUps: [ChatFollowUpFlow.Change]

    init(_ message: Message?, followUps: [ChatFollowUpFlow.Change] = []) {
        self.followUps = followUps
        id = message?.id
        text = ChatPresentationMode.enabled ? message?.text : message.map(ChatPresentationMode.durableText)
        revision = ChatPresentationMode.enabled ? message?.presentation?.revision : nil
    }

    func hasUpdate(since prior: Self) -> Bool {
        guard id != nil else { return false }
        if id != prior.id || revision != prior.revision || text != prior.text { return true }
        // No new chat message is added for steering. A pending receipt,
        // adoption or interim answer can arrive while the tail stays still.
        return followUps.contains { change in
            guard let old = prior.followUps.first(where: { $0.id == change.id }) else { return true }
            return change.status != old.status || (change.answered && !old.answered) ||
                (change.continued && !old.continued)
        }
    }
}

/// Keep high-frequency geometry and visibility changes local to the scroll
/// view. They must not rebuild the transcript, turn index or reply rows.
struct ChatTimelineScrolling: ViewModifier {
    let scroll: ScrollViewProxy
    let chat: UUID
    @Binding var jump: ChatMessageJump?
    let turns: ChatTimelineTurns
    let preview: ReplyPreview?
    let bottomTarget: UUID?
    let lastMessageID: UUID?
    let tail: ChatReplyTail
    let headerHeight: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.homeChatPosition) private var homeChatPosition
    @AppStorage("aides.chatTimeline.bookmarks") private var storedBookmarks = ""
    @ViewState private var followsLatestReply = true
    @ViewState private var isScrollingManually = false
    @ViewState private var newContentBelow = false
    @ViewState private var visibleMessages: Set<UUID> = []
    @ViewState private var scrollPosition = ScrollPosition(idType: UUID.self)
    @ViewState private var scrollableHeight: CGFloat = 0
    @ViewState private var scrubHeight: CGFloat?

    func body(content: Content) -> some View {
        let hasTimeline = !turns.userMessages.isEmpty
        content
            .onPreferenceChange(ChatOpenBlockKey.self) { open in
                if open { stopFollowing() }
            }
            .contentMargins(.top, headerHeight, for: .scrollContent)
            .contentMargins(.leading, hasTimeline ? ChatTimelineRail.gutter : 0, for: .scrollContent)
            .onScrollTargetVisibilityChange(idType: UUID.self, threshold: 0.02) { ids in
                visibleMessages = Set(ids)
            }
            .mask(alignment: .top) {
                VStack(spacing: 0) {
                    LinearGradient(
                        // Leave the title and its menu clear, including when a
                        // copy control scrolls behind the title's baseline.
                        stops: [.init(color: .clear, location: 0.65), .init(color: .black, location: 1)],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: headerHeight + 14)
                    Color.black
                }
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .scrollPosition($scrollPosition)
            .chatReadingAnchor(chat: chat, position: $scrollPosition,
                               enabled: !followsLatestReply && !isScrollingManually && scrubHeight == nil,
                               headerHeight: headerHeight, stopFollowing: stopFollowing)
            .environment(\.chatMarkdownJump, { location in
                stopFollowing()
                scroll.scrollTo(location, anchor: .center)
            })
            .onAppear {
                guard let y = homeChatPosition?.takeOffset(), jump?.link.chat != chat else { return }
                stopFollowing()
                scrollPosition.scrollTo(y: y)
            }
            .onDisappear { homeChatPosition?.leave() }
            .task(id: jump?.id) {
                guard let pending = jump, pending.link.chat == chat else { return }
                followsLatestReply = false
                await Task.yield()
                guard !Task.isCancelled, jump?.id == pending.id else { return }
                scrollPosition.scrollTo(id: pending.link.message, anchor: .center)
                jump = nil
            }
            .onScrollGeometryChange(for: Viewport.self) { geometry in
                Viewport(height: max(0, geometry.contentSize.height - geometry.containerSize.height
                    + geometry.contentInsets.top + geometry.contentInsets.bottom), nearEnd: Self.isNearEnd(geometry),
                         offset: geometry.contentOffset.y + geometry.contentInsets.top)
            } action: { previous, current in
                homeChatPosition?.observe(offset: current.offset, nearEnd: current.nearEnd)
                if previous.height == current.height, previous.nearEnd != current.nearEnd, scrubHeight == nil {
                    // Keyboard, AX and direct clip-view scrolling can change
                    // the offset without delivering a gesture phase.
                    if current.nearEnd {
                        if !followsLatestReply, !isScrollingManually, let bottomTarget,
                           !visibleMessages.contains(bottomTarget) {
                            scrollPosition.scrollTo(id: bottomTarget, anchor: .bottom)
                        }
                        followsLatestReply = true
                    } else {
                        // A direct jump to the beginning must displace the
                        // pinned edge. Elsewhere leave native offsets alone.
                        if !isScrollingManually, current.offset <= headerHeight, scrollPosition.edge == .bottom {
                            scrollPosition.scrollTo(y: current.offset)
                        }
                        stopFollowing()
                    }
                }
                // Content growth moves the bottom away from a stationary
                // reader. Follow it only if they were already at the end.
                if scrollableHeight != current.height {
                    scrollableHeight = current.height
                    if followsLatestReply, !isScrollingManually, current.height > 0 {
                        // Keep an explicit last-row target through asynchronous
                        // measurements instead of reverting to an estimate.
                        if let bottomTarget, scrollPosition.viewID(type: UUID.self) == bottomTarget { return }
                        scrollPosition.scrollTo(edge: .bottom)
                    }
                }
            }
            .overlay {
                if hasTimeline {
                    let committedVisible = turns.visibleUserIDs(for: visibleMessages)
                    let visibleTurns = if let preview, visibleMessages.contains(preview.id) {
                        committedVisible.union([preview.originMessageID])
                    } else {
                        committedVisible
                    }
                    ChatTimelineRail(
                        turns: turns, visibleIDs: visibleTurns,
                        canScrollTranscript: scrollableHeight > 2,
                        bookmarkedIDs: Set(storedBookmarks.split(separator: ",").compactMap { UUID(uuidString: String($0)) }),
                        jump: { id, animate in
                            scrubHeight = nil
                            followsLatestReply = id == lastMessageID
                            // Far jumps land directly. Animating through hundreds of lazily measured rows
                            // can change the scroll estimate while the animation is already in flight.
                            let animation: Animation? = animate && !reduceMotion && visibleMessages.contains(id)
                                ? .easeOut(duration: 0.16) : nil
                            withAnimation(animation) {
                                // Replace the bottom edge in the bound position too.
                                // A proxy-only jump snaps back on the next resize.
                                scrollPosition.scrollTo(id: id, anchor: .top)
                            }
                        },
                        scrub: { fraction in
                            followsLatestReply = false
                            let height = scrubHeight ?? scrollableHeight
                            scrubHeight = height
                            scrollPosition.scrollTo(y: fraction * height)
                        },
                        toggleBookmark: toggleBookmark
                    )
                    .padding(.top, headerHeight)
                    .padding(.bottom, 12)
                }
            }
            .onScrollPhaseChange { _, phase, context in
                switch phase {
                case .tracking, .interacting, .decelerating:
                    isScrollingManually = true
                case .idle:
                    if isScrollingManually { followsLatestReply = Self.isNearEnd(context.geometry) }
                    isScrollingManually = false
                default:
                    break
                }
            }
            .onChange(of: chat) {
                newContentBelow = false
                followsLatestReply = true
            }
            .onChange(of: followsLatestReply) { if followsLatestReply { newContentBelow = false } }
            .onChange(of: tail) { previous, current in
                if followsLatestReply && !isScrollingManually { jumpToLatest() }
                else if !newContentBelow && current.hasUpdate(since: previous) { newContentBelow = true }
            }
            .overlay(alignment: .bottom) {
                if newContentBelow && !followsLatestReply {
                    Button {
                        scrubHeight = nil
                        followsLatestReply = true
                        let animate = !reduceMotion && bottomTarget.map(visibleMessages.contains) == true
                        withAnimation(animate ? .easeOut(duration: 0.16) : nil) { jumpToLatest() }
                    } label: {
                        Label(ccText("New content below", "下方有新内容"), systemImage: "arrow.down")
                            .desktopUIFont(.callout)
                    }
                    .buttonStyle(.bordered)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 8)
                    .accessibilityIdentifier("chat-new-below")
                }
            }
    }

    private func jumpToLatest() {
        if let bottomTarget, !visibleMessages.contains(bottomTarget) {
            scrollPosition.scrollTo(id: bottomTarget, anchor: .bottom)
        } else {
            scrollPosition.scrollTo(edge: .bottom)
        }
    }

    private struct Viewport: Equatable {
        let height: CGFloat
        let nearEnd: Bool
        let offset: CGFloat
    }

    private func stopFollowing() {
        followsLatestReply = false
        if scrollPosition.edge == .bottom { scrollPosition = ScrollPosition(idType: UUID.self) }
    }

    private func toggleBookmark(_ id: UUID) {
        var bookmarks = Set(storedBookmarks.split(separator: ",").map(String.init))
        if !bookmarks.insert(id.uuidString).inserted { bookmarks.remove(id.uuidString) }
        storedBookmarks = bookmarks.sorted().joined(separator: ",")
    }

    private static func isNearEnd(_ geometry: ScrollGeometry) -> Bool {
        geometry.contentSize.height - geometry.visibleRect.maxY <= 2
    }
}
