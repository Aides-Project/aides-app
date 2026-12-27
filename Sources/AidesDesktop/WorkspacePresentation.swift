import AppKit
import SwiftUI

/// The workspace and NotificationCenter are shared by all scenes. A deep
/// link or alert may be consumed by exactly one unobstructed workspace window.
@MainActor
final class WorkspacePresentation {
    weak var window: NSWindow?

    var receivesCommands: Bool {
        accepts(key: NSApp?.keyWindow, main: NSApp?.mainWindow)
    }

    func accepts(key: NSWindow?, main: NSWindow?) -> Bool {
        guard let window, window === (key ?? main) else { return false }
        return window.attachedSheet == nil && window.sheetParent == nil
    }

    /// An alert owns its message. Dismissing it must not clear an error
    /// delivered while the alert was open.
    static func claimError(_ message: inout String?, active: Bool, blocked: Bool) -> String? {
        guard active, !blocked, let claimed = message else { return nil }
        message = nil
        return claimed
    }
}

struct WorkspaceNotice: Identifiable {
    let id = UUID()
    let message: String
}

/// Pure information only. Acknowledgement and backdrop dismissal never
/// submit an action, retry a request, or clear a later workspace error.
struct WorkspaceInformationSheet: View {
    let message: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        WorkspaceInformationContent(message: message) { dismiss() }
            .presentationSizing(.fitted)
            .modalBackdropDismiss()
    }
}

/// The presenter owns exactly one backdrop registration. AppKit's manual
/// sheets supply their own close action instead of SwiftUI's dismiss value.
struct WorkspaceInformationContent: View {
    let message: String
    let close: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Aides")
                .desktopUIFont(.title3, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .vertical) {
                detail.fixedSize(horizontal: false, vertical: true)
                ScrollView { detail }.scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxHeight: 240)
            HStack {
                Spacer()
                Button(L10n.text("OK"), action: close)
                    .buttonStyle(.desktopFlatProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 280, idealWidth: 380, maxWidth: 460)
        .onExitCommand { close() }
    }

    private var detail: some View {
        Text(verbatim: message).desktopUIFont(.body)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WorkspaceWindowAnchor: NSViewRepresentable {
    let owner: WorkspacePresentation

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.owner = owner
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) {}

    final class Anchor: NSView {
        weak var owner: WorkspacePresentation?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            owner?.window = window
        }
    }
}

/// Restore only the native control still mounted in the originating window.
/// AppKit reuses the field editor between text fields, so remember the field
/// itself and a selection range, never the shared editor or any user text.
@MainActor
final class ManagementFocus {
    private weak var target: NSView?
    private weak var source: NSWindow?
    private var selection: NSRange?

    func capture(in window: NSWindow) {
        clear()
        guard let responder = window.firstResponder as? NSView else { return }
        source = window
        if let text = responder as? NSTextView {
            guard !text.hasMarkedText() else { return }
            target = text.isFieldEditor ? text.delegate as? NSTextField : text
            selection = text.selectedRange()
        } else if responder is NSControl {
            target = responder
        }
    }

    func restore(in window: NSWindow) {
        defer { clear() }
        guard source === window, let target, target.window === window,
              window.attachedSheet == nil, !target.isHiddenOrHasHiddenAncestor,
              (target as? NSControl)?.isEnabled != false else { return }
        if let text = window.firstResponder as? NSTextView {
            guard !text.hasMarkedText(), text === target || text.delegate as? NSTextField === target else { return }
        }
        if let control = window.firstResponder as? NSControl, control !== target { return }
        guard window.makeFirstResponder(target), let selection, selection.location != NSNotFound,
              let text = window.firstResponder as? NSTextView,
              text === target || text.delegate as? NSTextField === target,
              NSMaxRange(selection) <= (text.textStorage?.length ?? 0) else { return }
        text.setSelectedRange(selection)
    }

    private func clear() {
        source = nil
        target = nil
        selection = nil
    }
}

extension View {
    func managementFocusRestore(coveredBy covered: Bool) -> some View {
        background { ManagementFocusAnchor(covered: covered).allowsHitTesting(false).accessibilityHidden(true) }
    }
}

private struct ManagementFocusAnchor: NSViewRepresentable {
    let covered: Bool

    final class Anchor: NSView {
        let focus = ManagementFocus()
        var covered = false
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        guard covered != view.covered else { return }
        view.covered = covered
        guard let window = view.window else { return }
        if covered {
            view.focus.capture(in: window)
        } else {
            // Wait for SwiftUI to re-enable controls and remove the overlay.
            Task { @MainActor [weak view, weak window] in
                guard let view, !view.covered, let window, view.window === window,
                      window.isKeyWindow else { return }
                view.focus.restore(in: window)
            }
        }
    }
}

/// An asynchronous handoff must not cross either a workspace switch or a
/// replacement connection to the same workspace.
struct WorkspaceRouteLease: Hashable {
    let workspace: UUID?
    let device: UUID?
    let reset: Int
    let connection: Int
}

extension WorkspaceRouteLease {
    @MainActor init(_ source: Workspace) {
        self.init(workspace: source.currentWorkspaceID, device: source.deviceID,
                  reset: source.workspaceResetRevision, connection: source.connectionRevision)
    }
}

extension View {
    /// Retire a press from the old connection without remounting the form,
    /// dropping an unsaved draft, or clearing the current search.
    func workspaceBackdrop(lease: WorkspaceRouteLease, disabled: Bool = false,
                           close: @escaping @MainActor () -> Void) -> some View {
        background {
            Color.clear.modalBackdropCard(level: 0, disabled: disabled, perform: close).id(lease)
        }
    }
}

struct WorkspaceRouteQueue {
    private var queued: (WorkspaceRouteLease, SettingsHistory.Departure)?

    mutating func enqueue(_ departure: SettingsHistory.Departure, lease: WorkspaceRouteLease) {
        guard queued == nil else { return }
        queued = (lease, departure)
    }

    mutating func take(lease: WorkspaceRouteLease) -> SettingsHistory.Departure? {
        defer { queued = nil }
        guard queued?.0 == lease else { return nil }
        return queued?.1
    }
}
