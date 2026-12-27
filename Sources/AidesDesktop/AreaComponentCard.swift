import AidesCore
import SwiftUI

enum AreaCardGridMetrics {
    static let spacing: CGFloat = 12

    static func minimumWidth(font: CGFloat) -> CGFloat {
        // Fit two columns at the standard 680 pt content width, including 15 pt UI.
        308 + max(0, font - 13) * 12 + max(0, font - 15) * 14
    }

    static func sources(for installations: [ComponentJSON]) -> [String: String] {
        var labels = [String: String]()
        for group in Dictionary(grouping: installations, by: \.componentName).values where group.count > 1 {
            for (label, matches) in Dictionary(grouping: group, by: \.sourceLabel) {
                for item in matches {
                    labels[item.fieldID] = matches.count == 1 ? label : label + "\n" + item.fieldID
                }
            }
        }
        return labels
    }
}

private extension EnvironmentValues {
    @Entry var areaCardSources: [String: String] = [:]
}

struct AreaCardGrid<Content: View>: View {
    var installations: [ComponentJSON] = []
    @ViewBuilder let content: () -> Content
    @Environment(\.desktopTypography) private var typography

    var body: some View {
        let width = AreaCardGridMetrics.minimumWidth(font: typography.uiSize)
        let gap = AreaCardGridMetrics.spacing
        LazyVGrid(columns: [GridItem(.adaptive(minimum: width), spacing: gap, alignment: .top)],
                  spacing: gap, content: content)
            .environment(\.areaCardSources, AreaCardGridMetrics.sources(for: installations))
    }
}

enum AreaCardCapability: String, CaseIterable {
    case connector, skill, view, widget

    static func list(in installation: ComponentJSON) -> [Self] {
        let kinds = Set(ComponentSettingsEntry.list(in: installation).map(\.kind))
        return allCases.filter { kinds.contains($0.rawValue) }
    }

    var title: String {
        switch self {
        case .connector: ccText("Connector", "连接器")
        case .skill: ccText("Skill", "技能")
        case .view: ccText("View", "视图")
        case .widget: ccText("Widget", "小组件")
        }
    }
}

