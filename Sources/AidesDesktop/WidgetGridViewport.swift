import AidesCore
import AppKit
import OSLog
import SwiftUI

private enum WidgetRevealKey: EnvironmentKey {
    static let defaultValue: @MainActor (WidgetGridPosition, WidgetGridSize) -> Void = { _, _ in }
}

extension EnvironmentValues {
    var widgetReveal: @MainActor (WidgetGridPosition, WidgetGridSize) -> Void {
        get { self[WidgetRevealKey.self] }
        set { self[WidgetRevealKey.self] = newValue }
    }
}

struct WidgetGridViewport<Content: View>: View {
    let layout: WidgetLayoutQueue
    let grid: WidgetGrid
    let geometry: WidgetGridGeometry
    let title: (String) -> String
    var canMove: (String) -> Bool = { _ in true }
    @ViewBuilder let content: (WidgetGridItem) -> Content
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var motion = WidgetGridMotion()
    @GestureState private var tracking = false

    var body: some View {
        let editable = enabled && layout.canEdit && !layout.busy && grid.columns == geometry.columns
        let token = layout.token
        WidgetGridScroll(motion: motion, geometry: geometry) {
            WidgetGridCards(grid: grid, geometry: geometry, motion: motion, token: token,
                            editable: editable, title: title, canMove: canMove, content: content)
                .background { WidgetGridWindow(motion: motion).allowsHitTesting(false).accessibilityHidden(true) }
                .contentShape(.rect)
                .gesture(gesture(token: token), isEnabled: editable)
        }
        .coordinateSpace(name: motion.space)
        .overlay(alignment: .topLeading) {
            WidgetGridLift(motion: motion, token: token, title: title)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .clipped()
        .environment(\.widgetReveal) { target, size in
            motion.reveal(target, size: size, geometry: geometry)
        }
        .onChange(of: geometry) { motion.cancel() }
        .onChange(of: token) { motion.cancel() }
        .onChange(of: editable) { if !editable { motion.cancel() } }
        .onChange(of: tracking) { if !tracking { motion.reset() } }
        .onDisappear { motion.reset() }
    }

    // Attach once to the document, not the source tile. Scrolling can recycle
    // that tile without terminating the drag. Child controls get first refusal.
    private func gesture(token: UUID) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(motion.space))
            .updating($tracking) { _, active, _ in active = true }
            .onChanged { event in
                motion.change(press: event.startLocation, point: event.location, grid: grid,
                              geometry: geometry, layout: layout, token: token, canMove: canMove)
            }
            .onEnded { event in
                motion.finish(at: event.location, layout: layout, reduceMotion: reduceMotion, canMove: canMove)
            }
    }
}

/// ScrollPosition and the floating outline have separate observers. Neither
/// pointer events nor every pixel scrolled invalidates the card collection.
private struct WidgetGridScroll<Content: View>: View {
    @Bindable var motion: WidgetGridMotion
    let geometry: WidgetGridGeometry
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView([.horizontal, .vertical]) { content }
            .scrollPosition($motion.position)
            .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { _, rect in
                motion.scrolled(rect, geometry: geometry)
            }
            .onChange(of: geometry) { motion.scrolled(motion.viewport, geometry: geometry) }
    }
}

