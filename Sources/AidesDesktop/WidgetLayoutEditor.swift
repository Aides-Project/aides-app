import AidesCore
import AppKit
import SwiftUI

/// Menu, keyboard and accessibility actions use the same one-cell movement.
enum WidgetStep: String, CaseIterable {
    case up, down, left, right

    var title: String {
        switch self {
        case .up: ccText("Move up", "向上移动")
        case .down: ccText("Move down", "向下移动")
        case .left: ccText("Move left", "向左移动")
        case .right: ccText("Move right", "向右移动")
        }
    }

    static func shortcut(_ key: KeyEquivalent, modifiers: EventModifiers) -> Self? {
        // Function and numeric-pad bits can accompany hardware arrow events.
        guard modifiers.intersection([.command, .option, .shift, .control]) == [.command, .option] else { return nil }
        switch key {
        case .upArrow: return .up
        case .downArrow: return .down
        case .leftArrow: return .left
        case .rightArrow: return .right
        default: return nil
        }
    }

    func target(_ item: WidgetGridItem, columns: Int) -> WidgetGridPosition? {
        guard !item.hidden, var point = item.position, WidgetGrid.columnRange.contains(columns),
              (0...(columns - item.size.columns)).contains(point.column),
              (0...(WidgetGrid.maxRows - item.size.rows)).contains(point.row) else { return nil }
        switch self {
        case .up: point.row -= 1
        case .down: point.row += 1
        case .left: point.column -= 1
        case .right: point.column += 1
        }
        guard point.column >= 0, point.column + item.size.columns <= columns,
              point.row >= 0, point.row + item.size.rows <= WidgetGrid.maxRows else { return nil }
        return point
    }
}

/// Capture the revision when the controls are built. A menu may stay open
/// across a remote change; never retarget its command to the newer layout.
@MainActor
struct WidgetLayoutCommands {
    let layout: WidgetLayoutQueue
    let item: WidgetGridItem
    let token: UUID

    init(layout: WidgetLayoutQueue, item: WidgetGridItem) {
        self.layout = layout
        self.item = item
        token = layout.token
    }

    var current: Bool {
        !item.hidden && item.position != nil && layout.token == token && layout.grid?[item.id] == item
    }

    var editable: Bool {
        current && layout.canEdit && !layout.busy && !layout.isPlacing(item.id)
    }

    func target(_ direction: WidgetStep) -> WidgetGridPosition? {
        guard editable, let grid = layout.grid else { return nil }
        return direction.target(item, columns: grid.columns)
    }

    func move(_ direction: WidgetStep) -> Bool {
        guard let target = target(direction) else { return false }
        return layout.move(item.id, to: target, token: token)
    }

    func resize(_ size: WidgetGridSize) -> Bool {
        editable && item.size != size && layout.resize(item.id, to: size)
    }

    func hide() -> Bool {
        editable && layout.hide(item.id)
    }

    func rename(_ name: String) -> Bool {
        editable && WidgetLayoutSnapshot.validName(name) && layout.rename(item.id, to: name)
    }
}

extension View {
    func widgetLayoutActions(layout: WidgetLayoutQueue, item: WidgetGridItem, title: String,
                             configure: @escaping () -> Void) -> some View {
        modifier(WidgetLayoutActions(commands: WidgetLayoutCommands(layout: layout, item: item),
                                     title: title, configure: configure))
    }
}

private struct WidgetLayoutActions: ViewModifier {
    let commands: WidgetLayoutCommands
    let title: String
    let configure: () -> Void
    @Environment(\.widgetReveal) private var reveal
    @Environment(\.desktopPalette) private var palette
    @Environment(\.appearsActive) private var active
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovered = false
    @ViewState private var draft: WidgetNameDraft?
    @FocusState private var focused: Bool
    @AccessibilityFocusState private var reading: Bool

    private var item: WidgetGridItem { commands.item }
    private var shown: Bool { active && enabled && (hovered || focused || reading) }
    private var description: String {
        let size = WidgetGalleryCard.specification(item.size)
        guard let p = item.position else { return size }
        return ccText("\(size), row \(p.row + 1), column \(p.column + 1)",
                      "\(size)，第 \(p.row + 1) 行，第 \(p.column + 1) 列")
    }

    func body(content: Content) -> some View {
        content
            .contextMenu { actions }
            .overlay(alignment: .topTrailing) { menu.padding(8) }
            .onHover { hovered = $0 }
            .onChange(of: active) { if !active { hovered = false } }
            .managementFocusRestore(coveredBy: draft != nil)
            .sheet(item: $draft) { draft in
                WidgetNameEditor(draft: draft)
            }
    }

