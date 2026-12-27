import SwiftUI

enum ChatReadingSpace: Hashable {
    case transcript
    static let inset: CGFloat = 34
}

/// Measure in transcript coordinates, independent of scroll movement. Retain
/// the first visible paragraph if a placeholder above it changes size. During a
/// user gesture or explicit navigation only sample positions, never fight it.
struct ChatTimelineReadingAnchor {
    struct Row: Equatable, Sendable {
        let id: UUID
        let isSection: Bool
        let rect: CGRect
    }

    private var rows: [Row] = []
    var offset: CGFloat = 0

    mutating func update(_ next: [Row], enabled: Bool, inset: CGFloat) -> CGFloat? {
        defer { rows = next }
        guard enabled, offset > 0 else { return nil }
        let edge = offset + inset
        let candidates = rows.filter { $0.rect.maxY > edge }
        guard let row = candidates.min(by: { left, right in
            let a = max(edge, left.rect.minY), b = max(edge, right.rect.minY)
            return a == b ? left.isSection && !right.isSection : a < b
        }), let replacement = next.first(where: { $0.id == row.id }) else { return nil }
        let delta = replacement.rect.minY - row.rect.minY
        guard delta.isFinite, abs(delta) >= 1 else { return nil }
        offset = max(0, offset + delta)
        return offset
    }
}

private struct ChatReadingRows: PreferenceKey {
    static let defaultValue: [ChatTimelineReadingAnchor.Row] = []
    static func reduce(value: inout [ChatTimelineReadingAnchor.Row], nextValue: () -> [ChatTimelineReadingAnchor.Row]) {
        value += nextValue()
    }
}

private struct ChatReadingMarker: ViewModifier {
    let message: UUID?
    @ViewState private var identity = UUID()
    func body(content: Content) -> some View {
        content.background {
            GeometryReader { proxy in
                Color.clear.preference(key: ChatReadingRows.self, value: [
                    .init(id: message ?? identity, isSection: message == nil,
                          rect: proxy.frame(in: .named(ChatReadingSpace.transcript)))
                ])
            }.allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

private struct HoldReadingPosition: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}

/// One reference per mounted transcript. Giving each native field a new
/// capturing closure on every scroll tick would invalidate the entire list.
@MainActor
final class ChatReadingState {
    fileprivate var anchor = ChatTimelineReadingAnchor()
    fileprivate(set) var pause: (@MainActor () -> Void)?
}

extension EnvironmentValues {
    @Entry var chatReadingState: ChatReadingState? = nil

    var holdReadingPosition: (@MainActor () -> Void)? {
        get { self[HoldReadingPosition.self] }
        set { self[HoldReadingPosition.self] = newValue }
    }
}

private struct ChatReadingScroll: ViewModifier {
    let chat: UUID
    @Binding var position: ScrollPosition
    let enabled: Bool
    let headerHeight: CGFloat
    let stopFollowing: @MainActor () -> Void
    @ViewState private var state = ChatReadingState()

    func body(content: Content) -> some View {
        content
            .environment(\.chatReadingState, state)
            .onAppear { state.pause = stopFollowing }
            .onDisappear { state.pause = nil }
            .environment(\.holdReadingPosition, {
                // Detach a previously pinned bottom edge *before* expanding.
                // The layout preference arrives after the first size change.
                stopFollowing()
                // The scroll target layout starts inside the transcript’s
                // padding. Its coordinate space excludes the header margin.
                position.scrollTo(y: state.anchor.offset - headerHeight - ChatReadingSpace.inset)
            })
            .onChange(of: chat) { state.anchor = ChatTimelineReadingAnchor() }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + headerHeight }
                action: { _, y in state.anchor.offset = y }
            .onPreferenceChange(ChatReadingRows.self) { rows in
                if let y = state.anchor.update(rows, enabled: enabled, inset: 0) {
                    position.scrollTo(y: y)
                }
            }
    }
}

extension View {
    func chatReadingAnchor(chat: UUID, position: Binding<ScrollPosition>, enabled: Bool, headerHeight: CGFloat,
                           stopFollowing: @escaping @MainActor () -> Void = {}) -> some View {
        modifier(ChatReadingScroll(chat: chat, position: position, enabled: enabled, headerHeight: headerHeight,
                                   stopFollowing: stopFollowing))
    }

    func chatReadingSection(_ index: Int) -> some View {
        modifier(ChatReadingMarker(message: nil)).environment(\.chatParagraphIndex, index)
    }

    func chatSelectionGroup(_ message: UUID) -> some View {
        modifier(ChatReadingMarker(message: message)).modifier(ChatParagraphOwner())
    }
}
