import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ChatMermaidBlock: View {
    let context: ChatBlockContext

    var body: some View {
        if context.isCurrent, let source = context.block.text, !source.isEmpty,
           context.block.payload == nil, context.block.artifact == nil {
            ChatMermaidView(source: source, expanded: context.isExpanded, offersSourceCopy: true,
                            canExport: { context.isCurrent })
        } else {
            context.fallback
        }
    }
}

/// Markdown calls this only after the user opts in on a completed,
/// non-private fence. Structured messages use the live scope check above.
struct ChatMermaidView: View {
    let source: String
    var expanded = false
    var offersSourceCopy = false
    var canExport: @MainActor () -> Bool = { true }

    @Environment(\.desktopTypography) private var typography
    @Environment(\.colorScheme) private var scheme
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopAccent) private var accent
    @ViewState private var result: Result<MermaidLayout, MermaidDiagram.Failure>?
    @ViewState private var width: CGFloat = 0
    @ViewState private var camera = MermaidCamera()
    @ViewState private var owner = WorkspacePresentation()
    @ViewState private var panel: NSSavePanel?
    @ViewState private var failed = false
    @ViewState private var copyFailed = false
    @ViewState private var saved = false
    @GestureState private var drag = CGSize.zero
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch result {
            case .success(let layout):
                if layout.simplePath == nil || expanded {
                    controls(layout)
                        .padding(.horizontal, 10).padding(.top, 6)
                }
                interactive(graphic(layout), layout: layout)
            case .failure(let issue):
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: reason(issue)).desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(verbatim: reason(issue)))
                    interactive(code.focusable(), layout: nil)
                }
                .padding(12)
            case nil:
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 80)
            }
            if copyFailed {
                Text(verbatim: L10n.text("Couldn’t copy the source. Check access.", id: "mermaid.copyFailed"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopWarning()).padding([.horizontal, .bottom], 10)
            } else if failed {
                Text(verbatim: L10n.text("Could not export. Check access and choose a new filename.", id: "mermaid.exportFailed"))
                    .desktopUIFont(.caption).foregroundStyle(.secondary).padding([.horizontal, .bottom], 10)
            } else if saved, !expanded, case .success(let layout) = result, layout.simplePath != nil {
                Text(verbatim: L10n.text("PNG saved", id: "mermaid.saved")).desktopUIFont(.caption).padding([.horizontal, .bottom], 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface.color)
        .background { WorkspaceWindowAnchor(owner: owner) }
        .clipShape(.rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.edge.color) }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .task(id: source) {
            cancel()
            result = nil
            camera = MermaidCamera()
            failed = false
            copyFailed = false
            saved = false
            let output = await Self.prepare(source)
            guard !Task.isCancelled else { return }
            result = output
        }
        .onDisappear { cancel() }
    }

    @concurrent private static func prepare(_ source: String) async -> Result<MermaidLayout, MermaidDiagram.Failure> {
        do { return .success(MermaidLayout(try MermaidDiagram.parse(source))) }
        catch { return .failure(error) }
    }

    private var fitTitle: String { L10n.text("Fit diagram", id: "mermaid.fit") }
    private var zoomInTitle: String { L10n.text("Zoom in", id: "mermaid.zoomIn") }
    private var zoomOutTitle: String { L10n.text("Zoom out", id: "mermaid.zoomOut") }
    private var exportTitle: String { L10n.text("Export PNG…", id: "mermaid.export") }

    private func controls(_ layout: MermaidLayout) -> some View {
        SettingsActions(alignment: .trailing) {
            HStack(spacing: 4) {
                action(zoomOutTitle, "minus.magnifyingglass") { camera.zoom(0.8) }
                action(fitTitle, "arrow.down.right.and.arrow.up.left") { camera = MermaidCamera() }
                action(zoomInTitle, "plus.magnifyingglass") { camera.zoom(1.25) }
            }
            Button(saved ? L10n.text("PNG saved", id: "mermaid.saved") : exportTitle) { export(layout) }
                .disabled(panel != nil)
                .accessibilityLabel(Text(verbatim: exportTitle))
        }
    }

    // Fences already own a copy command. For structured diagrams one set
    // of actions serves both the contextual menu and the VoiceOver rotor.
    @ViewBuilder private func actions(_ layout: MermaidLayout?) -> some View {
        if offersSourceCopy {
            Button(L10n.text("Copy source", id: "mermaid.copy"), action: copySource)
        }
        if let layout, layout.simplePath != nil, !expanded {
            Button(zoomOutTitle) { camera.zoom(0.8) }
            Button(fitTitle) { camera = MermaidCamera() }
            Button(zoomInTitle) { camera.zoom(1.25) }
            Button(exportTitle) { export(layout) }.disabled(panel != nil)
        }
    }

    private func interactive(_ content: some View, layout: MermaidLayout?) -> some View {
        content
            .contextMenu { actions(layout) }
            .accessibilityActions { actions(layout) }
            .onKeyPress(keys: ["c", "+", "=", "-", "0"], phases: .down) { key in
                if key.key == "c", key.modifiers == .command, offersSourceCopy, layout != nil {
                    copySource()
                    return .handled
                }
                guard layout != nil, key.modifiers.subtracting(.shift).isEmpty else { return .ignored }
                switch key.key {
                case "+", "=": camera.zoom(1.25)
                case "-": camera.zoom(0.8)
                case "0": camera = MermaidCamera()
                default: return .ignored
                }
                return .handled
            }
    }

    private func copySource() {
        failed = false
        copyFailed = !Self.copy(source, to: .general, canExport: canExport)
    }

    static func copy(_ source: String, to board: NSPasteboard, canExport: () -> Bool) -> Bool {
        guard canExport() else { return false }
        board.clearContents()
        return board.setString(source, forType: .string)
    }

    private func action(_ name: String, _ symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol).frame(width: 24, height: 24).contentShape(Rectangle())
        }.buttonStyle(DesktopIconButtonStyle()).desktopUIFont(.body)
            .accessibilityLabel(Text(verbatim: name)).help(name)
    }

    private var code: some View {
        let metrics = ChatReadingMetrics(typography)
        let spacing = ChatReadingMetrics.extraLineSpacing(
            font: .monospacedSystemFont(ofSize: metrics.codeSize, weight: .regular), target: metrics.codeLineHeight)
        let lines = source.lazy.filter(\.isNewline).prefix(32).count + 1
        let height = min(expanded ? 600 : 320, ceil(metrics.codeLineHeight * CGFloat(lines)) + 14)
        let plain = Text(verbatim: source).desktopCodeFont().lineSpacing(spacing).fixedSize().padding(.vertical, 6)
        return ScrollView([.horizontal, .vertical]) {
            if canExport() { plain.textSelection(.enabled) } else { plain }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
    }

    private func graphic(_ original: MermaidLayout) -> some View {
        let scale = ChatReadingMetrics(typography).scale
        let layout = original.forReading(width: width, scale: scale)
        let natural = ceil(layout.size.height * scale)
        let height = layout.simplePath != nil ? min(520, natural) : expanded ? 500 : min(320, max(156, natural))
        return GeometryReader { proxy in
            let size = proxy.size
            let pose = camera.pose(layout.size, viewport: size, font: typography.contentSize,
                                   drag: drag, magnification: magnification)
            MermaidGraphic(layout: layout, scale: pose.scale, viewport: size, translation: pose.translation)
                .clipShape(.rect(cornerRadius: 8))
                .contentShape(Rectangle())
                .gesture(DragGesture().updating($drag) { value, drag, _ in drag = value.translation }
                    .onEnded { camera.pan($0.translation) })
                .simultaneousGesture(MagnifyGesture().updating($magnification) { value, zoom, _ in
                    zoom = value.magnification
                }.onEnded { camera.zoom($0.magnification) })
        }
        .frame(height: height)
        .focusable()
        .onMoveCommand { direction in
            switch direction {
            case .up: camera.pan(CGSize(width: 0, height: 42))
            case .down: camera.pan(CGSize(width: 0, height: -42))
            case .left: camera.pan(CGSize(width: 42, height: 0))
            case .right: camera.pan(CGSize(width: -42, height: 0))
            default: break
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: Self.accessibleDiagram(layout.diagram)))
        .accessibilityHint(Text(verbatim: L10n.text("Drag or use arrows to pan. Use + and − to zoom, 0 to fit.", id: "mermaid.hint")))
    }

    static func accessibleDiagram(_ diagram: MermaidDiagram,
                                  language: AppLanguage = DesktopLocalization.shared.language) -> String {
        let path = diagram.simplePath
        let order = path ?? Array(diagram.nodes.indices)
        let nodes = order.map { index in
            let node = diagram.nodes[index]
            guard let group = node.group else { return node.label }
            return L10n.text("\(diagram.groups[group]), \(node.label)", id: "mermaid.group", language: language)
        }
        let kind = switch diagram.kind {
        case .flow: L10n.text("Flowchart", id: "mermaid.flow", language: language)
        case .sequence: L10n.text("Sequence diagram", id: "mermaid.sequence", language: language)
        case .architecture: L10n.text("Architecture diagram", id: "mermaid.architecture", language: language)
        }
        if path != nil, let first = nodes.first {
            let steps = nodes.dropFirst().reduce(first) { previous, next in
                L10n.text("\(previous) then \(next)", id: "mermaid.path", language: language)
            }
            return kind + "\n" + steps
        }
        let edges = diagram.edges.enumerated().map { i, edge in
            let section = diagram.sections.first(where: { $0.first == i }).map { $0.title + "\n" } ?? ""
            let from = diagram.nodes[edge.from].label
            let to = diagram.nodes[edge.to].label
            let relation = switch (edge.startArrow, edge.endArrow) {
            case (true, true):
                L10n.text("\(from) connects both ways to \(to)", id: "mermaid.both", language: language)
            case (true, false):
                L10n.text("\(from) receives from \(to)", id: "mermaid.receives", language: language)
            case (false, true):
                L10n.text("\(from) to \(to)", id: "mermaid.sends", language: language)
            case (false, false):
                L10n.text("\(from) connects to \(to)", id: "mermaid.connects", language: language)
            }
            return section + relation + (edge.label.isEmpty ? "" : " " + edge.label)
        }
        return ([kind] + nodes + edges).joined(separator: "\n")
    }

    private func reason(_ error: MermaidDiagram.Failure) -> String {
        let detail = switch error.reason {
        case .header: L10n.text("Use flowchart, sequenceDiagram or architecture-beta.", id: "mermaid.header")
        case .syntax: L10n.text("Unsupported Mermaid syntax.", id: "mermaid.syntax")
        case .unsafe: L10n.text("Links, markup and active content are disabled.", id: "mermaid.unsafe")
        case .limit: L10n.text("Diagram or label exceeds the limit.", id: "mermaid.limit")
        case .unclosed: L10n.text("Check the closing bracket or end statement.", id: "mermaid.unclosed")
        case .missing: L10n.text("Check the node and group declarations.", id: "mermaid.missing")
        }
        let line = error.line.formatted(.number.locale(L10n.locale))
        return L10n.text("Line \(line)\n\(detail)", id: "mermaid.failure")
    }

    private func cancel() {
        let picker = panel
        panel = nil
        picker?.cancel(nil)
    }

    private func export(_ layout: MermaidLayout) {
        copyFailed = false
        saved = false
        guard panel == nil, canExport(), let parent = owner.window,
              parent.isVisible, parent.attachedSheet == nil else { failed = true; return }
        let choice = ReadingExport(basename: "Diagram", suffix: "png", scope: L10n.text("Full diagram as PNG", id: "mermaid.scope"))
        let picker = choice.panel()
        panel = picker
        failed = false
        picker.beginSheetModal(for: parent) { response in
            guard panel === picker else { return }
            panel = nil
            guard response == .OK, owner.window === parent, let url = picker.url else { return }
            guard parent.isVisible, choice.accepts(url), canExport(),
                  let png = MermaidGraphic.png(layout, scheme: scheme, accent: accent)
            else { failed = true; return }
            do { try PlotExport.write(png, to: url); saved = true }
            catch { failed = true }
        }
    }
}