private struct WidgetGridCards<Content: View>: View {
    let grid: WidgetGrid
    let geometry: WidgetGridGeometry
    let motion: WidgetGridMotion
    let token: UUID
    let editable: Bool
    let title: (String) -> String
    let canMove: (String) -> Bool
    let content: (WidgetGridItem) -> Content
    @Environment(\.desktopPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let drag = motion.preview.flatMap { $0.token == token && editable ? $0 : nil }
        let projected = drag?.preview ?? grid
        let range = motion.rows
        // Retain only the current buffer, even on long edge scrolls. Moving
        // an item into it does not itself activate a live panel.
        let visible = projected.items.filter { item in
            guard !item.hidden, let p = item.position else { return false }
            return p.row < range.upperBound && p.row + item.size.rows > range.lowerBound
        }
        ZStack(alignment: .topLeading) {
            if let drag {
                outline(drag.source, target: false)
                outline(drag.destination, target: true)
            }
            ForEach(visible) { visibleItem in
                if let item = grid[visibleItem.id], let frame = geometry.frame(for: visibleItem) {
                    let lifted = item.id == drag?.item.id
                    Group {
                        if drag == nil || motion.residents.contains(item.id) {
                            content(item)
                        } else {
                            Text(verbatim: title(item.id))
                                .desktopUIFont(.headline).lineLimit(2)
                                .foregroundStyle(palette.text.color)
                                .padding(14)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .background(palette.shade.color, in: .rect(cornerRadius: 14))
                                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(palette.edge.color) }
                                .accessibilityHidden(true)
                        }
                    }
                        .frame(width: frame.width, height: frame.height)
                        .clipped()
                        .modifier(WidgetMoveGrip(editable: editable && drag == nil, canMove: { canMove(item.id) }))
                        .opacity(lifted ? 0 : 1)
                        .allowsHitTesting(drag == nil)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: lifted)
                        .offset(x: frame.minX, y: frame.minY)
                        .animation(slide(drag), value: visibleItem.position)
                        // Recycling rows during a scroll is not a new placement.
                        .transition(drag == nil ? .opacity.animation(.easeOut(duration: reduceMotion ? 0.08 : 0.16)) : .identity)
                }
            }
        }
        .frame(width: geometry.width, height: geometry.height(rows: drag?.rows ?? grid.rows), alignment: .topLeading)
    }

    private func slide(_ drag: WidgetGridDrag?) -> Animation? {
        guard !reduceMotion else { return nil }
        // A swap far from the source should not fly across offscreen rows.
        if let drag, let start = drag.item.position,
           abs(start.row - drag.target.row) > 2 || abs(start.column - drag.target.column) > 2 {
            return nil
        }
        return .easeOut(duration: 0.17)
    }

    private func outline(_ frame: CGRect, target: Bool) -> some View {
        RoundedRectangle(cornerRadius: 14)
            .fill(palette.focus.opacity(target ? 0.08 : 0.025))
            .strokeBorder(palette.focus.opacity(target ? 1 : 0.38),
                          style: StrokeStyle(lineWidth: target ? 2 : 1, dash: target ? [] : [5, 4]))
            .frame(width: frame.width, height: frame.height)
            .offset(x: frame.minX, y: frame.minY)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Whole-tile navigation buttons still have a non-button drag origin.
private struct WidgetMoveGrip: ViewModifier {
    let editable: Bool
    let canMove: () -> Bool
    @ViewState private var hovered = false
    @Environment(\.desktopPalette) private var palette

    func body(content: Content) -> some View {
        content.overlay(alignment: .leading) {
            if editable && hovered && canMove() {
                Image(systemName: "line.3.horizontal")
                    .rotationEffect(.degrees(90))
                    .desktopUIFont(.callout)
                    .foregroundStyle(palette.glyph.color)
                    .frame(width: 14, height: 40)
                    .background(palette.surface.color, in: .capsule)
                    .contentShape(.rect)
                    .help(ccText("Drag to move", "拖动以移动"))
                    .accessibilityHidden(true)
            }
        }
        .onHover { hovered = $0 }
    }
}

private struct WidgetGridLift: View {
    let motion: WidgetGridMotion
    let token: UUID
    let title: (String) -> String
    @Environment(\.desktopPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let drag = motion.preview, drag.token == token {
            let dx = drag.destination.minX - motion.viewport.minX - motion.origin.x
            let dy = drag.destination.minY - motion.viewport.minY - motion.origin.y
            Text(verbatim: title(drag.item.id))
                .desktopUIFont(.headline)
                .lineLimit(2).padding(14)
                .frame(width: drag.source.width, height: drag.source.height, alignment: .topLeading)
                .foregroundStyle(palette.text.color)
                .background(palette.shade.color.opacity(0.88), in: .rect(cornerRadius: 14))
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(palette.focus) }
                .shadow(color: .black.opacity(reduceMotion ? 0 : 0.18), radius: 10, y: 4)
                .scaleEffect(reduceMotion ? 1 : 1.015)
                .offset(x: motion.origin.x, y: motion.origin.y)
                .transition(reduceMotion ? .opacity : .asymmetric(
                    insertion: .opacity,
                    removal: .offset(x: dx, y: dy).combined(with: .opacity)
                ))
        }
    }
}

@MainActor @Observable
private final class WidgetGridMotion: NSObject {
    static let signposts = OSSignposter(subsystem: "dev.aides.desktop", category: "WidgetGrid")
    let space = UUID()
    var position = ScrollPosition(edge: .top)
    private(set) var preview: WidgetGridDrag?
    private(set) var residents = WidgetDragResidents()
    private(set) var origin = CGPoint.zero
    private(set) var rows: Range<Int> = 0..<0
    @ObservationIgnored private(set) var viewport = CGRect.zero
    @ObservationIgnored weak var anchor: NSView?
    @ObservationIgnored private weak var owner: WidgetLayoutQueue?
    @ObservationIgnored private var press: WidgetGridDrag?
    @ObservationIgnored private var handling = false
    @ObservationIgnored private var armed = false
    @ObservationIgnored private var escape: Any?
    @ObservationIgnored private var display: CADisplayLink?

    func scrolled(_ rect: CGRect, geometry: WidgetGridGeometry) {
        viewport = rect
        let range = geometry.bufferedRows(in: rect)
        if range != rows { rows = range }
        if let press, press.lifted {
            // A departing panel may clear its own read lease immediately.
            // Never let it restart the read by scrolling back during this drag.
            pruneResidents(in: press.preview, geometry: geometry)
            track(press.pointer)
        }
    }

