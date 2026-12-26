import AppKit
import SwiftUI

struct CenterSearch: View {
    let width: CGFloat
    let focusToken: Int
    let submit: () -> Void
    let escape: () -> Void

    @Environment(CenterModel.self) private var model
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @ViewState private var request = 0

    var body: some View {
        let label = ccText("Search components", "搜索组件")
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(palette.secondary.color)
                .accessibilityHidden(true)
            CenterSearchEditor(text: model.searchText, label: label,
                               placeholder: width < typography.uiSize * 17 ? ccText("Search", "搜索") : label,
                               request: request,
                               change: model.search, submit: submit, escape: escape)
                .frame(maxWidth: .infinity)
            if model.searchText.isEmpty {
                Button { request += 1 } label: {
                    Text("⌘F").desktopUIFont(.caption).foregroundStyle(palette.secondary.color)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .help(label)
            } else {
                DesktopClearSearch(text: Binding(get: { model.searchText }, set: model.search)) { request += 1 }
            }
        }
        .desktopUIFont(.sidebar)
        .desktopInput(.search)
        .onChange(of: focusToken, initial: true) { _, token in
            if token != 0 { request += 1 }
        }
    }
}

/// The field editor owns marked text. Publish only committed edits and leave
/// the insertion point alone when SwiftUI echoes a change back to AppKit.
struct CenterSearchEditor: NSViewRepresentable {
    let text: String
    let label: String
    let placeholder: String
    let request: Int
    let change: (String) -> Void
    let submit: () -> Void
    let escape: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setAccessibilityIdentifier("component-center-search")
        field.setAccessibilitySubrole(.searchField)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        field.isEnabled = context.environment.isEnabled
        let palette = context.environment.desktopPalette
        let font = NSFont.systemFont(ofSize: context.environment.desktopTypography.pointSize(for: .sidebar))
        field.font = font
        field.textColor = NSColor((field.isEnabled ? palette.text : palette.secondary).color)
        let prompt = NSAttributedString(
            string: placeholder, attributes: [.foregroundColor: NSColor(palette.secondary.color), .font: font]
        )
        if field.placeholderAttributedString != prompt {
            field.placeholderAttributedString = prompt
            // The shared AppKit editor caches the prompt at focus time, even when
            // typing hides it. Refresh it in place so clearing a query uses the
            // current language, theme and font without ending the editing session.
            if let editor = field.currentEditor() {
                _ = field.cell?.setUpFieldEditorAttributes(editor)
            }
        }
        field.setAccessibilityLabel(label)
        if field.stringValue != text, !coordinator.composing(field) {
            field.stringValue = text
        }
        if request != coordinator.lastRequest {
            coordinator.lastRequest = request
            DispatchQueue.main.async { [weak field] in
                guard let field, field.isEnabled, !coordinator.composing(field),
                      field.window?.makeFirstResponder(field) == true else { return }
                field.currentEditor()?.selectAll(nil)
            }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: CenterSearchEditor
        var lastRequest = 0

        init(_ parent: CenterSearchEditor) { self.parent = parent }

        func composing(_ field: NSControl) -> Bool {
            (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField, !composing(field) else { return }
            parent.change(field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.insertNewline(_:)): parent.submit()
            case #selector(NSResponder.cancelOperation(_:)): parent.escape()
            default: return false
            }
            return true
        }
    }
}