struct MermaidCamera {
    private(set) var factor: CGFloat = 1
    private(set) var offset: CGSize = .zero

    mutating func zoom(_ multiplier: CGFloat) {
        let next = min(32, max(0.5, factor * multiplier))
        offset = CGSize(width: offset.width * next / factor, height: offset.height * next / factor)
        factor = next
    }

    mutating func pan(_ delta: CGSize) {
        offset.width += delta.width
        offset.height += delta.height
    }

    func pose(_ image: CGSize, viewport: CGSize, font: CGFloat, drag: CGSize = .zero,
              magnification: CGFloat = 1) -> (scale: CGFloat, translation: CGSize) {
        var fit = min(font / 16, viewport.width / image.width, viewport.height / image.height)
        // A rounded-up ratio can otherwise turn a fitted axis into a
        // pannable one and make centering depend on the previous offset.
        if image.width * fit > viewport.width || image.height * fit > viewport.height {
            fit = fit.nextDown
        }
        let scale = min(5, fit * min(32, max(0.5, factor * magnification)))
        func position(_ extent: CGFloat, within available: CGFloat, offset: CGFloat) -> CGFloat {
            let margin = (available - extent * scale) / 2
            guard margin < 0 else { return margin }
            return min(0, max(2 * margin, margin + offset))
        }
        return (scale, CGSize(width: position(image.width, within: viewport.width, offset: offset.width + drag.width),
                              height: position(image.height, within: viewport.height, offset: offset.height + drag.height)))
    }
}