    func reveal(_ target: WidgetGridPosition, size: WidgetGridSize, geometry: WidgetGridGeometry) {
        let point = geometry.reveal(target, size: size, in: viewport)
        if point != viewport.origin { position.scrollTo(point: point) }
    }

    func change(press start: CGPoint, point: CGPoint, grid: WidgetGrid,
                geometry: WidgetGridGeometry, layout: WidgetLayoutQueue, token: UUID, canMove: (String) -> Bool) {
        if !handling {
            handling = true
            guard let window = anchor?.window, window.attachedSheet == nil,
                  (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
                  layout.token == token, !layout.busy, layout.canEdit,
                  let session = WidgetGridDrag(grid: grid, geometry: geometry, token: token,
                                               press: start, viewport: viewport),
                  canMove(session.item.id) else { return }
            owner = layout
            press = session
            observe(window)
            // When a child button rejects a click on mouse-up, SwiftUI can
            // deliver the entire rejected gesture in that same event. Require
            // a subsequent event before a press can ever become a move.
            Task { @MainActor [weak self] in
                guard let self, self.press?.token == token else { return }
                self.armed = true
            }
        }
        if armed { track(point) }
    }

    private func track(_ point: CGPoint) {
        guard var session = press else { return }
        guard let owner, owner.token == session.token, owner.canEdit, !owner.busy else { cancel(); return }
        let result = session.track(point, in: viewport)
        guard result != .cancel else { cancel(); return }
        press = session
        guard result != .waiting else { return }
        origin = session.origin
        if result == .preview {
            Self.signposts.emitEvent("Candidate")
            if preview == nil {
                residents = WidgetDragResidents(grid: session.initial, geometry: session.geometry, viewport: viewport)
            }
            pruneResidents(in: session.preview, geometry: session.geometry)
            preview = session
        }
        if session.nextScroll(viewport, elapsed: 1 / 60) == nil {
            display?.invalidate()
            display = nil
        } else if display == nil, let anchor {
            let link = anchor.displayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            display = link
        }
    }

    private func pruneResidents(in grid: WidgetGrid, geometry: WidgetGridGeometry) {
        let remaining = residents.retainingVisible(in: grid, geometry: geometry, viewport: viewport)
        if remaining.count != residents.count { residents = remaining }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let session = press,
              let next = session.nextScroll(viewport, elapsed: link.targetTimestamp - link.timestamp) else {
            link.invalidate()
            display = nil
            return
        }
        Self.signposts.emitEvent("EdgeScroll")
        // Move the native clip view directly. Updating ScrollPosition every
        // display tick forces another SwiftUI layout even within one row.
        // The scroll geometry observer still supplies the actual visible rect.
        if let anchor, let scroll = anchor.enclosingScrollView,
           let document = scroll.documentView, document.isFlipped {
            let clip = scroll.contentView
            let origin = anchor.convert(anchor.bounds, to: document).origin
            var bounds = clip.bounds
            bounds.origin = CGPoint(x: origin.x + next.x, y: origin.y + next.y)
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scroll.reflectScrolledClipView(clip)
        } else {
            position.scrollTo(point: next)
        }
    }

    func finish(at point: CGPoint, layout: WidgetLayoutQueue, reduceMotion: Bool, canMove: (String) -> Bool) {
        defer { reset() }
        guard armed, owner === layout, var session = press, session.lifted,
              session.track(point, in: viewport) != .cancel, session.target == preview?.target,
              layout.canEdit, !layout.busy, layout.token == session.token, canMove(session.item.id) else { return }
        // Commit precisely the visible projection. A late mouse-up must not
        // resnap to a different cell that was never previewed.
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.20)) {
            if session.moved, layout.move(session.item.id, to: session.target, token: session.token) {
                Self.signposts.emitEvent("Enqueued")
            }
            preview = nil
        }
    }

    func reset() {
        cancel()
        handling = false
    }

    func cancel() {
        if let escape { NSEvent.removeMonitor(escape) }
        escape = nil
        NotificationCenter.default.removeObserver(self)
        display?.invalidate()
        display = nil
        press = nil
        owner = nil
        armed = false
        preview = nil
        if residents.count != 0 { residents = WidgetDragResidents() }
    }

    @objc private func focusLost(_ event: Notification) { cancel() }

    private func observe(_ window: NSWindow) {
        for name in [NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification,
                     NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(focusLost), name: name, object: window)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(focusLost),
                                               name: NSApplication.didResignActiveNotification, object: nil)
        escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, let window, event.window === window, event.keyCode == 53,
                  self.press != nil else { return event }
            self.cancel()
            return (window.firstResponder as? NSTextView)?.hasMarkedText() == true ? event : nil
        }
    }
}

private struct WidgetGridWindow: NSViewRepresentable {
    let motion: WidgetGridMotion

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        motion.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
