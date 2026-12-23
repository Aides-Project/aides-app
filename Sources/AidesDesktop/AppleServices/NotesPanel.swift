import AidesCore
import AppKit
import SwiftUI

@MainActor
final class NotesPanel: NSObject, NotesFolderPicker, NSWindowDelegate {
    private var panel: NSPanel?
    private var reply: CheckedContinuation<Int, Error>?
    private var requestID: UUID?
    private var timer: Task<Void, Never>?

    func choose(_ options: [NotesSource], expires: Date) async throws -> Int {
        guard reply == nil else { throw AppleFailure.busy }
        guard expires > .now else { throw AppleFailure.timeout }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.reply = continuation
                requestID = id
                let view = NotesSourceForm(options: options) { [weak self] index in
                    guard let self, requestID == id else { return }
                    if let index { finish(.success(index)) } else { cancel() }
                }
                let panel = NSPanel(contentViewController: NSHostingController(rootView: view))
                panel.styleMask = [.titled, .closable]
                panel.isReleasedWhenClosed = false
                panel.title = L10n.lookup("Choose a Notes folder")
                panel.delegate = self
                self.panel = panel
                panel.center()
                panel.makeKeyAndOrderFront(nil)
                NSApp.activate()
                timer = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow)))
                    guard !Task.isCancelled, self?.requestID == id else { return }
                    self?.finish(.failure(AppleFailure.timeout))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.requestID == id { self?.cancel() }
            }
        }
    }

    func windowWillClose(_ notification: Notification) { cancel() }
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

private struct NotesSourceForm: View {
    let options: [NotesSource]
    let finish: (Int?) -> Void
    @AppStorage(DesktopTypography.uiKey) private var uiSize = DesktopTypography.defaultUISize
    @ViewState private var index = -1

    private var selected: NotesSource? { options.indices.contains(index) ? options[index] : nil }
    private var ambiguous: Bool {
        guard let selected else { return false }
        return options.filter { $0.label == selected.label }.count != 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.lookup("Only this folder on this Mac will be available. Notes may sync changes to other devices."))
                .fixedSize(horizontal: false, vertical: true)
            Picker(L10n.lookup("Notes account and folder"), selection: $index) {
                Text(L10n.lookup("Choose a Notes folder")).tag(-1)
                ForEach(options.indices, id: \.self) { i in
                    Text(verbatim: options[i].label).tag(i)
                }
            }
            .desktopSelectionControl()
            if ambiguous {
                Text(L10n.lookup("These Notes folders look identical. Rename one in Notes and try again."))
                    .fixedSize(horizontal: false, vertical: true)
            } else if let selected {
                Text(verbatim: selected.label).fixedSize(horizontal: false, vertical: true)
                if selected.shared { Text(L10n.lookup("Read only")).foregroundStyle(.secondary) }
            }
            HStack {
                Spacer()
                Button(L10n.lookup("Cancel")) { finish(nil) }.keyboardShortcut(.cancelAction)
                Button(L10n.lookup("Use this folder")) { finish(index) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected == nil || ambiguous)
            }
        }
        .padding(20)
        .frame(width: 480)
        .desktopUIFont(.body)
        .environment(\.desktopTypography, DesktopTypography(ui: uiSize))
        .desktopColors()
    }
}
