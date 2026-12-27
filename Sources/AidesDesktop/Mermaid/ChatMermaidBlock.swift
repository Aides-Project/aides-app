import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ChatMermaidBlock: View {
    let context: ChatBlockContext

    var body: some View {
        if let source = context.block.text, !source.isEmpty,
           context.block.payload == nil, context.block.artifact == nil {
            ChatMermaidView(source: source, expanded: context.isExpanded, canExport: { context.isCurrent })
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
    var canExport: @MainActor () -> Bool = { true }

    @Environment(\.desktopTypography) private var typography
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var scheme
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopAccent) private var accent
    @ViewState private var result: Result<MermaidLayout, MermaidDiagram.Failure>?
    @ViewState private var showSource = false
    @ViewState private var camera = MermaidCamera()
    @ViewState private var panel: NSSavePanel?
    @ViewState private var failed = false
    @ViewState private var copyFailed = false
    @ViewState private var saved = false
    @GestureState private var drag = CGSize.zero
    @GestureState private var magnification: CGFloat = 1

    private func label(_ english: String, _ chinese: String) -> String {
        locale.language.languageCode?.identifier == "zh" ? chinese : english
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch result {
            case .success(let layout):
                ViewThatFits(in: .horizontal) {
                    HStack { mode; Spacer(minLength: 6); controls(layout) }
                    VStack(alignment: .leading) { mode; controls(layout) }
                }
                if showSource { code } else { graphic(layout) }
            case .failure(let issue):
                HStack {
                    Text(verbatim: reason(issue)).desktopUIFont(.callout)
                    Spacer()
                    copy
                }
                code
            case nil:
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 252)
            }
            if copyFailed {
                Text(verbatim: label("Couldn’t copy the source. Check access.", "无法复制源码，请检查访问权限。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
            } else if failed {
                Text(verbatim: label("Could not export. Check access and choose a new filename.",
                                     "导出失败，请检查访问权限并选择新文件名。"))
                    .desktopUIFont(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(palette.shade.color, in: .rect(cornerRadius: 12))
        .task(id: source) {
            cancel()
            result = nil
            camera = MermaidCamera()
            showSource = false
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

    private var mode: some View {
        let title = showSource ? label("Show diagram", "查看图解") : label("Show source", "查看源码")
        return Button {
            showSource.toggle()
        } label: {
            Label(title, systemImage: showSource ? "point.3.connected.trianglepath.dotted" : "chevron.left.forwardslash.chevron.right")
        }
        .desktopLink()
        .desktopUIFont(.callout)
        .fixedSize()
        .accessibilityLabel(Text(verbatim: title))
    }

    private func controls(_ layout: MermaidLayout) -> some View {
        SettingsActions {
            HStack(spacing: 4) {
                if !showSource {
                    action(label("Zoom out", "缩小"), "minus.magnifyingglass") { camera.zoom(0.8) }
                    action(label("Fit diagram", "适应窗口"), "arrow.down.right.and.arrow.up.left") {
                        camera = MermaidCamera()
                    }
                    action(label("Zoom in", "放大"), "plus.magnifyingglass") { camera.zoom(1.25) }
                }
                copy
            }
            Button(saved ? label("PNG saved", "已保存 PNG") : label("Export PNG…", "导出 PNG…")) { export(layout) }
                .disabled(panel != nil)
        }
    }

    private var copy: some View {
        action(label("Copy Mermaid source", "复制 Mermaid 源码"), "doc.on.doc") {
            failed = false
            guard canExport() else { copyFailed = true; return }
            let board = NSPasteboard.general
            board.clearContents()
            copyFailed = !board.setString(source, forType: .string)
        }
    }

    private func action(_ name: String, _ symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol).frame(width: 24, height: 24).contentShape(Rectangle())
        }.buttonStyle(DesktopIconButtonStyle()).desktopUIFont(.body)
            .accessibilityLabel(Text(verbatim: name)).help(name)
    }

    private var code: some View {
        ScrollView([.horizontal, .vertical]) {
            Text(verbatim: source).desktopCodeFont().textSelection(.enabled)
                .fixedSize().padding(.vertical, 6)
        }.frame(maxWidth: .infinity, minHeight: 84, idealHeight: expanded ? 480 : 232, maxHeight: expanded ? 600 : 320)
    }

    private func graphic(_ layout: MermaidLayout) -> some View {
        GeometryReader { proxy in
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
                .accessibilityLabel(Text(verbatim: accessibleDiagram(layout.diagram)))
                .accessibilityHint(Text(verbatim: label("Drag or use arrow keys to pan.", "拖动或按方向键平移。")))
        }.frame(height: expanded ? 500 : min(320, max(156, layout.size.height)))
    }

    private func accessibleDiagram(_ diagram: MermaidDiagram) -> String {
        let nodes = diagram.nodes.map { node in
            if let group = node.group { return diagram.groups[group] + label(", ", "，") + node.label }
            return node.label
        }
        let edges = diagram.edges.map { edge in
            let connector = edge.startArrow
                ? (edge.endArrow ? " ↔ " : " ← ")
                : (edge.endArrow ? " → " : " — ")
            return diagram.nodes[edge.from].label + connector + diagram.nodes[edge.to].label + " " + edge.label
        }
        return (["Mermaid"] + nodes + edges).joined(separator: "\n")
    }

    private func reason(_ error: MermaidDiagram.Failure) -> String {
        let prefix = label("Line \(error.line)\n", "第 \(error.line) 行\n")
        let detail = switch error.reason {
        case .header: label("Use flowchart, sequenceDiagram or architecture-beta.", "支持流程图、时序图和架构图。")
        case .syntax: label("Unsupported Mermaid syntax.", "暂不支持这种 Mermaid 语法。")
        case .unsafe: label("Links, markup and active content are disabled.", "已禁用外链、标记与活动内容。")
        case .limit: label("Diagram or label exceeds the limit.", "图解或标签超出限制。")
        case .unclosed: label("Check the closing bracket or end statement.", "请检查闭合括号或 end 语句。")
        case .missing: label("Check the node and group declarations.", "请检查节点和分组声明。")
        }
        return prefix + detail
    }

    private func cancel() {
        let picker = panel
        panel = nil
        picker?.cancel(nil)
    }

    private func export(_ layout: MermaidLayout) {
        copyFailed = false
        saved = false
        guard panel == nil, canExport(), let parent = NSApp.keyWindow,
              parent.isVisible, parent.attachedSheet == nil else { failed = true; return }
        let choice = ReadingExport(basename: "Diagram", suffix: "png", scope: label("Full diagram as PNG", "完整图解（PNG）"))
        let picker = choice.panel()
        panel = picker
        failed = false
        picker.beginSheetModal(for: parent) { response in
            guard panel === picker else { return }
            panel = nil
            guard response == .OK, let url = picker.url else { return }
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
        let fit = min(font / 16, viewport.width / image.width, viewport.height / image.height)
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