    private var menu: some View {
        let label = ccText("Widget actions for \(title)", "「\(title)」的小组件操作")
        return Menu {
            actions
        } label: {
            Image(systemName: "ellipsis")
                .desktopUIFont(.body, weight: .medium)
                .foregroundStyle(palette.glyph.color)
                .frame(width: 28, height: 28)
                .background(palette.surface.color, in: .circle)
                .overlay { if focused || reading { Circle().strokeBorder(palette.focus) } }
                .contentShape(.circle)
                .opacity(shown ? 1 : 0)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .allowsHitTesting(shown)
        .focusable(true)
        .focusEffectDisabled()
        .focused($focused)
        .accessibilityFocused($reading)
        .accessibilityIdentifier("widget-actions-" + item.id)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityValue(Text(verbatim: description))
        .accessibilityActions { actions }
        .help(label + "\n" + ccText("Move one cell with ⌘⌥ and an arrow key.", "按 ⌘⌥ 和方向键移动一格。"))
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], phases: .down) { key in
            guard focused, active, enabled, draft == nil,
                  !(NSApp.keyWindow?.firstResponder is NSTextView),
                  let step = WidgetStep.shortcut(key.key, modifiers: key.modifiers) else { return .ignored }
            move(step)
            return .handled
        }
    }

    @ViewBuilder private var actions: some View {
        Button(ccText("Manage features…", "管理功能…")) {
            if commands.current { configure() }
        }
        if commands.layout.editable {
            Button(ccText("Rename widget…", "重命名小组件…")) {
                if commands.editable { draft = WidgetNameDraft(commands: commands, title: title) }
            }
            .disabled(!commands.editable)
            Divider()
            ForEach(WidgetGridSize.allCases, id: \.self) { size in
                Button {
                    if commands.resize(size) { revealCurrentPosition() }
                } label: {
                    let name = WidgetGalleryCard.specification(size)
                    if size == item.size {
                        Label(name, systemImage: "checkmark")
                    } else {
                        Text(verbatim: name)
                    }
                }
                .disabled(size == item.size || !commands.editable)
                .accessibilityIdentifier("widget-size-" + size.rawValue + "-" + item.id)
            }
            Divider()
            ForEach(WidgetStep.allCases, id: \.self) { step in
                Button(step.title) { move(step) }
                    .disabled(commands.target(step) == nil)
                    .accessibilityIdentifier("move-widget-" + step.rawValue + "-" + item.id)
            }
            Divider()
            Button(ccText("Remove from Dashboard", "从仪表板移除")) { _ = commands.hide() }
                .disabled(!commands.editable)
                .accessibilityHint(ccText("Keeps your data, access and component.", "保留组件、授权和数据。"))
                .accessibilityIdentifier("hide-widget-" + item.id)
        }
    }

    private func move(_ step: WidgetStep) {
        if commands.move(step) { revealCurrentPosition() }
    }

    private func revealCurrentPosition() {
        guard let moved = commands.layout.grid?[item.id], let position = moved.position else { return }
        reveal(position, moved.size)
    }
}

@MainActor
struct WidgetNameDraft: Identifiable {
    let id = UUID()
    let commands: WidgetLayoutCommands
    let title: String
    let original: String

    init(commands: WidgetLayoutCommands, title: String) {
        self.commands = commands
        self.title = title
        original = commands.layout.name(commands.item.id)
    }

    func canSave(_ name: String) -> Bool {
        commands.editable && name.trimmed != original && WidgetLayoutSnapshot.validName(name)
    }
}

private struct WidgetNameEditor: View {
    let draft: WidgetNameDraft
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @ViewState private var text: String
    @ViewState private var saving = false
    @ViewState private var discard = false

    init(draft: WidgetNameDraft) {
        self.draft = draft
        _text = ViewState(initialValue: draft.original)
    }

    private var layout: WidgetLayoutQueue { draft.commands.layout }
    private var binding: String { draft.commands.item.id }
    private var dirty: Bool { text != draft.original }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ccText("Rename widget", "重命名小组件")).desktopUIFont(.title3, weight: .semibold)
            Text(verbatim: draft.title).lineLimit(2)
            TextField(L10n.text("Display name"), text: $text)
                .desktopInput().focused($focused).disabled(saving)
                .accessibilityIdentifier("widget-name")
            if saving {
                ProgressView().controlSize(.small)
            } else if !draft.commands.current {
                Text(layout.message ?? ccText("The dashboard changed. Reopen this widget to rename it.",
                                              "仪表板已变化，请重新打开此小组件再改名。"))
                    .foregroundStyle(DesktopWarning())
            } else if !WidgetLayoutSnapshot.validName(text) {
                Text(ccText("Use a single line of up to 80 characters.", "请使用不超过 80 个字符的单行名称。"))
                    .foregroundStyle(DesktopWarning())
            } else {
                Text(ccText("Leave blank to use the default name on all devices in this Area.",
                            "留空后，此领域在所有设备上都会使用默认名称。"))
                    .foregroundStyle(DesktopSecondary())
            }
            HStack {
                Spacer()
                Button(L10n.text("Cancel"), action: leave)
                    .buttonStyle(.desktopFlat).keyboardShortcut(.cancelAction).disabled(saving)
                Button(L10n.text("Save"), action: save)
                    .buttonStyle(.desktopFlatProminent).keyboardShortcut(.defaultAction)
                    .disabled(saving || !draft.canSave(text))
            }
        }
        .desktopUIFont(.body)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 340)
        .padding(20)
        .onAppear { focused = true }
        .onChange(of: saving && !layout.pending.contains(binding)) { _, complete in
            guard complete else { return }
            saving = false
            if layout.message == nil && layout.name(binding) == text.trimmed { dismiss() }
        }
        .interactiveDismissDisabled(dirty || saving || discard)
        .windowDismissBehavior(dirty || saving || discard ? .disabled : .automatic)
        .modalBackdropDismiss(disabled: saving || discard) { leave() }
        .alert(L10n.text("Discard unsaved changes?"), isPresented: $discard) {
            Button(L10n.text("Keep editing"), role: .cancel) { focused = true }
            Button(L10n.text("Discard changes"), role: .destructive) { dismiss() }
        }
    }

    private func leave() {
        guard !saving, !discard else { return }
        if dirty { discard = true } else { dismiss() }
    }

    private func save() {
        guard !saving, !discard, draft.canSave(text),
              (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
        saving = draft.commands.rename(text)
    }
}
