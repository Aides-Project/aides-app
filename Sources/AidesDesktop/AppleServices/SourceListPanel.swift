import AidesCore
import AppKit
import SwiftUI

struct SourceList {
    let title: String
    let explanation: String
    let options: [String]
    var confirm = L10n.lookup("Choose")
    var locked = false
    var readOnly = Set<Int>()

    func unique(_ index: Int) -> Bool {
        guard options.indices.contains(index), !options[index].trimmed.isEmpty else { return false }
        return !options.indices.contains { $0 != index && options[$0] == options[index] }
    }
}

/// Picker triggers are single-line and can truncate long names. Preserve the
/// exact reviewed value in narrow windows without repeating short labels.
struct SourceSelectionName: ViewModifier {
    let name: String?
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @ViewState private var width: CGFloat = 0

    func body(content: Content) -> some View {
        let style = DesktopPickerStyle(palette: palette, typography: typography, rtl: false)
        VStack(alignment: .leading, spacing: 6) {
            content.onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            if let name, width > 0,
               style.idealWidth(DesktopPickerItem(DesktopOption(0, name)), trigger: true) > width {
                Text(verbatim: name).desktopUIFont(.body)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct SourceListForm: View {
    let list: SourceList
    let finish: (Int?) -> Void
    @ViewState private var selection = -1

    private var index: Int { list.locked ? 0 : selection }

    var body: some View {
        SourceForm {
            Text(verbatim: list.explanation).fixedSize(horizontal: false, vertical: true)
            if !list.locked {
                DesktopPicker(list.title, selection: $selection,
                              options: [.init(-1, list.title)] + list.options.indices.map {
                                  DesktopOption($0, list.options[$0])
                              }, showsLabel: false)
                    .accessibilityIdentifier("source-list-picker")
                    .modifier(SourceSelectionName(name: list.options.indices.contains(index) ? list.options[index] : nil))
            }
            if list.options.indices.contains(index) {
                if list.locked {
                    Text(verbatim: list.options[index]).desktopUIFont(.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !list.unique(index) {
                    Text(L10n.text("These sources look identical. Rename one in the original app and try again."))
                        .foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
                } else if list.readOnly.contains(index) {
                    Text(L10n.lookup("Read only")).foregroundStyle(DesktopSecondary())
                }
            }
        } actions: {
            Button(L10n.lookup("Cancel"), role: .cancel) { finish(nil) }.keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("source-list-cancel")
            Button(list.confirm) {
                if list.unique(index) { finish(index) }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.desktopFlatProminent)
            .disabled(!list.unique(index))
            .accessibilityIdentifier("source-list-confirm")
        }
    }
}

/// A paired Mac may have no active Aides window. Scope cancellation, deadlines
/// and callbacks to one request, including when the panel is immediately reused.
@MainActor
final class SourceListPanel: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var reply: CheckedContinuation<Int, Error>?
    private var requestID: UUID?
    private var timer: Task<Void, Never>?

    func present(_ list: SourceList, expires: Date? = nil) async throws -> Int {
        guard reply == nil else { throw AppleFailure.busy }
        if let expires, expires <= .now { throw AppleFailure.timeout }
        guard !list.options.isEmpty else { throw AppleFailure.unavailable }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                reply = continuation
                requestID = id
                let view = SourceListForm(list: list) { [weak self] index in
                    guard let self, requestID == id else { return }
                    if let expires, expires <= .now { finish(.failure(AppleFailure.timeout)) }
                    else if let index, list.unique(index) { finish(.success(index)) }
                    else { cancel() }
                }
                let panel = NSPanel(contentViewController: NSHostingController(rootView: view))
                panel.styleMask = [.titled, .closable, .resizable]
                panel.isReleasedWhenClosed = false
                panel.hidesOnDeactivate = false
                panel.title = list.title
                panel.delegate = self
                self.panel = panel
                panel.center()
                NSApp.activate()
                panel.makeKeyAndOrderFront(nil)
                if let expires {
                    timer = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow)))
                        guard !Task.isCancelled, self?.requestID == id else { return }
                        self?.finish(.failure(AppleFailure.timeout))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.requestID == id { self?.cancel() }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === panel { cancel() }
    }

    func cancel() { finish(.failure(AppleFailure.cancelled)) }

    private func finish(_ result: Result<Int, Error>) {
        guard let reply else { return }
        self.reply = nil
        requestID = nil
        timer?.cancel()
        timer = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel = nil
        reply.resume(with: result)
    }
}