/// Preserve whole labels and wrap only between them.
struct AreaCardTags: Layout {
    static func frames(_ sizes: [CGSize], width: CGFloat) -> [CGRect] {
        var x: CGFloat = 0, y: CGFloat = 0, bottom: CGFloat = 0
        return sizes.map { size in
            if x > 0, x + size.width > width {
                x = 0
                y = bottom + 4
            }
            let frame = CGRect(x: x, y: y, width: size.width, height: size.height)
            x = frame.maxX + 4
            bottom = max(bottom, frame.maxY)
            return frame
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = Self.frames(subviews.map { $0.sizeThatFits(.unspecified) }, width: proposal.width ?? .infinity)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = Self.frames(subviews.map { $0.sizeThatFits(.unspecified) }, width: bounds.width)
        for (view, frame) in zip(subviews, frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

struct AreaComponentCard: View {
    enum Mode {
        case member(workspace: Workspace, area: Area, client: ComponentClient, settings: () -> Void, removed: () -> Void)
        case candidate(added: Bool, busy: Bool, enabled: Bool, add: () -> Void)
    }

    let item: ComponentJSON
    let mode: Mode
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @Environment(\.areaCardSources) private var sources
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var active
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovering = false
    private enum Control: Hashable { case remove, settings, add }
    @FocusState private var focus: Control?
    @AccessibilityFocusState private var reader: Control?

    private var name: String {
        [item.componentName, sources[item.fieldID]].compactMap { $0 }.joined(separator: "\n")
    }

    private var revealed: Bool {
        active && enabled && (hovering || focus != nil || reader != nil)
    }

    var body: some View {
        switch mode {
        case let .member(workspace, area, client, settings, removed):
            AreaComponentRemovalControl(client: client, area: area, item: item, workspace: workspace, onRemoved: removed) {
                remove, canRemove in
                member(area: area, settings: settings, canManage: !client.busy && ComponentUpdateHost.current(workspace) != nil,
                       remove: remove, canRemove: canRemove)
            }
        case let .candidate(added, busy, available, add):
            candidate(added: added, busy: busy, available: available, add: add)
        }
    }

    private func card<Details: View, Actions: View>(
        openSettings: (() -> Void)? = nil,
        @ViewBuilder details: () -> Details,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let focused = active && (focus != nil || reader != nil)
        return HStack(spacing: 8) {
            let labels = HStack(spacing: 12) {
                InstalledComponentIcon(item: item, size: 32, kind: "color")
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: item.componentName).desktopUIFont(.body, weight: .medium)
                    if let source = sources[item.fieldID] {
                        Text(verbatim: source).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    }
                    details()
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(.rect)
            .accessibilityElement(children: .combine)
            if let openSettings {
                // Keep the card body and the destructive hit target as siblings.
                labels.onTapGesture { if enabled { openSettings() } }
            } else {
                labels
            }
            actions()
        }
        .frame(minHeight: 3.9 * typography.uiSize + 12)
        .padding(14)
        .foregroundStyle(palette.text.color)
        .background(palette.surface.mix(palette.text, 0.06).color, in: shape)
        .overlay {
            shape.strokeBorder(focused ? palette.focus : palette.text.color.opacity(palette.increased ? 0.55 : 0.10),
                               lineWidth: focused || palette.increased ? 1.5 : 1).allowsHitTesting(false)
        }
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .onChange(of: active) { if !active { hovering = false } }
    }

    private func member(area: Area, settings: @escaping () -> Void, canManage: Bool,
                        remove: @escaping () -> Void, canRemove: Bool) -> some View {
        let settingsLabel = ccText("Settings for \(name) in \(area.name)", "「\(area.name)」中「\(name)」的设置")
        let removeLabel = ccText("Remove \(name) from \(area.name)", "从「\(area.name)」移除「\(name)」")
        let capabilities = AreaCardCapability.list(in: item)
        return card(openSettings: canManage ? settings : nil) {
            if !capabilities.isEmpty {
                AreaCardTags {
                    ForEach(capabilities, id: \.self) { kind in
                        Text(verbatim: kind.title)
                            .desktopUIFont(.caption, weight: .regular)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(palette.surface.color, in: .rect(cornerRadius: 5))
                    }
                }
            }
            if !item.canJoinArea || item.flag("upgradeClient") || item["manifest"]?.objectValue == nil {
                let message = item.canJoinArea && !item.flag("upgradeClient")
                    ? ccText("Manifest unavailable.", "无法读取组件清单。") : item.componentSummary
                Text(verbatim: message).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
        } actions: {
            HStack(spacing: 2) {
                memberButton(.remove, title: removeLabel, available: canRemove, action: remove)
                memberButton(.settings, title: settingsLabel, available: canManage, action: settings)
            }
        }
        .contextMenu {
            Button(settingsLabel, action: settings).disabled(!canManage)
            Button(removeLabel, role: .destructive, action: remove).disabled(!canRemove)
        }
    }

    private func memberButton(_ control: Control, title: String, available: Bool,
                              action: @escaping () -> Void) -> some View {
        let remove = control == .remove
        return Button(role: remove ? .destructive : nil, action: action) {
            glyph(remove ? "xmark" : "gearshape", color: remove ? palette.deletion : palette.glyph.color,
                  control: control)
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .allowsHitTesting(revealed && available)
        .focusable(available && enabled)
        .focusEffectDisabled()
        .focused($focus, equals: control)
        .accessibilityFocused($reader, equals: control)
        .accessibilityIdentifier((remove ? "context-remove-" : "area-manage-") + item.fieldID)
        .accessibilityLabel(title)
        .help(remove ? ccText("Remove", "移除") : ccText("Settings", "设置"))
        .onKeyPress(keys: [.return, .space], phases: .down) { key in
            guard enabled, active, available, key.modifiers.isEmpty, focus == control else { return .ignored }
            action()
            return .handled
        }
    }

    private func glyph(_ symbol: String, color: Color, control: Control) -> some View {
        let side = typography.controlHeight(30)
        let highlighted = focus == control || reader == control
        return Image(systemName: symbol)
            .desktopUIFont(.title3, weight: .medium)
            .foregroundStyle(color)
            .frame(width: side, height: side)
            .background(highlighted ? palette.selection.background : palette.surface.color, in: .circle)
            .overlay { if highlighted { Circle().strokeBorder(palette.focus) } }
            .contentShape(.rect)
            .opacity(revealed ? 1 : 0)
            .animation(revealed && !reduceMotion ? .easeOut(duration: 0.12) : nil, value: revealed)
    }

    private func candidate(added: Bool, busy: Bool, available: Bool, add: @escaping () -> Void) -> some View {
        let allowed = available && item.canJoinArea && !added && !busy
        return card {
            Text(verbatim: item.componentSummary)
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).lineLimit(2)
                .help(name + "\n" + item.componentSummary)
        } actions: {
            ZStack {
                Text(verbatim: ccText("Added", "已添加"))
                    .desktopUIFont(.caption, weight: .medium).foregroundStyle(palette.link)
                    .opacity(added ? 1 : 0).accessibilityHidden(!added)
                if !added && busy {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(ccText("Adding \(name)", "正在添加「\(name)」"))
                } else if allowed {
                    Button(action: add) {
                        glyph("plus", color: palette.link, control: .add)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .allowsHitTesting(revealed)
                    .accessibilityFocused($reader, equals: .add)
                    .accessibilityLabel(ccText("Add \(name) to this Area", "将「\(name)」添加到此领域"))
                    .accessibilityIdentifier("add-" + item.fieldID)
                    .help(ccText("Add", "添加"))
                }
            }
            .frame(minWidth: typography.controlHeight(30), minHeight: typography.controlHeight(30))
            .fixedSize()
        }
        // The key view survives the transition from Add to progress to Added.
        .focusable(true)
        .focusEffectDisabled()
        .focused($focus, equals: .add)
        .onKeyPress(keys: [.return, .space], phases: .down) { key in
            guard active, enabled, allowed, key.modifiers.isEmpty, focus == .add else { return .ignored }
            add()
            return .handled
        }
        .contextMenu {
            if allowed {
                Button(ccText("Add \(name) to this Area", "将「\(name)」添加到此领域"), action: add)
            }
        }
    }
}
