import AppKit
import SwiftUI

enum DesktopInputKind {
    case name, regular, search, multiline

    var height: CGFloat {
        switch self {
        case .name: 40
        case .regular, .multiline: 32
        case .search: 28
        }
    }
}

private extension EnvironmentValues {
    @Entry var hasDesktopInputSurface = false
}

private struct DesktopInputSurface: ViewModifier {
    let kind: DesktopInputKind
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @Environment(\.isEnabled) private var enabled
    @Environment(\.hasDesktopInputSurface) private var nested
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        if nested {
            // In a composite input, the outer row owns the outline, inset and click boundary.
            content
        } else {
            let shape = RoundedRectangle(cornerRadius: kind == .name ? 10 : 8, style: .continuous)
            let active = enabled && focused
            content
                .environment(\.hasDesktopInputSurface, true)
                .textFieldStyle(.plain)
                .textEditorStyle(.plain)
                .scrollContentBackground(.hidden)
                .foregroundStyle(enabled ? palette.text.color : palette.secondary.color)
                .focused($focused)
                .padding(.horizontal, kind == .name ? 12 : 8)
                .padding(.vertical, kind == .search ? 3 : 5)
                .frame(minHeight: typography.controlHeight(kind.height), alignment: .leading)
                .background(palette.shade.color, in: shape)
                .background {
                    if active {
                        InputClickBoundary().allowsHitTesting(false)
                    }
                }
                .overlay {
                    shape.strokeBorder(active ? palette.focus : palette.edge.color, lineWidth: 1)
                        .allowsHitTesting(false)
                }
        }
    }
}

/// A blank part of a macOS Form doesn't normally take first responder.
/// Observe only while editing, before AppKit delivers the click to its target.
private struct InputClickBoundary: NSViewRepresentable {
    final class Coordinator {
        var monitor: Any?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak view] event in
            guard let view, let window = view.window, event.window === window,
                  let editor = window.firstResponder as? NSTextView, editor.window === window,
                  // FocusState can lag an AppKit responder change by one layout pass.
                  // A retired boundary must not dismiss a newly focused field.
                  view.bounds.intersects(view.convert(editor.bounds, from: editor)),
                  window.contentLayoutRect.contains(event.locationInWindow),
                  // SwiftUI hosts may leave subviews unclipped. In that case visibleRect
                  // reaches the entire form row or window, well beyond this input.
                  !view.bounds.intersection(view.visibleRect).contains(view.convert(event.locationInWindow, from: nil))
            else { return event }
            if ModalBackdrop.covers(event) {
                // The field still owns an unfinished composition. Do not let
                // a click on the dimmed area commit it or move the caret.
                if editor.hasMarkedText(), window.attachedSheet == nil {
                    ModalBackdrop.consume(event)
                    return nil
                }
                return event
            }
            window.makeFirstResponder(nil)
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

extension View {
    /// Apply to a native editor, or to the row containing its icon and clear action.
    func desktopInput(_ kind: DesktopInputKind = .regular) -> some View {
        modifier(DesktopInputSurface(kind: kind))
    }

    /// Grouped Forms normally put the field's label and a trailing editor
    /// inside one row. Keep the label outside the shared editing surface.
    func desktopInput(_ kind: DesktopInputKind = .regular, label: String) -> some View {
        SettingsField(label) {
            self.labelsHidden().multilineTextAlignment(.leading).desktopInput(kind)
        }
    }

    /// Keep native keyboard handling and focus rings for date fields and action
    /// menus. Match regular form density without a second bezel.
    func desktopSelectionControl() -> some View {
        frame(minHeight: DesktopInputKind.regular.height)
    }
}

struct DesktopClearSearch: View {
    @Binding var text: String
    var restore: () -> Void
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        if !text.isEmpty {
            Button { text = ""; restore() } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(palette.secondary.color)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("Clear search"))
        }
    }
}
