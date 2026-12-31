import AidesCore
import SwiftUI

/// Owned by the message. Expanding swaps presentation surfaces without
/// rewinding time or losing the user's camera.
@MainActor @Observable
final class CanvasDrawingController {
    private(set) var renderer: CanvasDrawingRenderer?
    private(set) var viewport = CanvasDrawingRenderer.Viewport()
    private(set) var playing = true

    func load(_ source: ComponentJSON) {
        renderer = try? CanvasDrawingRenderer(source)
        if renderer?.duration == nil { viewport.fraction = 0 }
    }

    func stop() {
        renderer = nil
        reset()
        playing = true
    }

    func reset() { viewport = .init() }

    func toggle() { playing.toggle() }

    func seek(_ fraction: Double) {
        guard fraction.isFinite else { return }
        playing = false
        viewport.fraction = min(1, max(0, fraction))
    }

    func advance(seconds: Double) {
        guard playing, seconds > 0, seconds.isFinite, let duration = renderer?.duration else { return }
        viewport.fraction = (viewport.fraction + seconds.truncatingRemainder(dividingBy: duration) / duration)
            .truncatingRemainder(dividingBy: 1)
    }

    func move(zoom: CGFloat, translation: CGSize = .zero) {
        guard zoom.isFinite, translation.width.isFinite, translation.height.isFinite else { return }
        viewport = viewport.moved(zoom: zoom, translation: translation)
    }

    func png() async throws -> Data {
        try Task.checkCancellation()
        guard let renderer else { throw CocoaError(.fileReadUnknown) }
        return try renderer.png(viewport)
    }
}

struct CanvasDrawingView: View {
    @Environment(\.desktopPalette) private var palette
    let drawing: ComponentJSON
    let paused: Bool
    let controller: CanvasDrawingController
    let send: (String, ComponentJSON) -> Void
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var enabled
    @GestureState private var drag = CGSize.zero
    @GestureState private var magnification: CGFloat = 1
    @FocusState private var focused: Bool

    private var running: Bool {
        enabled && !paused && !reduced && phase == .active && controller.playing && controller.renderer?.duration != nil
    }

    var body: some View {
        VStack(spacing: 6) {
            if let renderer = controller.renderer {
                GeometryReader { geometry in
                    surface(renderer, size: geometry.size)
                }
                .aspectRatio(renderer.size, contentMode: .fit)
                .frame(maxHeight: 520)
                .clipShape(.rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.edge.color).allowsHitTesting(false) }
                ViewThatFits(in: .horizontal) {
                    HStack { timeline(renderer); Spacer(minLength: 6); zoomControls }.fixedSize()
                    VStack { timeline(renderer); zoomControls }
                }
                .controlSize(.small)
                .desktopUIFont(.callout)
            } else {
                Text(verbatim: L10n.text("The 2D drawing is unavailable.", id: "canvas.drawing.unavailable"))
                    .desktopUIFont(.callout)
            }
        }
        .onChange(of: drawing, initial: true) { _, source in controller.load(source) }
        .task(id: running) {
            guard running else { return }
            var previous = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(34)) } catch { return }
                guard !Task.isCancelled, running else { return }
                let now = ProcessInfo.processInfo.systemUptime
                controller.advance(seconds: min(0.2, now - previous))
                previous = now
            }
        }
    }

    private func surface(_ renderer: CanvasDrawingRenderer, size: CGSize) -> some View {
        let current = controller.viewport
        func normalized(_ offset: CGSize) -> CGSize {
            CGSize(width: offset.width / max(1, size.width), height: offset.height / max(1, size.height))
        }
        let visible = current.moved(zoom: current.zoom * magnification, translation: normalized(drag))
        let hint = L10n.text("Zoom in, then drag or use the arrow keys to pan.", id: "canvas.drawing.hint")
        return Canvas { context, bounds in
            context.withCGContext { renderer.draw(in: $0, bounds: bounds, viewport: visible) }
        }
        .contentShape(Rectangle())
        .focusable()
        .focused($focused)
        .onTapGesture { point in
            guard enabled else { return }
            focused = true
            if let id = renderer.hit(at: point, bounds: size, viewport: visible) { send(id, .bool(true)) }
        }
        .gesture(DragGesture(minimumDistance: 3)
            .updating($drag) { value, state, _ in state = value.translation }
            .onEnded { controller.move(zoom: current.zoom, translation: normalized($0.translation)) },
                 isEnabled: enabled && current.zoom > 1)
        .simultaneousGesture(MagnifyGesture()
            .updating($magnification) { value, state, _ in state = value.magnification }
            .onEnded { controller.move(zoom: current.zoom * $0.magnification) })
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
            guard enabled, current.zoom > 1, key.modifiers.isEmpty else { return .ignored }
            let x: CGFloat = key.key == .leftArrow ? -0.1 : key.key == .rightArrow ? 0.1 : 0
            let y: CGFloat = key.key == .upArrow ? -0.1 : key.key == .downArrow ? 0.1 : 0
            controller.move(zoom: current.zoom, translation: CGSize(width: x, height: y))
            return .handled
        }
        .help(hint)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: L10n.text("2D drawing", id: "canvas.drawing.title")))
        .accessibilityValue(Text(verbatim: renderer.labels.joined(separator: ", ")))
        .accessibilityHint(Text(verbatim: hint))
        .accessibilityIdentifier("canvas-drawing")
    }

    @ViewBuilder private func timeline(_ renderer: CanvasDrawingRenderer) -> some View {
        if let duration = renderer.duration {
            HStack(spacing: 6) {
                if !reduced {
                    control(controller.playing ? "pause" : "play",
                            controller.playing ? L10n.text("Pause animation", id: "canvas.drawing.pause")
                            : L10n.text("Play animation", id: "canvas.drawing.play"), controller.toggle)
                }
                let seconds = (duration * controller.viewport.fraction).formatted(.number.locale(locale).precision(.fractionLength(1)))
                let elapsed = L10n.text("\(seconds) s", id: "canvas.drawing.elapsed")
                Slider(value: Binding(get: { controller.viewport.fraction }, set: controller.seek), in: 0...1)
                    .frame(minWidth: 60, idealWidth: 124)
                    .accessibilityLabel(Text(verbatim: L10n.text("Animation timeline", id: "canvas.drawing.timeline")))
                    .accessibilityValue(Text(verbatim: L10n.text("\(seconds) seconds", id: "canvas.drawing.elapsedSpoken")))
                    .accessibilityIdentifier("canvas-drawing-timeline")
                Text(verbatim: elapsed).monospacedDigit().fixedSize().accessibilityHidden(true)
            }
        }
    }

    private var zoomControls: some View {
        let level = controller.viewport.zoom
        return HStack(spacing: 6) {
            control("minus.magnifyingglass", L10n.text("Zoom out", id: "canvas.drawing.zoomOut")) { controller.move(zoom: level / 1.25) }
                .disabled(level <= 1)
            Text(verbatim: Double(level).formatted(.percent.locale(locale).precision(.fractionLength(0)))).monospacedDigit()
            control("plus.magnifyingglass", L10n.text("Zoom in", id: "canvas.drawing.zoomIn")) { controller.move(zoom: level * 1.25) }
                .disabled(level >= 6)
            control("arrow.counterclockwise", L10n.text("Reset time and zoom", id: "canvas.drawing.reset"), controller.reset)
        }
    }

    private func control(_ icon: String, _ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 18, height: 18) }
            .buttonStyle(DesktopIconButtonStyle())
            .accessibilityLabel(Text(verbatim: title))
            .help(title)
    }
}
