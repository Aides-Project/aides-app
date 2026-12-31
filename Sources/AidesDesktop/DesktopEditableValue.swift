import AppKit
import SwiftUI

/// Keep the page's binding as the only draft. The saved rollback belongs to
/// this particular press of the pencil, even if the parent redraws on input.
struct DesktopEditableField: View {
    private let title, placeholder: String
    @Binding private var text: String
    private let kind: DesktopInputKind
    private let secure: Bool
    private let lines: ClosedRange<Int>
    private let displayValue, editingHint: String?
    private let onBegin, onRevert: (() -> Void)?

    init(_ title: String, text: Binding<String>, placeholder: String = "",
         kind: DesktopInputKind = .regular, secure: Bool = false, lines: ClosedRange<Int> = 3...8,
         onBegin: (() -> Void)? = nil, displayValue: String? = nil, editingHint: String? = nil,
         onRevert: (() -> Void)? = nil) {
        self.title = title
        _text = text
        self.placeholder = placeholder
        self.kind = kind
        self.secure = secure
        self.lines = lines
        self.displayValue = displayValue
        self.editingHint = editingHint
        self.onBegin = onBegin
        self.onRevert = onRevert
    }

    var body: some View {
        DesktopEditableValue(
            title, value: secure ? text : displayValue ?? text, secure: secure, multiline: kind == .multiline, onBegin: onBegin,
            onRevert: onRevert ?? { [original = text] in
                if text != original { text = original }
            }
        ) {
            Group {
                if secure {
                    SecureField(title, text: $text, prompt: Text(verbatim: placeholder))
                } else if kind == .multiline {
                    // Use the native editor so Return inserts a newline even
                    // in a sheet with a default action. Measure with the same
                    // font and wrapping insets, then scroll at the upper bound.
                    Text(verbatim: text + "\u{200B}")
                        .lineLimit(lines)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .frame(maxWidth: .infinity)
                        .hidden()
                        .overlay(alignment: .topLeading) {
                            TextEditor(text: $text)
                            if text.isEmpty {
                                Text(verbatim: editingHint ?? placeholder)
                                    .foregroundStyle(DesktopSecondary())
                                    .padding(.horizontal, 5)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                } else {
                    TextField(title, text: $text, prompt: Text(verbatim: placeholder))
                }
            }
            .labelsHidden()
            .multilineTextAlignment(.leading)
            .desktopInput(kind)
            if let editingHint, !text.isEmpty {
                Text(verbatim: editingHint).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .padding(.top, 4)
            }
        }
    }
}

/// For a custom editor capture the original value in onRevert's capture list.
/// Keep the editor's existing desktopInput, business binding and submit action.
struct DesktopEditableValue<Editor: View>: View {
    private let title, value: String
    private let secure: Bool
    private let multiline: Bool
    private let onBegin: (() -> Void)?
    private let onRevert: () -> Void
    private let editor: () -> Editor
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var type
    @Environment(\.componentSettingsPicker) private var componentSettings
    @Environment(\.isEnabled) private var enabled
    @ViewState private var session: DesktopEditSession?
    @ViewState private var startEditing: Bool
    @FocusState private var editing: Bool
    @FocusState private var buttonFocused: Bool

    init(_ title: String, value: String, secure: Bool = false, multiline: Bool = false,
         initiallyEditing: Bool = false, onBegin: (() -> Void)? = nil, onRevert: @escaping () -> Void, @ViewBuilder editor: @escaping () -> Editor) {
        self.title = title
        self.value = value
        _startEditing = ViewState(initialValue: initiallyEditing && value.isEmpty && !secure)
        self.secure = secure
        self.multiline = multiline
        self.onBegin = onBegin
        self.onRevert = onRevert
        self.editor = editor
    }

    private let localization = DesktopLocalization.shared

    private var action: String {
        if session == nil {
            return L10n.text("Edit \(title)", id: "editor.begin", language: localization.language)
        }
        return L10n.text("Finish editing \(title)", id: "editor.end", language: localization.language)
    }

    var body: some View {
        let label = DesktopEditSession.display(value, secure: secure, language: localization.language)
        DesktopValueLayout(editing: session != nil, multiline: (multiline && (!componentSettings || session != nil)) || label.contains(where: \.isNewline),
                           minimumEditorWidth: type.uiSize * 10, componentSettings: componentSettings) {
            Text(verbatim: title)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 0) {
                if let session {
                    editor()
                        .accessibilityLabel(title)
                        .focused($editing)
                        .task {
                            // AX and keyboard activation finish moving focus to
                            // the button before the new input can request it.
                            await Task.yield()
                            guard !Task.isCancelled, self.session === session, enabled else { return }
                            session.requestedFocus = true
                            editing = true
                        }
                        .onSubmit { finish() }
                        .background {
                            DesktopEditEvents(session: session) { finish(reverting: true) }
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                } else {
                    Group {
                        if secure { Text(verbatim: label).textSelection(.disabled) }
                        else { Text(verbatim: label).textSelection(.enabled) }
                    }
                    .foregroundStyle(palette.secondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: toggle) {
                Image(systemName: session == nil ? "pencil" : "checkmark")
                    .foregroundStyle(session == nil ? palette.secondary.color : palette.link)
                    .frame(width: max(28, type.uiSize + 15), height: max(28, type.uiSize + 15))
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .focusable(true)
            .focused($buttonFocused)
            .accessibilityLabel(action)
            .help(action)
            .onKeyPress(keys: [.return, .space], phases: .down) { _ in
                toggle()
                return .handled
            }
        }
        .desktopUIFont(.body, weight: .regular)
        .foregroundStyle(palette.text.color)
        .onAppear {
            // An explicit creation command starts one normal editing session.
            // Revisiting the field or clearing an existing value must not reopen it.
            guard startEditing else { return }
            startEditing = false
            if session == nil && value.isEmpty { toggle() }
        }
        .onChange(of: editing) { _, focused in
            // After Return, SwiftUI may deliver the old field's blur only
            // when the pencil is pressed again. It cannot close a new session.
            guard !focused, let session, session.requestedFocus else { return }
            if session.trackingClick {
                session.afterClick = { [weak session] in
                    if self.session === session && !editing { finish() }
                }
                session.recoverConsumedMouseUp()
            } else { finish() }
        }
        .onChange(of: enabled) { _, enabled in if !enabled { finish() } }
        .onDisappear { finish() }
    }

    private func toggle() {
        guard enabled else { return }
        if session == nil {
            onBegin?()
            session = DesktopEditSession(revert: onRevert)
        } else { finish() }
    }

    private func finish(reverting: Bool = false) {
        guard let active = session else { return }
        active.afterClick = nil
        editing = false
        session = nil
        if reverting {
            active.revert()
            buttonFocused = true
        }
    }
}

@MainActor
final class DesktopEditSession {
    let revert: () -> Void
    var requestedFocus = false
    var trackingClick = false
    var afterClick: (() -> Void)?

    init(revert: @escaping () -> Void) { self.revert = revert }

    func endTracking() {
        trackingClick = false
        if let afterClick {
            self.afterClick = nil
            DispatchQueue.main.async { afterClick() }
        }
    }

    // AppKit menus and native controls may consume mouse-up in their own
    // tracking loop. Wait for release without swallowing or reposting events.
    func recoverConsumedMouseUp() {
        Task { [weak self] in
            while self?.afterClick != nil {
                try? await Task.sleep(for: .milliseconds(200))
                if NSEvent.pressedMouseButtons & 1 == 0 {
                    self?.endTracking()
                    return
                }
            }
        }
    }

    static func display(_ value: String, secure: Bool, language: AppLanguage) -> String {
        if value.isEmpty || (!secure && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            return L10n.text("Not set", id: "editor.notSet", language: language)
        }
        return secure ? "••••••••" : value
    }
}

/// Delay the layout change on blur until mouse-up. Otherwise a multiline
/// editor can collapse under the pointer before the next button gets its click.
private struct DesktopEditEvents: NSViewRepresentable {
    let session: DesktopEditSession
    let cancel: () -> Void

    final class Coordinator { var monitor: Any? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .leftMouseUp]
        ) { [weak view] event in
            guard let view, let window = view.window, window === event.window else { return event }
            switch event.type {
            case .leftMouseDown:
                guard !ModalBackdrop.covers(event) else { return event }
                session.trackingClick = true
            case .leftMouseUp:
                session.endTracking()
            case .keyDown:
                guard [53, 36, 76].contains(event.keyCode),
                      event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                      window.attachedSheet == nil,
                      let text = window.firstResponder as? NSTextView,
                      view.bounds.intersects(view.convert(text.bounds, from: text)) else { return event }
                if text.hasMarkedText() {
                    // Let the input method resolve candidates before the sheet
                    // can interpret Escape or Return as its keyboard shortcut.
                    DesktopCompositionDelegate.process(event, in: text)
                    return nil
                }
                guard event.keyCode == 53 else { return event }
                window.makeFirstResponder(nil)
                cancel()
                return nil
            default: break
            }
            return event
        }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
        coordinator.monitor = nil
    }
}

/// One instance of the control survives layout changes, including text
/// selection, marked text, the caret and any unsaved edit.
private struct DesktopValueLayout: Layout {
    let editing, multiline: Bool
    let minimumEditorWidth: CGFloat
    let componentSettings: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width, views: subviews, origin: nil)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = arrange(width: bounds.width, views: subviews, origin: bounds.origin)
    }

    private func arrange(width: CGFloat?, views: Subviews, origin: CGPoint?) -> CGSize {
        let title = views[0], value = views[1], button = views[2]
        let icon = button.sizeThatFits(.unspecified)
        let total = width.flatMap { $0.isFinite ? $0 : nil } ?? 360
        let row = max(0, total - icon.width - 8)
        let name = title.sizeThatFits(.init(width: row, height: nil))
        let spacing: CGFloat = componentSettings ? 16 : 12
        let gap: CGFloat = componentSettings ? 8 : 4
        let free = max(0, row - name.width - spacing)
        let ideal = editing ? minimumEditorWidth : value.sizeThatFits(.unspecified).width
        let stacked = multiline || free < ideal
        let trailing = componentSettings && !stacked && !editing
        let content = value.sizeThatFits(.init(width: stacked ? total : (trailing ? ideal : free), height: nil))
        let top = max(icon.height, name.height, stacked ? 0 : content.height)
        if let origin {
            func put(_ item: LayoutSubview, _ size: CGSize, _ x: CGFloat, _ y: CGFloat) {
                item.place(at: CGPoint(x: origin.x + x, y: origin.y + y), proposal: .init(size))
            }
            put(title, name, 0, (top - name.height) / 2)
            put(button, icon, total - icon.width, (top - icon.height) / 2)
            let left = trailing ? row - content.width : name.width + spacing
            put(value, content, stacked ? 0 : left, stacked ? top + gap : (top - content.height) / 2)
        }
        return CGSize(width: total, height: stacked ? top + gap + content.height : top)
    }
}

/// SwiftUI gives a sheet's keyboard shortcuts precedence over its fields.
/// Forward a marked keystroke to the actual input context. If it falls
/// through to a text command, end only the composition, never the dialog.
/// All other callbacks still reach the field's current delegate.
private final class DesktopCompositionDelegate: NSObject, NSTextViewDelegate {
    private let previous: (any NSTextViewDelegate)?
    private init(_ previous: (any NSTextViewDelegate)?) { self.previous = previous }

    @MainActor
    static func process(_ event: NSEvent, in text: NSTextView) {
        let proxy = DesktopCompositionDelegate(text.delegate)
        text.delegate = proxy
        defer { if text.delegate === proxy { text.delegate = proxy.previous } }
        _ = text.inputContext?.handleEvent(event)
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || previous?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? { previous }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) ||
            selector == #selector(NSResponder.insertNewline(_:)) {
            textView.unmarkText()
            return true
        }
        return previous?.textView?(textView, doCommandBy: selector) ?? false
    }
}
